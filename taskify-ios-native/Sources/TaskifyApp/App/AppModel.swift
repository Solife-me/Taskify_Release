import Foundation
import os
import Security
import SwiftUI
import TaskifyCore
import TaskifyWatchShared
import WidgetKit

private enum AppModelAccountError: LocalizedError {
    case identityChanged

    var errorDescription: String? {
        "The signed-in account changed before this operation completed."
    }
}

// @Observable (vs. the old ObservableObject + @Published) makes SwiftUI track which of these
// properties each view actually reads, so e.g. a relay-status tick no longer re-renders every
// board and chat view in the app — with 26 frequently-churning properties and every screen
// observing the model, that whole-object invalidation was a real scroll-performance cost.
@Observable
@MainActor
final class AppModel {
    private static let accountBackupOutboxScope = "__taskify-account-backup__"
    private static let accountBackupBoardTombstonesDefaultsKey = "taskify.accountBackup.boardTombstones.v1"
    private static let sharedInboxOutboxScope = "__taskify-shared-inbox__"
    private static let contactsOutboxScope = "__taskify-contacts__"
    static let directMessagesOutboxScope = "__taskify-direct-messages__"
    private static let nip17PreferencesOutboxScope = "__taskify-nip17-preferences__"
    static let dmPerformanceLog = OSLog(
        subsystem: "solife.me.Taskify.Native",
        category: .pointsOfInterest
    )
    struct GroupGiftWrapDelivery: Sendable {
        let memberPublicKey: String
        let wrap: NIP17OutboxGiftWrap
        let relayURLs: [String]
    }
    private static let profileOutboxScope = "__taskify-profile__"

    private static func loadAccountBackupBoardTombstones(
        defaults: UserDefaults
    ) -> [String: [String: Int]] {
        guard let data = defaults.data(forKey: accountBackupBoardTombstonesDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: [String: Int]].self, from: data) else {
            return [:]
        }
        return decoded
    }
    /// The app's state, stored outside observation (C8-1). Views depend on it by area: reading
    /// `snapshot` depends on every area; the board, card and Upcoming accessors below read
    /// `tasksSnapshot`, so a chat or inbox change does not redraw them.
    @ObservationIgnored private var storedSnapshot = TaskifySnapshot.empty

    var snapshot: TaskifySnapshot {
        get {
            _ = tasksAreaRevision
            _ = chatAreaRevision
            _ = inboxAreaRevision
            return storedSnapshot
        }
        set {
            let oldValue = storedSnapshot
            storedSnapshot = newValue
            snapshotDidChange(from: oldValue)
        }
    }

    /// The snapshot for reads that use only the tasks area (boards, tasks, events, selection).
    var tasksSnapshot: TaskifySnapshot {
        _ = tasksAreaRevision
        return storedSnapshot
    }

    /// The snapshot for reads that use only the inbox area (shared items, contacts).
    var inboxSnapshot: TaskifySnapshot {
        _ = inboxAreaRevision
        return storedSnapshot
    }

    /// The snapshot for reads that use only the chat area (messages, groups, their state).
    var chatSnapshot: TaskifySnapshot {
        _ = chatAreaRevision
        return storedSnapshot
    }

    /// The snapshot for chat reads that also show shared items or contacts (C9-4).
    var chatAndInboxSnapshot: TaskifySnapshot {
        _ = chatAreaRevision
        _ = inboxAreaRevision
        return storedSnapshot
    }

    /// Changes whenever chat or inbox content does: the memo key for conversation views.
    var conversationRevision: Int {
        conversationContentRevision &* 1_000_003 &+ inboxAreaRevision
    }

    /// Bumped when that area's content changes; what views observe (see `snapshot`).
    private(set) var tasksAreaRevision = 0
    private(set) var chatAreaRevision = 0
    private(set) var inboxAreaRevision = 0
    private var conversationContentRevision = 0

    private func snapshotDidChange(from oldValue: TaskifySnapshot) {
        let snapshot = storedSnapshot
        let changedAreas = snapshot.changedAreas(from: oldValue)
        if changedAreas.contains(.tasks) { tasksAreaRevision &+= 1 }
        if changedAreas.contains(.chat) { chatAreaRevision &+= 1 }
        if changedAreas.contains(.inbox) { inboxAreaRevision &+= 1 }
        if changedAreas.contains(.tasks) || snapshot.sharedBoardInboxItems != oldValue.sharedBoardInboxItems {
            taskCreatorSharedBoardStatus.removeAll(keepingCapacity: true)
        }
        snapshotLookupCache.invalidate(from: oldValue, to: snapshot)
        snapshotRevision &+= 1
        let conversationContentChanged = snapshot.directMessages != oldValue.directMessages
            || snapshot.directMessageReactions != oldValue.directMessageReactions
            || snapshot.nostrGroupConversations != oldValue.nostrGroupConversations
        if conversationContentChanged { conversationContentRevision &+= 1 }
        if conversationContentChanged
            || snapshot.directMessageReadAt != oldValue.directMessageReadAt
            || snapshot.directMessageArchivedAt != oldValue.directMessageArchivedAt
            || snapshot.directMessageDeletedEventIDs != oldValue.directMessageDeletedEventIDs
            || snapshot.directMessageBlockedPeers != oldValue.directMessageBlockedPeers
            || snapshot.directMessageMutedGroups != oldValue.directMessageMutedGroups
            || snapshot.directMessageLeftGroups != oldValue.directMessageLeftGroups
            || snapshot.contacts != oldValue.contacts {
            directMessageRevision &+= 1
        }
        // Read markers and shared-item responses sync to the user's other devices.
        if snapshot.directMessageReadAt != oldValue.directMessageReadAt
            || snapshot.sharedInboxItems != oldValue.sharedInboxItems
            || snapshot.sharedContactInboxItems != oldValue.sharedContactInboxItems
            || snapshot.sharedBoardInboxItems != oldValue.sharedBoardInboxItems
            || snapshot.sharedCalendarInviteItems != oldValue.sharedCalendarInviteItems {
            scheduleAppStatePublish(AppStateSyncContract.chatStateDTag)
        }
#if os(iOS)
        TaskifyPerfMonitor.shared.recordSnapshotWrite()
#endif
    }

    /// Bumped on every snapshot write. Views that memoize derived data can use this as an O(1)
    /// "has anything changed?" key instead of diffing the task list.
    private(set) var snapshotRevision = 0
    /// Bumped only when direct-message or contact content changes. The share-refresh and
    /// Watch-snapshot pipeline used to react to every snapshot write, so any unrelated task or
    /// calendar write re-ran the whole DM pipeline (Keychain read, share-account rebuild, watch
    /// projection encode, widget reload, disk save) -- and any recurring writer could sustain
    /// that cycle indefinitely.
    private(set) var directMessageRevision = 0
    private(set) var isLoading = true
    #if os(iOS)
    // Keep unsent text and staged files in this account's memory, never in sync or backups.
    @ObservationIgnored private var chatDrafts: [String: ConversationDraft] = [:]

    func chatDraft(for peer: String) -> ConversationDraft {
        if let draft = chatDrafts[peer] { return draft }
        let draft = ConversationDraft()
        chatDrafts[peer] = draft
        return draft
    }
    #endif

    private(set) var identityPublicKey = "" {
        didSet {
            if oldValue != identityPublicKey {
                undoNotice = nil
                #if os(iOS)
                chatDrafts.removeAll()
                #endif
            }
            mirrorDeviceTaskSettings()
        }
    }
    private(set) var identityNpub = ""
    private var locallySharedBoardTags: Set<String> = []
    private var taskCreatorProfiles: [String: NostrContactProfile] = [:]
    @ObservationIgnored private var taskCreatorSharedBoardStatus: [String: Bool] = [:]
    @ObservationIgnored private var taskCreatorProfileRequestedAt: [String: Date] = [:]
    @ObservationIgnored private var pendingTaskCreatorProfileKeys: Set<String> = []
    @ObservationIgnored private var taskCreatorProfileBatch: Task<Void, Never>?
    private(set) var storeLoadFailed = false
    private(set) var restoringBackup = false
    func retryStoreLoad() {
        guard storeLoadFailed else { return }
        storeLoadFailed = false
        Task { await load() }
    }
    @ObservationIgnored private var saveImmediatelyPending = false
    /// The tasks as this process last read or wrote them: the base for merging what another
    /// process (the widget, the Add Task and Siri shortcuts) wrote to the shared store since.
    @ObservationIgnored private var persistedTasks: [TaskItem] = []
    private(set) var syncStatus = "Starting"
    private(set) var syncDetail = "Preparing secure relay connections"
    private(set) var relayStatuses: [TaskRelayStatus] = []
    private(set) var pendingSyncChangeCount = 0
    /// Queue diagnostics for the settings screen: what is queued and which relays are holding it.
    private(set) var pendingPublishRecords: [TaskPendingOutboxRecord] = []
    private(set) var notificationStatus = "Checking"
    private(set) var dmPushEnabled: Bool
    private(set) var dmPushSelection: DMPushNotificationSelection
    private(set) var dmPushRelayURL: String
    private(set) var dmPushServerURL: String
    private(set) var dmPushStatus: String
    private(set) var backgroundSyncStatus = "Ready"
    private(set) var encryptedMediaServerURL: String
    private(set) var encryptedFileServers: [TaskifyFileServerEntry]
    private(set) var fastingRemindersEnabled: Bool
    private(set) var fastingRemindersMode: FastingRemindersMode
    private(set) var fastingRemindersPerMonth: Int
    private(set) var fastingRemindersWeekday: Int
    var scriptureMemoryState: ScriptureMemoryState
    private(set) var scriptureMemoryEnabled: Bool
    private(set) var scriptureMemoryBoardID: String?
    private(set) var scriptureMemoryFrequency: ScriptureMemoryFrequency
    private(set) var scriptureMemorySort: ScriptureMemorySort
    // Mirrored to the App Group for the widget, Siri and Shortcuts (C10-1).
    private(set) var streaksEnabled: Bool { didSet { mirrorDeviceTaskSettings() } }
    private(set) var newTaskPosition: NewTaskPosition { didSet { mirrorDeviceTaskSettings() } }
    private(set) var weekStart: WeekdayColumn { didSet { mirrorDeviceTaskSettings() } }
    private(set) var showFullWeekRecurring: Bool
    private(set) var chatMessageRetention: ChatMessageRetention
    private(set) var chatAttachmentRetention: ChatAttachmentRetention
    private(set) var startupTab: StartupTab
    private(set) var startupBoardIDsByWeekday: [Int: String]
    private(set) var appRelays: [String]
    private(set) var nip17InboxRelayURLs: [String] = []
    private(set) var excludedSyncRelayURLs: Set<String>
    private(set) var isCheckingAccountBackup = false
    private(set) var isRefreshingContacts = false
    private(set) var contactSyncStatus = "Preparing private contact sync"
    private(set) var ownProfile: NostrContactProfile?
    private(set) var isLoadingOwnProfile = false
    private(set) var isPublishingProfile = false
    private(set) var profilePublishMessage: String?
    private(set) var accountBackupMessage: String?
    private(set) var taskifyEventRSVPsByEventID: [String: [TaskifyEventRSVPResponse]] = [:]
    private(set) var refreshingTaskifyEventRSVPIDs: Set<String> = []
    private(set) var unavailableTaskifyEventRSVPIDs: Set<String> = []
    var errorMessage: String?
    private(set) var showsFirstRunOnboarding = false
#if os(iOS)
    private(set) var hasICloudKeyRecoveryCopy = false
#endif
#if DEBUG
    /// Set by the UI-test performance probe (`AppModelPerfProbe.swift`).
    var perfProbeResult: String?
#endif

    private var weekCalendar: Calendar {
        var calendar = Calendar.current
        calendar.firstWeekday = weekStart.calendarWeekday
        return calendar
    }

    // Sync/bookkeeping internals — never read by views, so keep them out of observation
    // tracking (they churn constantly during sync).
    @ObservationIgnored private let store: JSONTaskStore
    @ObservationIgnored private let identityStore: KeychainIdentityStore
    @ObservationIgnored let accountDefaults: UserDefaults
    @ObservationIgnored private let expectedAccountID: String?
    @ObservationIgnored private let mirrorsPrimaryDeviceTaskSettings: Bool
    @ObservationIgnored private(set) var isAccountActive = true
    @ObservationIgnored let syncEngine: TaskSyncEngine
    @ObservationIgnored private let notificationCoordinator: TaskNotificationCoordinator
    @ObservationIgnored private let snapshotLookupCache = SnapshotLookupCache()
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var widgetReloadTask: Task<Void, Never>?
    @ObservationIgnored private var searchIndexTask: Task<Void, Never>?
    @ObservationIgnored private var isImportingSharedTaskDrafts = false
    @ObservationIgnored private var syncListenerTask: Task<Void, Never>?
    @ObservationIgnored private var taskPublicationTask: Task<Void, Never>?
    @ObservationIgnored private var pendingTaskRepublishTask: Task<Void, Never>?
    @ObservationIgnored private var pendingTaskRepublishAttempt = 0
    @ObservationIgnored private var notificationTask: Task<Void, Never>?
    @ObservationIgnored private var accountBackupSearchTask: Task<Void, Never>?
    @ObservationIgnored private var accountBackupPublishTask: Task<Void, Never>?
    @ObservationIgnored private var contactRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var contactPublishTask: Task<Void, Never>?
    /// Local contact operations are visible immediately, but their encrypted-list publication
    /// waits for a short reconciliation pass. These deltas let that pass merge a remote list
    /// without dropping or resurrecting the user's in-flight edit.
    @ObservationIgnored private var pendingContactUpserts: [String: NostrContact] = [:]
    @ObservationIgnored private var pendingContactDeletions: Set<String> = []
    @ObservationIgnored private var contactMutationGeneration = 0
    /// Receipts can arrive in the same shared-inbox batch as, or before, the request they
    /// answer. Keep them until a snapshot contains the matching outgoing request.
    @ObservationIgnored private var commandPermissionReceiptInbox = BotCommandPermissionReceiptInbox()
    @ObservationIgnored private var relayDependentRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var sharedInboxProcessingTask: Task<Void, Never>?
    @ObservationIgnored private var deferredStartupTask: Task<Void, Never>?
    @ObservationIgnored private var didStartDeferredServices = false
    @ObservationIgnored private var sharedInboxQueue = NIP17InboxProcessingQueue()
    @ObservationIgnored private var sharedInboxQueueIdentity: String?
    @ObservationIgnored private(set) var accountBackupBaseline: NostrAppBackupPayload?
    /// Kept per account even inside account-scoped defaults, so replacing an identity in the
    /// same model can never inherit another account's board deletions.
    @ObservationIgnored private var accountBackupBoardTombstonesByAccount: [String: [String: Int]]
    /// Whether this launch has finished looking for the account's synced settings (found or not).
    /// Until then a setting that names a board may simply not have arrived yet.
    @ObservationIgnored private var accountSyncSettled = false
    @ObservationIgnored private var accountBackupLocalEdits = NostrAccountBackupLocalEdits()
    @ObservationIgnored private var lastQueuedAccountBackup: NostrAppBackupPayload?
    @ObservationIgnored private var lastAccountBackupCheckAt: Date?
    @ObservationIgnored private var lastNostrCreatedAt = 0
    @ObservationIgnored private var accountBackupPublishPending = false
    @ObservationIgnored private var syncState: TaskSyncState = .connecting
    @ObservationIgnored private var lastContactRefreshAt: Date?
    @ObservationIgnored private var isHandlingDMPushWake = false
    @ObservationIgnored private var pendingDMPushCategories: Set<DMPushNotificationCategory> = []
    // Keychain reads are slow syscalls; shared-inbox events arrive in bursts during initial
    // sync and each needs the identity to unwrap its gift wrap, so cache it in memory.
    @ObservationIgnored private(set) var cachedIdentity: NostrIdentity?
    @ObservationIgnored private var ownProfileEventID: String?
    @ObservationIgnored private var ownProfileEventContent: String?
    @ObservationIgnored private var ownProfileLoadTask: Task<Void, Never>?
    /// The one Bible tracker store for this account, so a change synced from another device
    /// reaches every view showing it without crossing the account boundary.
    @ObservationIgnored let bibleTrackerStore: BibleTrackerStore
    @ObservationIgnored var appStateLedger: AppStateSyncLedger
    @ObservationIgnored var appStateFetchTask: Task<Void, Never>?
    @ObservationIgnored var appStatePublishTasks: [String: Task<Void, Never>] = [:]
    /// The pending chat-state publish carries an inbox answer, so it runs on the short delay.
    @ObservationIgnored var chatStatePublishCarriesAnswers = false
    @ObservationIgnored var lastAppStateFetchAt: Date?
    @ObservationIgnored var isApplyingSyncedScriptureMemory = false
    /// Whether this session's relays have delivered their stored history. Generated tasks
    /// (fasting reminders, full-week recurring instances, the first scripture review) use ids
    /// every device derives the same way; generating one before the relays deliver it would
    /// republish an instance another device completed, with a newer timestamp, and reopen it.
    @ObservationIgnored private var relayHistorySettled = false
    @ObservationIgnored private var relayHistorySettleTask: Task<Void, Never>?
    /// Checking this device's open tasks against the relays (see `verifyOpenTasksWithRelays`).
    @ObservationIgnored private var openTaskVerificationTask: Task<Void, Never>?
    @ObservationIgnored private var openTasksVerifiedAt: Date?
    @ObservationIgnored private var runningStreakCache: (revision: Int, lookup: (TaskItem) -> Int)?

    /// The series' running streak for a task (see `TaskifySnapshot.runningStreakLookup`); instances
    /// generated ahead of time show it instead of the streak stored when they were made.
    func runningStreak(for task: TaskItem) -> Int {
        if let cache = runningStreakCache, cache.revision == tasksAreaRevision {
            return cache.lookup(task)
        }
        let lookup = TaskifySnapshot.runningStreakLookup(tasksSnapshot.tasks)
        runningStreakCache = (tasksAreaRevision, lookup)
        return lookup(task)
    }
    /// Local-only boards can't conflict with another device's copy, so they never wait.
    private var canGenerateSharedTasks: Bool {
        relayHistorySettled || tasksSnapshot.boardsForSync.isEmpty
    }

    init(
        store: JSONTaskStore = JSONTaskStore(migratesLegacyStore: true),
        identityStore: KeychainIdentityStore = KeychainIdentityStore(),
        syncEngine: TaskSyncEngine = TaskSyncEngine(),
        notificationCoordinator: TaskNotificationCoordinator? = nil,
        accountDefaults: UserDefaults = .standard,
        expectedAccountID: String? = nil,
        isPrimaryAccount: Bool = true
    ) {
        self.store = store
        self.identityStore = identityStore
        self.accountDefaults = accountDefaults
        self.expectedAccountID = expectedAccountID?.lowercased()
        self.mirrorsPrimaryDeviceTaskSettings = isPrimaryAccount
        self.syncEngine = syncEngine
        self.notificationCoordinator = notificationCoordinator ?? TaskNotificationCoordinator(defaults: accountDefaults)
        TaskifyMediaServerSettings.migrateLegacySelection(defaults: accountDefaults)
        self.encryptedFileServers = TaskifyMediaServerSettings.servers(defaults: accountDefaults)
        self.encryptedMediaServerURL = TaskifyMediaServerSettings.configuredServer(defaults: accountDefaults)
        self.fastingRemindersEnabled = FastingRemindersSettings.enabled(defaults: accountDefaults)
        self.fastingRemindersMode = FastingRemindersSettings.mode(defaults: accountDefaults)
        self.fastingRemindersPerMonth = FastingRemindersSettings.perMonth(defaults: accountDefaults)
        self.fastingRemindersWeekday = FastingRemindersSettings.weekday(defaults: accountDefaults)
        self.scriptureMemoryState = AppModel.loadScriptureMemoryState(defaults: accountDefaults)
        self.scriptureMemoryEnabled = ScriptureMemorySettings.enabled(defaults: accountDefaults)
        self.scriptureMemoryBoardID = ScriptureMemorySettings.boardID(defaults: accountDefaults)
        self.scriptureMemoryFrequency = ScriptureMemorySettings.frequency(defaults: accountDefaults)
        self.scriptureMemorySort = ScriptureMemorySettings.sort(defaults: accountDefaults)
        self.streaksEnabled = TaskStreakSettings.enabled(defaults: accountDefaults)
        self.newTaskPosition = TaskOrderingSettings.position(defaults: accountDefaults)
        self.weekStart = WeekLayoutSettings.start(defaults: accountDefaults)
        self.showFullWeekRecurring = (accountDefaults.object(
            forKey: TaskPresentationSettings.showFullWeekRecurringKey
        ) as? Bool) ?? TaskPresentationSettings.showFullWeekRecurringDefault
        self.chatMessageRetention = ChatHistorySettings.retention(defaults: accountDefaults)
        self.chatAttachmentRetention = ChatAttachmentSettings.retention(defaults: accountDefaults)
        self.startupTab = StartupViewSettings.tab(defaults: accountDefaults)
        self.startupBoardIDsByWeekday = StartupViewSettings.boardIDsByWeekday(defaults: accountDefaults)
        self.appRelays = AppRelaySettings.urls(defaults: accountDefaults)
        self.excludedSyncRelayURLs = SyncExcludedRelaySettings.urls(defaults: accountDefaults)
        let dmPushEnabled = TaskifyDMPushSettings.isEnabled(defaults: accountDefaults)
        self.dmPushEnabled = dmPushEnabled
        self.dmPushSelection = TaskifyDMPushSettings.selection(defaults: accountDefaults)
        self.dmPushRelayURL = TaskifyDMPushSettings.relayURL(defaults: accountDefaults)
        self.dmPushServerURL = TaskifyDMPushSettings.serverURL(defaults: accountDefaults)
        self.dmPushStatus = dmPushEnabled ? "Enabled" : "Off"
        self.bibleTrackerStore = BibleTrackerStore(defaults: accountDefaults)
        self.appStateLedger = AppModel.loadAppStateLedger(defaults: accountDefaults)
        self.accountBackupBoardTombstonesByAccount = AppModel.loadAccountBackupBoardTombstones(
            defaults: accountDefaults
        )
        if dmPushEnabled, let expectedAccountID {
            DMPushNotificationSharedSettings.saveSelection(
                dmPushSelection,
                accountID: expectedAccountID
            )
        }
        bibleTrackerStore.onLocalChange = { [weak self] _ in
            self?.scheduleAppStatePublish(AppStateSyncContract.bibleTrackerDTag)
        }
        // Settings chosen before they were mirrored reach the App Group on the next launch.
        mirrorDeviceTaskSettings()
        Task { await load() }
    }

    deinit {
        taskCreatorProfileBatch?.cancel()
        saveTask?.cancel()
        widgetReloadTask?.cancel()
        searchIndexTask?.cancel()
        syncListenerTask?.cancel()
        taskPublicationTask?.cancel()
        pendingTaskRepublishTask?.cancel()
        notificationTask?.cancel()
        accountBackupSearchTask?.cancel()
        accountBackupPublishTask?.cancel()
        contactRefreshTask?.cancel()
        contactPublishTask?.cancel()
        pendingContactUpserts.removeAll()
        pendingContactDeletions.removeAll()
        commandPermissionReceiptInbox = BotCommandPermissionReceiptInbox()
        relayDependentRefreshTask?.cancel()
        sharedInboxProcessingTask?.cancel()
        deferredStartupTask?.cancel()
        ownProfileLoadTask?.cancel()
        appStateFetchTask?.cancel()
        appStatePublishTasks.values.forEach { $0.cancel() }
        relayHistorySettleTask?.cancel()
        openTaskVerificationTask?.cancel()
        shareRefreshTask?.cancel()
    }

    /// Fences all callbacks and outbound work before the Keychain identity is changed for another
    /// account. The old model must be quiesced before `identityStore.save(target)` so an in-flight
    /// task can never sign old content with the newly active key.
    func stopForAccountSwitch() async {
        undoNotice = nil
        #if os(iOS)
        chatDrafts.removeAll()
        #endif
        guard isAccountActive else { return }
        isAccountActive = false
        cancelAccountWork()
        cachedIdentity = nil
        await syncEngine.stop()
        await syncEngine.setIdentity(nil)
        await notificationCoordinator.cancelAllScheduledNotifications()
    }

    private func cancelAccountWork() {
        taskCreatorProfileBatch?.cancel()
        saveTask?.cancel()
        widgetReloadTask?.cancel()
        searchIndexTask?.cancel()
        syncListenerTask?.cancel()
        taskPublicationTask?.cancel()
        pendingTaskRepublishTask?.cancel()
        notificationTask?.cancel()
        accountBackupSearchTask?.cancel()
        accountBackupPublishTask?.cancel()
        contactRefreshTask?.cancel()
        contactPublishTask?.cancel()
        pendingContactUpserts.removeAll()
        pendingContactDeletions.removeAll()
        commandPermissionReceiptInbox = BotCommandPermissionReceiptInbox()
        relayDependentRefreshTask?.cancel()
        sharedInboxProcessingTask?.cancel()
        deferredStartupTask?.cancel()
        ownProfileLoadTask?.cancel()
        appStateFetchTask?.cancel()
        appStatePublishTasks.values.forEach { $0.cancel() }
        relayHistorySettleTask?.cancel()
        openTaskVerificationTask?.cancel()
        shareRefreshTask?.cancel()
    }

    var visibleBoards: [Board] {
        snapshotLookupCache.visibleBoards(snapshot: tasksSnapshot)
    }
    var boardsForManagement: [Board] {
        tasksSnapshot.boards.filter { !$0.hidden && $0.kind != .bible }
    }
    var selectedBoard: Board? {
        let snapshot = tasksSnapshot
        let boards = snapshotLookupCache.visibleBoards(snapshot: snapshot)
        return boards.first { $0.id == snapshot.selectedBoardID } ?? boards.first
    }
    var selectedBoardID: String { tasksSnapshot.selectedBoardID }
    var sharedInboxItems: [SharedInboxItem] { inboxSnapshot.sharedInbox }
    var sharedContactInboxItems: [SharedContactInboxItem] { inboxSnapshot.sharedContactInbox }
    var sharedCalendarInviteItems: [SharedCalendarInviteInboxItem] { inboxSnapshot.sharedCalendarInvites }
    var sharedBoardInboxItems: [SharedBoardInboxItem] { inboxSnapshot.sharedBoardInbox }
    var taskifyEvents: [TaskifyEvent] {
        snapshotLookupCache.acceptedTaskifyEvents(snapshot: tasksSnapshot)
    }
    var taskifyEventIDs: Set<String> {
        snapshotLookupCache.taskifyEventIDs(snapshot: tasksSnapshot)
    }
    var pendingSharedInboxCount: Int { inboxSnapshot.pendingSharedInboxCount }
    var activeTaskIDs: Set<String> {
        snapshotLookupCache.activeTaskIDs(snapshot: tasksSnapshot)
    }
    var recentSharedTaskRecipients: [SharedTaskRecipient] { tasksSnapshot.recentSharedTaskRecipients }
    var nostrContacts: [NostrContact] { inboxSnapshot.contactDirectory }
    var directMessageThreads: [NostrDirectMessageThread] {
        snapshotLookupCache.directMessageThreads(snapshot: chatAndInboxSnapshot)
    }
    var directMessageUnreadCount: Int {
        chatSnapshot.directMessageUnreadCount(in: directMessageThreads)
    }
    var storedDirectMessageCount: Int { chatSnapshot.directMessages?.count ?? 0 }
    var groupConversations: [NostrGroupConversation] { chatSnapshot.groupConversations }
    var syncIsOnline: Bool {
        if case .online = syncState { return true }
        return false
    }

    func taskifyEventRSVPs(for eventID: String) -> [TaskifyEventRSVPResponse] {
        taskifyEventRSVPsByEventID[eventID] ?? []
    }

    func isRefreshingTaskifyEventRSVPs(for eventID: String) -> Bool {
        refreshingTaskifyEventRSVPIDs.contains(eventID)
    }

    func taskifyEventRSVPRefreshIsUnavailable(for eventID: String) -> Bool {
        unavailableTaskifyEventRSVPIDs.contains(eventID)
    }

    // MARK: - App relays

    /// The account-level relay set. These are the relays Taskify itself uses: they seed the
    /// relay list of every new board, and they carry direct messages, shared tasks and the
    /// encrypted account backup. Changing them deliberately leaves existing boards alone —
    /// a board keeps whatever relays it was created with or joined on, editable per board.
    var appRelayURLs: [String] { appRelays }

    var appRelaysAreDefault: Bool {
        appRelays == TaskifyRelayDefaults.urls
    }

    enum AppRelayChangeResult: Equatable {
        case changed
        case invalidURL
        case duplicate
        case lastRelay
    }

    func addAppRelay(_ relayURL: String) -> AppRelayChangeResult {
        guard let normalized = TaskifyRelayURL.normalize(relayURL) else { return .invalidURL }
        guard !appRelays.contains(normalized) else { return .duplicate }
        applyAppRelays(appRelays + [normalized])
        return .changed
    }

    /// Refuses to remove the last one — an empty app relay set would leave new boards, direct
    /// messages and account backup with nowhere to publish.
    func removeAppRelay(_ relayURL: String) -> AppRelayChangeResult {
        guard let normalized = TaskifyRelayURL.normalize(relayURL) else { return .invalidURL }
        guard appRelays.count > 1 else { return .lastRelay }
        guard appRelays.contains(normalized) else { return .invalidURL }
        applyAppRelays(appRelays.filter { $0 != normalized })
        return .changed
    }

    func restoreDefaultAppRelays() {
        applyAppRelays(TaskifyRelayDefaults.urls)
    }

    private func applyAppRelays(_ urls: [String], fromSync: Bool = false) {
        let normalized = TaskifyRelayURL.normalizedList(urls)
        guard !normalized.isEmpty, normalized != appRelays else { return }
        if !fromSync {
            accountBackupLocalEdits.changeAppRelays(to: normalized, from: appRelays)
            persistAccountBackupLocalEdits()
        }
        appRelays = normalized
        AppRelaySettings.setURLs(normalized, defaults: accountDefaults)
        guard !fromSync else { return }
        reconfigureSync()
        restartContactsAfterRelayChange()
        restartAppStateSyncAfterRelayChange()
        loadOwnProfileIfNeeded()
        scheduleAccountBackupPublish(immediate: true)
    }

    enum SyncRelayExclusionResult: Equatable {
        case changed
        case invalidURL
        case pushRelayLocked
    }

    /// Removes a relay from this device's sync list. Device-local — nothing is published; the
    /// engine stops connecting to the relay and completes queued changes that only waited on it.
    func excludeSyncRelay(_ relayURL: String) -> SyncRelayExclusionResult {
        guard let normalized = TaskifyRelayURL.normalize(relayURL) else { return .invalidURL }
        if dmPushEnabled,
           normalized == (TaskifyRelayURL.normalize(dmPushRelayURL) ?? dmPushRelayURL) {
            return .pushRelayLocked
        }
        guard !excludedSyncRelayURLs.contains(normalized) else { return .changed }
        var updated = excludedSyncRelayURLs
        updated.insert(normalized)
        excludedSyncRelayURLs = updated
        SyncExcludedRelaySettings.setURLs(updated, defaults: accountDefaults)
        reconfigureSync()
        return .changed
    }

    /// Returns a removed relay to the sync list.
    func restoreSyncRelay(_ relayURL: String) {
        guard let normalized = TaskifyRelayURL.normalize(relayURL),
              excludedSyncRelayURLs.contains(normalized) else { return }
        var updated = excludedSyncRelayURLs
        updated.remove(normalized)
        excludedSyncRelayURLs = updated
        SyncExcludedRelaySettings.setURLs(updated, defaults: accountDefaults)
        reconfigureSync()
        if accountBackupLocalEdits.hasPendingEdits {
            lastQueuedAccountBackup = nil
            scheduleAccountBackupPublish()
        }
    }

    /// Reloads the queue diagnostics shown on the settings screen. Called when the queued-change
    /// count changes and when the sync card appears.
    func refreshPendingPublishRecords() async {
        let records = await syncEngine.pendingOutboxRecords()
        guard records != pendingPublishRecords else { return }
        pendingPublishRecords = records
    }

    /// Friendly name for an outbox scope in the queue diagnostics. Known non-board scopes map to
    /// their feature; board scopes resolve to the board's name.
    func pendingPublishScopeLabel(_ scope: String) -> String {
        switch scope {
        case Self.accountBackupOutboxScope: return "Account backup"
        case "__taskify-app-state__": return "Bible, scripture and chat sync"
        case Self.contactsOutboxScope: return "Contacts"
        case Self.nip17PreferencesOutboxScope: return "Inbox preference"
        case Self.sharedInboxOutboxScope: return "Shared inbox"
        default:
            if let board = snapshot.boards.first(where: { $0.id == scope }) {
                return board.name
            }
            return "Board"
        }
    }

    func task(withID taskID: String) -> TaskItem? {
        snapshotLookupCache.task(id: taskID, snapshot: tasksSnapshot)
    }

    func board(withID boardID: String) -> Board? {
        snapshotLookupCache.board(id: boardID, snapshot: tasksSnapshot)
    }

    func directMessages(with peerPublicKey: String) -> [NostrDirectMessage] {
        snapshotLookupCache.directMessages(with: peerPublicKey, snapshot: chatSnapshot)
    }

    func directMessageReactions(for message: NostrDirectMessage) -> [NostrDirectMessageReaction] {
        chatSnapshot.directMessageReactions(for: message)
    }

    func directMessageReactionLookup(
        peerPublicKey: String
    ) -> [String: [NostrDirectMessageReaction]] {
        Dictionary(
            grouping: (chatSnapshot.directMessageReactions ?? []).filter {
                !$0.isRemoval && $0.peerPublicKey == peerPublicKey
            },
            by: \.targetEventID
        )
    }

    func isDirectMessageThreadArchived(_ peerPublicKey: String) -> Bool {
        chatAndInboxSnapshot.isDirectMessageThreadArchived(peerPublicKey)
    }

    func isDirectMessagePeerBlocked(_ peerPublicKey: String) -> Bool {
        chatSnapshot.isDirectMessagePeerBlocked(peerPublicKey)
    }

    func isDirectMessageGroupMuted(_ groupID: String) -> Bool {
        chatSnapshot.isDirectMessageGroupMuted(groupID)
    }

    func hasLeftDirectMessageGroup(_ groupID: String) -> Bool {
        chatSnapshot.hasLeftDirectMessageGroup(groupID)
    }

    func groupConversation(id: String) -> NostrGroupConversation? {
        snapshotLookupCache.group(id: id, snapshot: chatSnapshot)
    }

    @discardableResult
    func createGroupConversation(name: String, memberPublicKeys: [String]) throws -> String {
        let timestamp = nextNostrTimestamp()
        guard !identityPublicKey.isEmpty,
              let group = NostrGroupConversation(
                name: name,
                memberPublicKeys: memberPublicKeys + [identityPublicKey],
                createdAt: timestamp,
                nameUpdatedAt: timestamp
              ),
              group.memberPublicKeys.count >= 3 else {
            throw NostrDirectMessageError.invalidGroup
        }
        if snapshot.upsertGroupConversation(group) { scheduleSave() }
        return group.groupID
    }

    /// Renames a group using the PWA's metadata-only NIP-17 rumor contract.
    /// The local metadata is updated first so the rename remains usable offline;
    /// every later group message also carries the latest subject as a fallback.
    @discardableResult
    func renameGroupConversation(groupID: String, name: String) async throws -> Bool {
        let nextName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !nextName.isEmpty else { throw NostrDirectMessageError.emptyGroupName }
        let identity = try outboundIdentity()
        guard let group = snapshot.groupConversation(id: groupID) else {
            throw NostrDirectMessageError.groupUnavailable
        }
        guard group.memberPublicKeys.contains(identity.publicKeyHex) else {
            throw NostrDirectMessageError.invalidGroup
        }
        guard nextName != group.name else { return true }

        let timestamp = nextNostrTimestamp(after: group.nameUpdatedAt ?? group.createdAt)
        guard let renamedGroup = NostrGroupConversation(
            name: nextName,
            memberPublicKeys: group.memberPublicKeys,
            createdAt: group.createdAt,
            nameUpdatedAt: timestamp
        ) else { throw NostrDirectMessageError.invalidGroup }
        if snapshot.upsertGroupConversation(renamedGroup) { scheduleSave() }

        if nip17InboxRelayURLs.isEmpty { await ensureNIP17InboxRelayPreference() }
        let senderRelays = effectiveNIP17InboxRelayURLs
        let relayMap = await groupDeliveryRelays(group: renamedGroup, identity: identity)
        let recipientRelays = relayMap.values.flatMap { $0 }
        let recipientCount = renamedGroup.memberPublicKeys.filter {
            $0 != identity.publicKeyHex
        }.count
        guard relayMap.count == recipientCount,
              !recipientRelays.isEmpty,
              !senderRelays.isEmpty else { return false }

        let rumor = try NIP17Rumor(
            publicKey: identity.publicKeyHex,
            createdAt: timestamp,
            kind: NIP17GiftWrap.rumorKind,
            tags: renamedGroup.memberPublicKeys.map { ["p", $0] } + [["subject", nextName]],
            content: ""
        )
        let recipientPlans = renamedGroup.memberPublicKeys.compactMap {
            member -> (String, Data, [String])? in
            guard member != identity.publicKeyHex,
                  let publicKey = NostrPublicKey.parse(member),
                  let relays = relayMap[member],
                  !relays.isEmpty else { return nil }
            return (member, publicKey, relays)
        }
        let wrapped = try await TaskifyRelayProofOfWork.prepare(difficulty: 0) {
            let recipientWraps = try recipientPlans.map { member, publicKey, relays in
                GroupGiftWrapDelivery(
                    memberPublicKey: member,
                    wrap: try NIP17GiftWrap.wrapForOutbox(
                        rumor: rumor,
                        sender: identity,
                        recipientPublicKey: publicKey
                    ),
                    relayURLs: relays
                )
            }
            let selfWrap = try NIP17GiftWrap.wrapForOutbox(
                rumor: rumor,
                sender: identity,
                recipientPublicKey: identity.publicKey
            )
            return (recipientWraps, selfWrap)
        }

        let allRelays = TaskifyRelayURL.normalizedList(senderRelays + recipientRelays)
        let expiresAt = Date().addingTimeInterval(48 * 60 * 60)
        var requests = wrapped.0.map { delivery in
            TaskSyncRelayPublishRequest(
                event: delivery.wrap.event,
                relayURLs: delivery.relayURLs,
                outboxScope: Self.directMessagesOutboxScope,
                recordID: "group-metadata:\(renamedGroup.groupID):\(delivery.memberPublicKey)",
                acknowledgementPolicy: .firstRelay,
                expiresAt: expiresAt,
                encryptedProofOfWorkKey: delivery.wrap.encryptedProofOfWorkKey
            )
        }
        requests.append(TaskSyncRelayPublishRequest(
            event: wrapped.1.event,
            relayURLs: senderRelays,
            outboxScope: Self.directMessagesOutboxScope,
            recordID: "group-metadata:\(renamedGroup.groupID):sender",
            acknowledgementPolicy: .firstRelay,
            expiresAt: expiresAt,
            encryptedProofOfWorkKey: wrapped.1.encryptedProofOfWorkKey
        ))
        try await syncEngine.enqueueForPublish(requests)
        let boards = snapshot.boardsForSync
        Task { [syncEngine] in
            await syncEngine.configure(
                boards: boards,
                auxiliaryRelayURLs: allRelays,
                inboxPublicKey: identity.publicKeyHex,
                inboxRelayURLs: senderRelays
            )
        }
        return true
    }

    func nostrContact(publicKey: String) -> NostrContact? {
        snapshotLookupCache.contact(publicKey: publicKey, snapshot: inboxSnapshot)
    }

    func markBoardAsShared(boardID: String) {
        guard isAccountActive, !identityPublicKey.isEmpty,
              locallySharedBoardTags.insert(BoardCrypto.boardTag(for: boardID)).inserted else { return }
        taskCreatorSharedBoardStatus.removeAll(keepingCapacity: true)
        accountDefaults.set(locallySharedBoardTags.sorted(), forKey: sharedBoardTagsDefaultsKey)
    }

    private var sharedBoardTagsDefaultsKey: String {
        "taskify.sharedBoardTags.\(identityPublicKey)"
    }

    func taskCreatorKey(for task: TaskItem, board: Board) -> String? {
        guard !identityPublicKey.isEmpty, board.kind == .list || board.kind == .week,
              let createdBy = task.createdBy else { return nil }
        let author = createdBy == identityPublicKey ? identityPublicKey : NostrPublicKey.parse(createdBy)?.hexString
        if author != identityPublicKey { return author }
        return hasSharedTaskAttribution(on: board) ? author : nil
    }

    private func hasSharedTaskAttribution(on board: Board) -> Bool {
        let snapshot = tasksSnapshot
        let receivedShares = inboxSnapshot.sharedBoardInboxItems ?? []
        let localShares = locallySharedBoardTags
        if let cached = taskCreatorSharedBoardStatus[board.id] { return cached }

        let parents = snapshot.boards.filter { parent in
            parent.kind == .compound && parent.children.contains(where: board.matchesReference)
        }
        let shareBoardIDs = [board.effectiveNostrBoardID] + parents.map(\.effectiveNostrBoardID)
        if shareBoardIDs.contains(where: { localShares.contains(BoardCrypto.boardTag(for: $0)) })
            || receivedShares.contains(where: {
                $0.status == .accepted && shareBoardIDs.contains($0.board.boardID)
            }) {
            taskCreatorSharedBoardStatus[board.id] = true
            return true
        }

        let relatedBoards = Set([board.id] + parents.flatMap { parent in
            snapshot.compoundChildBoards(for: parent.id).map(\.id)
        })
        let hasCollaborator = relatedBoards.contains { id in
            snapshotLookupCache.taskAuthorKeys(boardID: id, snapshot: snapshot)
                .contains { $0 != identityPublicKey }
        }
        taskCreatorSharedBoardStatus[board.id] = hasCollaborator
        return hasCollaborator
    }

    func taskCreatorContact(publicKey: String) -> NostrContact? {
        var contact = publicKey == identityPublicKey
            ? ownContactRepresentation
            : nostrContact(publicKey: publicKey)
        if contact == nil { contact = NostrContact(publicKeyValue: publicKey) }
        if let profile = taskCreatorProfiles[publicKey],
           profile.eventCreatedAt > (contact?.profile?.eventCreatedAt ?? -1) {
            contact?.profile = profile
        }
        return contact
    }

    func requestTaskCreatorProfile(publicKey: String) {
        guard !isLoading, isAccountActive, taskCreatorContact(publicKey: publicKey)?.profile == nil,
              taskCreatorProfileRequestedAt[publicKey].map({ Date().timeIntervalSince($0) > 60 }) ?? true
        else { return }
        pendingTaskCreatorProfileKeys.insert(publicKey)
        guard taskCreatorProfileBatch == nil else { return }
        let account = identityPublicKey
        // Cards often appear together. Batch their public profile lookups into one request per relay.
        taskCreatorProfileBatch = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self, self.acceptsAccountActivity(account) else { return }
            self.taskCreatorProfileBatch = nil
            let keys = self.pendingTaskCreatorProfileKeys.sorted()
            self.pendingTaskCreatorProfileKeys.removeAll()
            let relays = TaskifyRelayURL.normalizedList(
                self.contactsSyncRelayURLs + keys.flatMap { self.nostrContact(publicKey: $0)?.relayURLs ?? [] }
            )
            let requestedAt = Date()
            for key in keys { self.taskCreatorProfileRequestedAt[key] = requestedAt }
            let profiles = await NostrContactFinder.profiles(
                publicKeys: keys,
                relayURLs: relays,
                fetcher: self.syncEngine
            )
            guard self.acceptsAccountActivity(account), !profiles.isEmpty else { return }
            self.taskCreatorProfiles.merge(profiles) { current, fetched in
                fetched.eventCreatedAt >= current.eventCreatedAt ? fetched : current
            }
        }
    }

    // Bot commands (NIP-51 kind 30078, d-tag taskify-bot-commands). The
    // published list itself is the signal that a peer is a bot: the chat
    // composer shows its commands in a Telegram-style "/" menu. The cache is
    // persisted (UserDefaults) so commands are available instantly at launch.
    private let botCommandsCache = BotCommandsCache()
    private var botCommandsInFlight: Set<String> = []
    /// Bumped whenever a peer's cached commands change, so views reading
    /// `botCommands(publicKey:)`/`isBot(publicKey:)` re-render.
    private(set) var botCommandsVersion = 0

    func botCommands(publicKey: String) -> [BotCommand]? {
        // Touching the version var registers the observation dependency, so
        // views re-render when a background refresh saves new commands.
        _ = botCommandsVersion
        return botCommandsCache.authorizedCommands(for: publicKey, identityPublicKey: identityPublicKey)
    }

    /// True when the peer is known to be a bot (has a cached commands list).
    func isBot(publicKey: String) -> Bool {
        _ = botCommandsVersion
        return botCommandsCache.commands(for: publicKey) != nil
    }

    private var voiceGrants: [String: (String, Date)] = [:]

    private var callPeers: Set<String> = []

    var incomingCallIdentity: NostrIdentity? {
        guard isAccountActive, BotCallRequest.supportsCalls(advertisedInbox: nip17InboxRelayURLs),
              cachedIdentity?.publicKeyHex == identityPublicKey else { return nil }
        return cachedIdentity
    }

    func incomingCallerName(_ peer: String) -> String? {
        guard incomingCallIdentity != nil, peer != identityPublicKey, !isDirectMessagePeerBlocked(peer) else { return nil }
        return nostrContact(publicKey: peer)?.displayName ?? "Unknown · \(peer.prefix(8))…\(peer.suffix(6))"
    }

    func voiceCallRequest(peer: String, name: String) -> BotCallRequest? {
        let key = "\(identityPublicKey):\(peer)"
        guard peer != identityPublicKey, !isDirectMessagePeerBlocked(peer), callPeers.contains(key),
              let identity = try? activeIdentity(), identity.publicKeyHex == identityPublicKey else { return nil }
        if isBot(publicKey: peer) {
            guard let (endpoint, expiry) = voiceGrants[key], expiry > Date(),
                  botCommands(publicKey: peer)?.isEmpty == false else { return nil }
            return BotCallRequest(endpoint: endpoint, bot: peer, identity: identity, name: name)
        }
        return BotCallRequest(endpoint: BotCallRequest.peerEndpoint, bot: peer, identity: identity, name: name, isPeer: true)
    }

    func refreshBotCommands(publicKey: String, force: Bool = false) async {
        let account = identityPublicKey
        guard let parsed = NostrPublicKey.parse(publicKey)?.hexString else { return }
        let key = "\(account):\(parsed)"
        guard !botCommandsInFlight.contains(key),
              botCommandsCache.shouldRefresh(publicKey: parsed, force: force) else { return }
        botCommandsInFlight.insert(key)
        defer { botCommandsInFlight.remove(key) }
        let identity = try? activeIdentity()
        // Public command lists may be updated on either inbox or discovery relays.
        #if DEBUG
        if ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_CHAT_FIXTURE"] == "1" { return }
        #endif
        // Delivery fallbacks are not evidence that the recipient uses Taskify.
        callPeers.remove(key)
        let relays = await NIP17InboxRelayResolver.resolveAdvertised(
            recipientPublicKey: parsed,
            discoveryRelayURLs: appRelays,
            allowStale: false
        )
        guard acceptsAccountActivity(account) else { return }
        if BotCallRequest.supportsCalls(advertisedInbox: relays) { callPeers.insert(key) }
        guard let catalog = await BotCommandFinder.catalog(
            publicKey: parsed,
            relayURLs: TaskifyRelayURL.normalizedList(relays + appRelays),
            identity: identity
        ), acceptsAccountActivity(account) else { return }
        guard botCommandsCache.save(catalog, for: parsed) else { return }
        voiceGrants[key] = catalog.voiceEndpoint.map { ($0, catalog.voiceExpiry) }
        botCommandsVersion += 1
    }

    func markDirectMessageThreadRead(peerPublicKey: String) {
        let through = directMessages(with: peerPublicKey).lazy
            .filter(\.isIncoming)
            .map(\.createdAt)
            .max() ?? 0
        var updated = storedSnapshot
        guard updated.advanceDirectMessageRead(peerPublicKey: peerPublicKey, through: through) else { return }
        snapshot = updated
        scheduleSave()
        // The Watch cache owns its own unread badges; converging them is the phone's entire
        // outbound chat traffic. The companion `through:` variant is the Watch-originated
        // echo path and must not bounce the read back.
#if os(iOS)
        TaskifyWatchBridge.shared.pushChatReadUpdate(
            conversationID: peerPublicKey,
            through: through
        )
#endif
    }

    @discardableResult
    func markDirectMessageThreadRead(peerPublicKey: String, through timestamp: Int) -> Bool {
        var updated = snapshot
        guard updated.mergeCompanionDirectMessageRead(
            peerPublicKey: peerPublicKey,
            through: timestamp
        ) else { return false }
        snapshot = updated
        scheduleSave()
        return true
    }

    func archiveDirectMessageThread(peerPublicKey: String) {
        guard snapshot.archiveDirectMessageThread(peerPublicKey: peerPublicKey) else { return }
        undoNotice = UndoNotice(message: "Conversation archived", action: .unarchiveChat(peer: peerPublicKey))
        scheduleSave()
    }

    func unarchiveDirectMessageThread(peerPublicKey: String) {
        guard snapshot.unarchiveDirectMessageThread(peerPublicKey: peerPublicKey) else { return }
        if case let .unarchiveChat(peer) = undoNotice?.action, peer == peerPublicKey { undoNotice = nil }
        scheduleSave()
    }

    func deleteDirectMessageThread(peerPublicKey: String) {
        #if os(iOS)
        chatDrafts.removeValue(forKey: peerPublicKey)
        #endif
        guard snapshot.deleteDirectMessageThread(peerPublicKey: peerPublicKey) else { return }
        scheduleSave()
    }

    func setChatMessageRetention(_ retention: ChatMessageRetention) {
        guard retention != chatMessageRetention else { return }
        ChatHistorySettings.setRetention(retention, defaults: accountDefaults)
        chatMessageRetention = retention
        if let cutoff = retention.cutoffTimestamp(),
           snapshot.pruneDirectMessageHistory(olderThan: cutoff).changed {
            scheduleSave()
        }
        recordAccountBackupSettingEdit([ChatHistorySettings.pwaSettingsKey])
    }

    func setChatAttachmentRetention(_ retention: ChatAttachmentRetention) {
        guard retention != chatAttachmentRetention else { return }
        ChatAttachmentSettings.setRetention(retention, defaults: accountDefaults)
        chatAttachmentRetention = retention
        scheduleShareRefresh()
    }

    func clearDirectMessageHistory() {
        #if os(iOS)
        chatDrafts.removeAll()
        #endif
        guard snapshot.clearDirectMessageHistory().changed else { return }
        scheduleSave()
    }

    func setDirectMessagePeerBlocked(_ peerPublicKey: String, blocked: Bool) {
        guard snapshot.setDirectMessagePeerBlocked(peerPublicKey, blocked: blocked) else { return }
        if blocked {
            _ = snapshot.markDirectMessageThreadRead(peerPublicKey: peerPublicKey)
        }
        scheduleSave()
    }

    func setDirectMessageGroupMuted(_ groupID: String, muted: Bool) {
        guard snapshot.setDirectMessageGroupMuted(groupID, muted: muted) else { return }
        if muted {
            _ = snapshot.markDirectMessageThreadRead(peerPublicKey: groupID)
        }
        scheduleSave()
    }

    func setDirectMessageGroupLeft(_ groupID: String, left: Bool) {
        guard snapshot.setDirectMessageGroupLeft(groupID, left: left) else { return }
        scheduleSave()
    }

    func taskCount(forBoardID boardID: String) -> Int {
        snapshotLookupCache.taskCount(boardID: boardID, snapshot: tasksSnapshot)
    }

    func completedTaskCount(forBoardID boardID: String) -> Int {
        let scopeIDs: Set<String>
        if let board = board(withID: boardID), board.kind == .compound {
            scopeIDs = Set([boardID] + compoundChildBoards(for: boardID).map(\.id))
        } else {
            scopeIDs = [boardID]
        }
        return snapshotLookupCache.completedTaskCount(boardIDs: scopeIDs, snapshot: tasksSnapshot)
    }

    func boardUpcomingRows(for board: Board, now: Date = Date()) -> [BoardUpcomingRow] {
        snapshotLookupCache.boardUpcomingRows(boardID: board.id, snapshot: tasksSnapshot, now: now)
    }

    func boardCompletedTasks(for board: Board) -> [TaskItem] {
        snapshotLookupCache.boardCompletedTasks(boardID: board.id, snapshot: tasksSnapshot)
    }

    func boardEvents(boardID: String, columnID: String, weekday: WeekdayColumn? = nil) -> [TaskifyEvent] {
        snapshotLookupCache.boardEvents(
            boardID: boardID,
            columnID: columnID,
            weekday: weekday,
            snapshot: tasksSnapshot,
            weekStartsOn: weekStart
        )
    }

    func tasks(
        for weekday: WeekdayColumn,
        includeCompleted: Bool,
        sortMode: UpcomingSortMode = .manual,
        sortDirection: UpcomingSortDirection = .ascending
    ) -> [TaskItem] {
        guard let boardID = selectedBoard?.id else { return [] }
        return snapshotLookupCache.tasks(
            boardID: boardID,
            columnID: weekday.rawValue,
            includeCompleted: includeCompleted,
            sortMode: sortMode,
            sortDirection: sortDirection,
            snapshot: tasksSnapshot,
            weekStartsOn: weekStart,
            calendar: weekCalendar
        )
    }

    func tasks(
        forColumnID columnID: String,
        includeCompleted: Bool,
        sortMode: UpcomingSortMode = .manual,
        sortDirection: UpcomingSortDirection = .ascending
    ) -> [TaskItem] {
        guard let boardID = selectedBoard?.id else { return [] }
        return snapshotLookupCache.tasks(
            boardID: boardID,
            columnID: columnID,
            includeCompleted: includeCompleted,
            sortMode: sortMode,
            sortDirection: sortDirection,
            snapshot: tasksSnapshot,
            weekStartsOn: weekStart,
            calendar: weekCalendar
        )
    }

    func tasks(
        boardID: String,
        columnID: String,
        includeCompleted: Bool,
        includeUpcoming: Bool = false,
        sortMode: UpcomingSortMode = .manual,
        sortDirection: UpcomingSortDirection = .ascending
    ) -> [TaskItem] {
        snapshotLookupCache.tasks(
            boardID: boardID,
            columnID: columnID,
            includeCompleted: includeCompleted,
            includeUpcoming: includeUpcoming,
            sortMode: sortMode,
            sortDirection: sortDirection,
            snapshot: tasksSnapshot,
            weekStartsOn: weekStart,
            calendar: weekCalendar
        )
    }

    func compoundChildBoards(for boardID: String) -> [Board] {
        tasksSnapshot.compoundChildBoards(for: boardID)
    }

    func upcomingTasks(searchText: String = "") -> [TaskItem] {
        let tasks = tasksSnapshot.upcomingTasks(from: Date())
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return tasks }
        return tasks.filter {
            $0.title.localizedCaseInsensitiveContains(query) ||
            $0.note.localizedCaseInsensitiveContains(query)
        }
    }

    func selectBoard(_ boardID: String) {
        var updated = snapshot
        updated.selectBoard(boardID)
        // selectBoard no-ops for unknown or already-selected boards; skip the invalidation and
        // save those would otherwise trigger.
        guard updated != snapshot else { return }
        snapshot = updated
        scheduleSave()
    }

    func addQuickTask(title: String, weekday: WeekdayColumn) {
        guard let boardID = selectedBoard?.id else { return }
        if addPastedTasks(title, boardID: boardID, columnID: weekday.rawValue) { return }
        let dueDate = WeekDateResolver.date(
            for: weekday,
            inWeekContaining: Date(),
            weekStartsOn: weekStart
        )
        guard let task = snapshot.addTask(
            title: title,
            boardID: boardID,
            columnID: weekday.rawValue,
            dueDate: dueDate,
            authorPublicKey: identityPublicKey.nilIfEmpty,
            newTaskPosition: newTaskPosition,
            weekStartsOn: weekStart,
            calendar: weekCalendar
        ) else { return }
        synchronizeTask(task.id)
    }

    func addQuickTask(title: String, columnID: String) {
        guard let board = selectedBoard, board.kind == .list else { return }
        if addPastedTasks(title, boardID: board.id, columnID: columnID) { return }
        guard let task = snapshot.addTask(
            title: title,
            boardID: board.id,
            columnID: columnID,
            dueDate: nil,
            authorPublicKey: identityPublicKey.nilIfEmpty,
            newTaskPosition: newTaskPosition,
            weekStartsOn: weekStart,
            calendar: weekCalendar
        ) else { return }
        synchronizeTask(task.id)
    }

    func addQuickTask(title: String, boardID: String, columnID: String) {
        guard let board = snapshot.boards.first(where: { $0.id == boardID && $0.kind == .list }),
              board.columns.contains(where: { $0.id == columnID }) else { return }
        if addPastedTasks(title, boardID: board.id, columnID: columnID) { return }
        guard let task = snapshot.addTask(
            title: title,
            boardID: board.id,
            columnID: columnID,
            dueDate: nil,
            authorPublicKey: identityPublicKey.nilIfEmpty,
            newTaskPosition: newTaskPosition,
            weekStartsOn: weekStart,
            calendar: weekCalendar
        ) else { return }
        synchronizeTask(task.id)
    }

    /// Quick add doubles as paste, as in the PWA: task JSON from Copy Task (here or in the PWA)
    /// becomes the task it describes. False when the text is an ordinary title.
    private func addPastedTasks(_ text: String, boardID: String, columnID: String) -> Bool {
        guard let deliveries = TaskClipboard.tasks(in: text) else { return false }
        let addedIDs = deliveries.compactMap { delivery in
            snapshot.addPastedTask(
                delivery,
                boardID: boardID,
                columnID: columnID,
                authorPublicKey: identityPublicKey.nilIfEmpty,
                newTaskPosition: newTaskPosition,
                weekStartsOn: weekStart,
                calendar: weekCalendar
            )?.id
        }
        guard !addedIDs.isEmpty else { return true }
        synchronizeTasks(addedIDs)
        if showFullWeekRecurring { ensureFullWeekTaskRecurrences() }
        refreshNotifications(requestPermission: false)
        return true
    }

    /// Puts a task on the clipboard in the JSON the PWA's Copy Task uses, for pasting into any
    /// board's New Task field on either client.
    @discardableResult
    func copyTask(_ taskID: String) -> Bool {
        guard let task = task(withID: taskID), let text = TaskClipboard.string(for: task) else { return false }
        #if os(iOS)
        UIPasteboard.general.string = text
        return true
        #else
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    /// Creates a fully configured task in one local transaction, then publishes only the finished
    /// record. The full editor uses this for a new-task draft so cancelling never leaks an
    /// "Untitled" placeholder to storage or Nostr.
    @discardableResult
    func addDetailedTask(
        id: String,
        title: String,
        note: String,
        boardID: String,
        columnID: String?,
        dueDate: Date?,
        dueDateEnabled: Bool,
        dueTimeEnabled: Bool,
        dueTimeZone: String?,
        urgent: Bool,
        priority: TaskPriority?,
        subtasks: [TaskSubtask],
        recurrence: TaskRecurrence?,
        reminders: [TaskReminder],
        reminderTime: String?,
        images: [String],
        documents: [TaskDocument]
    ) -> TaskItem? {
        guard let created = snapshot.addTask(
            id: id,
            title: title,
            boardID: boardID,
            columnID: columnID,
            dueDate: dueDateEnabled ? dueDate : nil,
            note: note,
            priority: priority,
            authorPublicKey: identityPublicKey.nilIfEmpty,
            newTaskPosition: newTaskPosition,
            weekStartsOn: weekStart,
            calendar: weekCalendar
        ) else { return nil }

        let configured = snapshot.updateTask(
            taskID: created.id,
            title: title,
            note: note,
            dueDate: dueDate,
            dueDateEnabled: dueDateEnabled,
            dueTimeEnabled: dueTimeEnabled,
            dueTimeZone: dueTimeEnabled ? (dueTimeZone ?? TimeZone.current.identifier) : nil,
            priority: priority,
            columnID: columnID,
            subtasks: subtasks,
            recurrence: recurrence,
            reminders: reminders,
            reminderTime: reminderTime,
            editorPublicKey: identityPublicKey.nilIfEmpty,
            calendar: weekCalendar,
            weekStartsOn: weekStart
        ) && snapshot.replaceTaskAttachments(
            taskID: created.id,
            images: images,
            documents: documents,
            editorPublicKey: identityPublicKey.nilIfEmpty
        )
        guard configured, let finalTask = task(withID: created.id) else {
            snapshot.tasks.removeAll { $0.id == created.id }
            return nil
        }

        TaskUrgentAlarmPreferences.setEnabled(urgent, for: finalTask)
        synchronizeTask(finalTask.id)
        if showFullWeekRecurring { ensureFullWeekTaskRecurrences() }
        refreshNotifications(requestPermission: !reminders.isEmpty || urgent)
        return task(withID: finalTask.id)
    }

    @discardableResult
    func moveTask(
        _ taskID: String,
        toBoardID targetBoardID: String,
        columnID targetColumnID: String,
        beforeTaskID: String? = nil
    ) -> Bool {
        guard let sourceTask = task(withID: taskID),
              let sourceBoard = board(withID: sourceTask.boardID),
              let result = snapshot.moveTask(
                taskID: taskID,
                toBoardID: targetBoardID,
                columnID: targetColumnID,
                beforeTaskID: beforeTaskID,
                editorPublicKey: identityPublicKey.nilIfEmpty,
                calendar: weekCalendar
              ) else { return false }

        if result.crossedBoards {
            synchronizeTaskMove(
                taskID,
                sourceTask: sourceTask,
                sourceBoard: sourceBoard
            )
            // The moved task's own tombstone-then-publish ordering is handled by
            // synchronizeTaskMove; batch the dependents into one pass.
            synchronizeTasks(result.updatedTaskIDs.filter { $0 != taskID })
        } else if result.updatedTaskIDs.isEmpty {
            scheduleSave()
        } else {
            synchronizeTasks(result.updatedTaskIDs)
        }
        refreshNotifications(requestPermission: false)
        return true
    }

    func addUpcomingTask(title: String, dueDate: Date, boardID: String, listID: String) -> Bool {
        // addTask validates visibility, including linked lists in a visible compound board.
        guard let board = tasksSnapshot.boards.first(where: { $0.id == boardID }),
              board.kind == .week || board.kind == .list else { return false }
        let columnID = board.kind == .week
            ? WeekdayColumn.containing(dueDate, calendar: weekCalendar).rawValue
            : listID
        guard let task = snapshot.addTask(
            title: title,
            boardID: board.id,
            columnID: columnID,
            dueDate: dueDate,
            authorPublicKey: identityPublicKey.nilIfEmpty,
            newTaskPosition: newTaskPosition,
            weekStartsOn: weekStart,
            calendar: weekCalendar
        ) else { return false }
        synchronizeTask(task.id)
        return true
    }

    /// Creates the tasks a dictation session produced, resolving each one onto the same board the
    /// quick-add bar would use. Tasks the model dated land on that date (so a week board files them
    /// under the right weekday); undated ones fall back to today, since every week-board task needs
    /// a column to live in. When the finalizer routed a task to a named board or list (the client
    /// supplies board context at finalize time), that placement wins as long as it resolves to a
    /// visible week/list board; notes, priority, recurrence, reminders, and due-time detection all
    /// carry through, matching what the task editor supports.
    ///
    /// Returns how many were actually created -- the caller reports this back to the user, and a
    /// partial result is possible when a board rejects a task (for example a list board with no
    /// columns).
    @discardableResult
    func addTasksFromVoice(_ tasks: [VoiceFinalTask]) -> Int {
        addTasksFromVoice(tasks, defaultBoardID: selectedBoardID)
    }

    /// Explicit-board counterpart used by the Watch. A stable ID prefix makes delivery
    /// idempotent even if WatchConnectivity retries after the phone created the task but before
    /// its acknowledgement reached the Watch.
    @discardableResult
    func addTasksFromVoice(
        _ tasks: [VoiceFinalTask],
        defaultBoardID: String?,
        taskIDPrefix: String? = nil,
        referenceDate: Date = Date()
    ) -> Int {
        // Watch-created tasks carry stable ids and may already be here: the Watch publishes them to
        // Taskify's own relay first. Those count as applied, and are republished so they reach the
        // board's other relays (the Watch only sends to Taskify's relays).
        let alreadyPresent = taskIDPrefix.map { prefix in
            snapshot.tasks.filter { $0.id.hasPrefix("\(prefix)-") && !$0.isDeleted }.map(\.id)
        } ?? []
        let created = snapshot.addVoiceTasks(
            tasks, defaultBoardID: defaultBoardID, taskIDPrefix: taskIDPrefix,
            authorPublicKey: identityPublicKey.nilIfEmpty, newTaskPosition: newTaskPosition,
            weekStart: weekStart, calendar: weekCalendar, now: referenceDate
        )
        synchronizeTasks(created.map(\.id) + alreadyPresent)
        if !created.isEmpty { refreshNotifications(requestPermission: false) }
        return min(tasks.count, created.count + alreadyPresent.count)
    }

    func previewVoiceTasks(_ tasks: [VoiceFinalTask], defaultBoardID: String?, referenceDate: Date) -> [TaskItem] {
        var preview = snapshot
        return preview.addVoiceTasks(
            tasks, defaultBoardID: defaultBoardID,
            authorPublicKey: identityPublicKey.nilIfEmpty, newTaskPosition: newTaskPosition,
            weekStart: weekStart, calendar: weekCalendar, now: referenceDate
        )
    }

    /// Board/list context for the voice finalizer: visible week and list boards
    /// with their columns, so the model can route spoken tasks to a named board
    /// ("add this to my Errands board") exactly like the PWA does.
    func voiceBoardContexts() -> [VoiceBoardContext] {
        snapshot.boards
            .filter { $0.isVisible && ($0.kind == .week || $0.kind == .list) }
            .map { board in
                VoiceBoardContext(
                    id: board.id,
                    name: board.name,
                    kind: board.kind == .week ? "week" : "lists",
                    columns: board.kind == .list && !board.columns.isEmpty
                        ? board.columns
                            .sorted { $0.order < $1.order }
                            .map { VoiceBoardContext.Column(id: $0.id, name: $0.name) }
                        : nil
                )
            }
    }

    @discardableResult
    func addTaskFromWatch(title: String, boardID: String, commandID: String) -> Bool {
        addTasksFromVoice(
            [VoiceFinalTask(title: title)],
            defaultBoardID: boardID,
            taskIDPrefix: "watch-\(commandID)"
        ) == 1
    }

    @discardableResult
    func addTaskifyEvent(
        title: String,
        details: String,
        location: String,
        startDate: Date,
        endDate: Date,
        isAllDay: Bool,
        boardID requestedBoardID: String,
        columnID requestedColumnID: String? = nil,
        startTimeZoneID: String? = nil,
        reminders: [TaskReminder] = [],
        reminderTime: String? = nil,
        recurrence: TaskRecurrence? = nil,
        participants: [TaskifyEventParticipant] = []
    ) -> Bool {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty,
              let board = snapshot.boards.first(where: {
                  $0.id == requestedBoardID && $0.isVisible && ($0.kind == .week || $0.kind == .list)
              }) else { return false }
        let columnID: String?
        switch board.kind {
        case .week:
            columnID = nil
        case .list:
            let orderedColumns = board.columns.sorted { $0.order < $1.order }
            guard let resolvedColumn = requestedColumnID.flatMap({ requested in
                orderedColumns.first(where: { $0.id == requested })
            }) ?? orderedColumns.first else { return false }
            columnID = resolvedColumn.id
        case .compound, .bible:
            return false
        }
        let eventID = UUID().uuidString
        let order = (snapshot.taskifyEvents ?? [])
            .filter { $0.boardID == board.id }
            .compactMap(\.order)
            .max()
            .map { $0 + 1 } ?? 0
        let resolvedEnd = isAllDay
            ? max(startDate, endDate)
            : (endDate > startDate ? endDate : startDate.addingTimeInterval(60 * 60))
        let resolvedTimeZoneID = startTimeZoneID
            .flatMap { TimeZone(identifier: $0)?.identifier }
            ?? TimeZone.current.identifier
        let normalizedReminders = Self.normalizedTaskifyEventReminders(
            reminders,
            isAllDay: isAllDay
        )
        let normalizedRecurrence = recurrence?.isActive == true ? recurrence : nil
        let event = TaskifyEvent(
            id: eventID,
            boardID: board.id,
            columnID: columnID,
            order: order,
            title: trimmedTitle,
            details: details.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            locations: location.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { [$0] },
            schedule: isAllDay ? .date : .time,
            startDateValue: isAllDay ? Self.taskifyDateValue(startDate) : nil,
            endDateValue: isAllDay ? Self.taskifyDateValue(resolvedEnd) : nil,
            startISO: isAllDay ? nil : Self.taskifyISOValue(startDate),
            endISO: isAllDay ? nil : Self.taskifyISOValue(resolvedEnd),
            startTimeZoneID: isAllDay ? nil : resolvedTimeZoneID,
            endTimeZoneID: isAllDay ? nil : resolvedTimeZoneID,
            reminders: normalizedReminders.isEmpty ? nil : normalizedReminders,
            reminderTime: isAllDay ? Self.normalizedTaskifyEventReminderTime(reminderTime) : nil,
            recurrence: normalizedRecurrence,
            seriesID: normalizedRecurrence == nil ? nil : eventID,
            createdBy: identityPublicKey.nilIfEmpty,
            lastEditedBy: identityPublicKey.nilIfEmpty,
            canonicalAddress: "",
            viewAddress: "",
            eventKey: TaskifyCalendarEventCodec.generateEventKey(),
            inviteToken: "",
            relayURLs: board.syncRelayURLs,
            rsvpStatus: .accepted,
            readOnly: false,
            deleted: false
        )
        let invitationPlan = TaskifyEventInvitationPlanner.prepare(
            event: event,
            participants: participants,
            previousParticipants: [],
            senderPublicKey: identityPublicKey.nilIfEmpty
        )
        _ = snapshot.upsertTaskifyEvent(invitationPlan.event)
        let seriesChanges = snapshot.rebuildTaskifyEventSeries(
            seedID: eventID,
            editorPublicKey: identityPublicKey.nilIfEmpty
        )
        synchronizeTaskifyEvents([eventID] + seriesChanges.allEventIDs)
        queueTaskifyEventInvitations(
            eventID: eventID,
            recipientPublicKeys: invitationPlan.addedRecipientPublicKeys
        )
        refreshNotifications(requestPermission: !normalizedReminders.isEmpty)
        return true
    }

    /// An event's image and documents, as its editor saves them (C8-5).
    struct TaskifyEventAttachments: Equatable {
        var imageURL: String?
        var documents: [TaskDocument]
    }

    @discardableResult
    func updateTaskifyEvent(
        eventID: String,
        title: String,
        details: String,
        location: String,
        startDate: Date,
        endDate: Date,
        isAllDay: Bool,
        boardID requestedBoardID: String? = nil,
        columnID requestedColumnID: String? = nil,
        startTimeZoneID: String? = nil,
        reminders: [TaskReminder]? = nil,
        reminderTime: String? = nil,
        recurrence: TaskRecurrence? = nil,
        participants: [TaskifyEventParticipant]? = nil,
        attachments: TaskifyEventAttachments? = nil
    ) -> Bool {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty,
              let existingEvent = snapshot.taskifyEvents?.first(where: {
                  $0.id == eventID && !$0.isReadOnly && !$0.isDeleted
              }),
              let existingBoardID = existingEvent.boardID else {
            return false
        }
        let targetBoardID = requestedBoardID ?? existingBoardID
        guard let targetBoard = snapshot.boards.first(where: {
            $0.id == targetBoardID && $0.isVisible && ($0.kind == .week || $0.kind == .list)
        }) else { return false }
        let targetColumnID: String?
        switch targetBoard.kind {
        case .week:
            targetColumnID = nil
        case .list:
            let orderedColumns = targetBoard.columns.sorted { $0.order < $1.order }
            guard let resolvedColumn = requestedColumnID.flatMap({ requested in
                orderedColumns.first(where: { $0.id == requested })
            }) ?? orderedColumns.first else { return false }
            targetColumnID = resolvedColumn.id
        case .compound, .bible:
            return false
        }

        let moveResult: TaskifyEventMoveResult?
        if existingBoardID != targetBoardID || existingEvent.columnID != targetColumnID {
            guard let result = snapshot.moveTaskifyEvent(
                eventID: eventID,
                toBoardID: targetBoardID,
                columnID: targetColumnID,
                editorPublicKey: identityPublicKey.nilIfEmpty
            ) else { return false }
            moveResult = result
        } else {
            moveResult = nil
        }

        guard var events = snapshot.taskifyEvents,
              let index = events.firstIndex(where: { $0.id == eventID }) else { return false }
        let previousParticipants = events[index].participants ?? []
        let previousSeriesID = events[index].seriesID
        let wasSeriesSeed = previousSeriesID == eventID
        let resolvedEnd = isAllDay
            ? max(startDate, endDate)
            : (endDate > startDate ? endDate : startDate.addingTimeInterval(60 * 60))
        let resolvedTimeZoneID = startTimeZoneID
            .flatMap { TimeZone(identifier: $0)?.identifier }
            ?? events[index].startTimeZoneID
            ?? TimeZone.current.identifier
        let selectedReminders = reminders ?? events[index].reminders ?? []
        let normalizedReminders = Self.normalizedTaskifyEventReminders(
            selectedReminders,
            isAllDay: isAllDay
        )
        let normalizedRecurrence = recurrence?.isActive == true ? recurrence : nil
        // Edited on its own, a generated occurrence becomes an exception and is published.
        events[index].generated = nil
        events[index].title = trimmedTitle
        events[index].details = details.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        events[index].locations = location.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { [$0] }
        events[index].schedule = isAllDay ? .date : .time
        events[index].startDateValue = isAllDay ? Self.taskifyDateValue(startDate) : nil
        events[index].endDateValue = isAllDay ? Self.taskifyDateValue(resolvedEnd) : nil
        events[index].startISO = isAllDay ? nil : Self.taskifyISOValue(startDate)
        events[index].endISO = isAllDay ? nil : Self.taskifyISOValue(resolvedEnd)
        events[index].startTimeZoneID = isAllDay ? nil : resolvedTimeZoneID
        events[index].endTimeZoneID = isAllDay ? nil : resolvedTimeZoneID
        events[index].reminders = normalizedReminders.isEmpty ? nil : normalizedReminders
        events[index].reminderTime = isAllDay
            ? Self.normalizedTaskifyEventReminderTime(reminderTime ?? events[index].reminderTime)
            : nil
        events[index].recurrence = normalizedRecurrence
        events[index].seriesID = normalizedRecurrence == nil
            ? nil
            : (previousSeriesID ?? events[index].id)
        if let attachments {
            events[index].imageURL = attachments.imageURL?.nilIfEmpty
            events[index].documents = attachments.documents.isEmpty ? nil : attachments.documents
        }
        events[index].lastEditedBy = identityPublicKey.nilIfEmpty
        events[index].deleted = false
        let invitationPlan = TaskifyEventInvitationPlanner.prepare(
            event: events[index],
            participants: participants ?? previousParticipants,
            previousParticipants: previousParticipants,
            senderPublicKey: identityPublicKey.nilIfEmpty
        )
        events[index] = invitationPlan.event
        snapshot.taskifyEvents = events
        let seriesChanges = wasSeriesSeed || (previousSeriesID == nil && normalizedRecurrence != nil)
            ? snapshot.rebuildTaskifyEventSeries(
                seedID: eventID,
                replacingSeriesID: previousSeriesID,
                editorPublicKey: identityPublicKey.nilIfEmpty
            )
            : TaskifyEventSeriesChanges()
        let synchronizedEventIDs = Array(Set(
            [eventID]
                + seriesChanges.allEventIDs
                + (moveResult?.movedEventIDs ?? [])
        ))
        if let moveResult, moveResult.crossedBoards {
            synchronizeTaskifyEventMove(
                sourceEvents: moveResult.sourceEvents,
                targetEventIDs: synchronizedEventIDs
            )
        } else {
            synchronizeTaskifyEvents(synchronizedEventIDs)
        }
        queueTaskifyEventInvitations(
            eventID: eventID,
            recipientPublicKeys: invitationPlan.addedRecipientPublicKeys
        )
        refreshNotifications(requestPermission: !normalizedReminders.isEmpty)
        return true
    }

    func deleteTaskifyEvent(
        _ eventID: String,
        scope: TaskifyEventDeletionScope = .single
    ) {
        let changes = snapshot.deleteTaskifyEvent(
            eventID: eventID,
            scope: scope,
            editorPublicKey: identityPublicKey.nilIfEmpty
        )
        guard !changes.allEventIDs.isEmpty else { return }
        synchronizeTaskifyEvents(changes.allEventIDs)
        refreshNotifications(requestPermission: false)
    }

    func refreshTaskifyEventRSVPs(eventID: String) async {
        guard !refreshingTaskifyEventRSVPIDs.contains(eventID),
              let event = snapshot.taskifyEvents?.first(where: {
                  $0.id == eventID && !$0.isReadOnly && !$0.isDeleted
              }),
              let boardID = event.boardID,
              let board = snapshot.boards.first(where: { $0.id == boardID }),
              !(event.participants ?? []).isEmpty else { return }
        refreshingTaskifyEventRSVPIDs.insert(eventID)
        unavailableTaskifyEventRSVPIDs.remove(eventID)
        defer { refreshingTaskifyEventRSVPIDs.remove(eventID) }

        let relayURLs = TaskifyRelayURL.normalizedList(
            (event.relayURLs ?? [])
                + board.syncRelayURLs
                + appRelays
                + sharedInboxRelayURLs
        )
        let result = await TaskifyEventRSVPResolver.fetch(
            event: event,
            board: board,
            relayURLs: relayURLs
        )
        guard result.reachedRelay else {
            unavailableTaskifyEventRSVPIDs.insert(eventID)
            return
        }
        taskifyEventRSVPsByEventID[eventID] = result.responses
    }

    @discardableResult
    func updateTask(
        taskID: String,
        title: String,
        note: String,
        dueDate: Date?,
        dueDateEnabled: Bool,
        dueTimeEnabled: Bool,
        dueTimeZone: String? = nil,
        urgent: Bool? = nil,
        priority: TaskPriority?,
        columnID: String?,
        subtasks: [TaskSubtask],
        recurrence: TaskRecurrence?,
        reminders: [TaskReminder],
        reminderTime: String?,
        images: [String],
        documents: [TaskDocument]
    ) -> Bool {
        guard snapshot.updateTask(
            taskID: taskID,
            title: title,
            note: note,
            dueDate: dueDate,
            dueDateEnabled: dueDateEnabled,
            dueTimeEnabled: dueTimeEnabled,
            dueTimeZone: dueTimeEnabled ? (dueTimeZone ?? TimeZone.current.identifier) : nil,
            priority: priority,
            columnID: columnID,
            subtasks: subtasks,
            recurrence: recurrence,
            reminders: reminders,
            reminderTime: reminderTime,
            editorPublicKey: identityPublicKey.nilIfEmpty,
            calendar: weekCalendar,
            weekStartsOn: weekStart
        ) else { return false }
        guard snapshot.replaceTaskAttachments(
            taskID: taskID,
            images: images,
            documents: documents,
            editorPublicKey: identityPublicKey.nilIfEmpty
        ) else { return false }
        if let urgent, let updatedTask = task(withID: taskID) {
            TaskUrgentAlarmPreferences.setEnabled(urgent, for: updatedTask)
        }
        synchronizeTask(taskID)
        if showFullWeekRecurring { ensureFullWeekTaskRecurrences() }
        refreshNotifications(requestPermission: !reminders.isEmpty || urgent == true)
        return true
    }

    func isUrgentAlarmEnabled(for taskID: String) -> Bool {
        guard let task = task(withID: taskID) else { return false }
        return TaskUrgentAlarmPreferences.isEnabled(for: task)
    }

    func requestUrgentAlarmAuthorization() async -> Bool {
        await notificationCoordinator.requestUrgentAlarmAuthorization()
    }

    /// Shifts a task's due date forward by the given number of days, preserving its due time.
    /// A touch-friendly counterpart to the PWA's "drag onto Upcoming to postpone a week" gesture.
    @discardableResult
    func postponeTask(_ taskID: String, byDays days: Int) -> Bool {
        guard let task = task(withID: taskID),
              task.dueDateEnabled,
              let dueDate = task.dueDate else {
            return false
        }
        var calendar = Calendar.current
        if task.dueTimeEnabled,
           let dueTimeZone = task.dueTimeZone,
           let timeZone = TimeZone(identifier: dueTimeZone) {
            calendar.timeZone = timeZone
        }
        guard let nextDueDate = calendar.date(byAdding: .day, value: days, to: dueDate) else {
            return false
        }
        return updateTask(
            taskID: taskID,
            title: task.title,
            note: task.note,
            dueDate: nextDueDate,
            dueDateEnabled: true,
            dueTimeEnabled: task.dueTimeEnabled,
            dueTimeZone: task.dueTimeZone,
            priority: task.priority,
            columnID: task.columnID,
            subtasks: task.subtasks ?? [],
            recurrence: task.recurrence,
            reminders: task.reminders ?? [],
            reminderTime: task.reminderTime,
            images: task.images ?? [],
            documents: task.documents ?? []
        )
    }

    func toggleCompletion(_ taskID: String) {
        // Live before, so a next occurrence that took over a deleted record's id still counts as new.
        let existingIDs = Set(snapshot.tasks.lazy.filter { !$0.isDeleted }.map(\.id))
        guard snapshot.toggleCompletion(
            taskID: taskID,
            editorPublicKey: identityPublicKey.nilIfEmpty,
            streaksEnabled: streaksEnabled,
            weekStartsOn: weekStart
        ) else { return }
        // Scripture Memory completion must update its review state and retarget the freshly cloned
        // occurrence before either record is published. Publishing the generic clone first left a
        // short-lived duplicate passage on other clients and could cause the PWA to advance the
        // wrong entry when relay delivery happened out of order.
        let reconciledTaskIDs = reconcileScriptureMemory()
        var syncIDs: [String] = []
        if !reconciledTaskIDs.contains(taskID) {
            syncIDs.append(taskID)
        }
        for task in snapshot.tasks
        where !task.isDeleted && !existingIDs.contains(task.id) && !reconciledTaskIDs.contains(task.id) {
            syncIDs.append(task.id)
        }
        synchronizeTasks(syncIDs)
        refreshNotifications(requestPermission: false)
    }

    func toggleSubtaskCompletion(taskID: String, subtaskID: String) {
        guard snapshot.toggleSubtaskCompletion(
            taskID: taskID,
            subtaskID: subtaskID,
            editorPublicKey: identityPublicKey.nilIfEmpty
        ) else { return }
        synchronizeTask(taskID)
    }

    @discardableResult
    func updateTaskNote(taskID: String, note: String, appendingSubtasks subtasks: [TaskSubtask] = []) -> Bool {
        guard snapshot.updateTaskNote(
            taskID: taskID,
            note: note,
            appendingSubtasks: subtasks,
            editorPublicKey: identityPublicKey.nilIfEmpty
        ) else { return false }
        synchronizeTask(taskID)
        return true
    }

    /// Bulk counterpart to `toggleCompletion`, for the Boards multi-select action bar. Only marks
    /// *incomplete* tasks done — unlike single-task `toggleCompletion`, a bulk "Complete" action on
    /// a mixed selection shouldn't un-complete tasks that already were, matching the PWA's
    /// `completeSelectedItems` (disabled unless the selection has at least one incomplete task).
    /// Applies a completion made on the Watch. The Watch publishes only to Taskify's own relays
    /// (see `TaskifyFirstPartyRelays.watchPublishTargets`), so this device fans it out: a task
    /// that already arrived completed from Taskify's relay is republished to every relay of its
    /// board instead of being treated as already done.
    func completeTasksFromWatch(_ taskIDs: [String]) {
        let alreadyCompleted = taskIDs.filter { taskID in
            snapshot.tasks.first(where: { $0.id == taskID }).map { $0.completed && !$0.isDeleted } ?? false
        }
        completeTasks(taskIDs)
        guard !alreadyCompleted.isEmpty else { return }
        // Away from the iPhone, the Watch publishes the completion itself, without the next
        // occurrence, so the task is often completed by the time its command arrives (C10-2).
        var updated = snapshot
        let created = alreadyCompleted.compactMap {
            updated.ensureNextRecurrence(afterCompleted: $0, weekStartsOn: weekStart)?.id
        }
        var reconciledIDs: Set<String> = []
        if !created.isEmpty {
            snapshot = updated
            scheduleSave()
            // As in `toggleCompletion`: a Scripture Memory review is reconciled before publishing.
            reconciledIDs = reconcileScriptureMemory()
            refreshNotifications(requestPermission: false)
        }
        synchronizeTasks((alreadyCompleted + created).filter { !reconciledIDs.contains($0) })
    }

    func completeTasks<S: Sequence>(_ taskIDs: S) where S.Element == String {
        // Bulk counterpart to `toggleCompletion`: toggle every task through one local copy, then
        // reconcile and publish once, instead of invalidating, reconciling and refreshing
        // notifications once per task. Live ids only, as in `toggleCompletion`.
        let existingIDs = Set(snapshot.tasks.lazy.filter { !$0.isDeleted }.map(\.id))
        var toggledIDs: [String] = []
        var updated = snapshot
        for taskID in taskIDs
        where updated.tasks.first(where: { $0.id == taskID })?.completed == false {
            if updated.toggleCompletion(
                taskID: taskID,
                editorPublicKey: identityPublicKey.nilIfEmpty,
                streaksEnabled: streaksEnabled,
                weekStartsOn: weekStart
            ) {
                toggledIDs.append(taskID)
            }
        }
        guard !toggledIDs.isEmpty else { return }
        snapshot = updated
        // Same ordering as toggleCompletion: Scripture Memory review state must be reconciled and
        // fresh clones retargeted before anything is published.
        let reconciledTaskIDs = reconcileScriptureMemory()
        let toggledIDSet = Set(toggledIDs)
        var syncIDs: [String] = []
        for task in snapshot.tasks
        where (toggledIDSet.contains(task.id) || (!task.isDeleted && !existingIDs.contains(task.id)))
            && !reconciledTaskIDs.contains(task.id) {
            syncIDs.append(task.id)
        }
        synchronizeTasks(syncIDs)
        refreshNotifications(requestPermission: false)
    }

    /// Handles the background action exposed by a long-pressed task notification. iOS can launch
    /// the process directly into this path, before the JSON snapshot has finished loading, so wait
    /// briefly for that load rather than completing against the temporary empty workspace. The
    /// immediate save and notification rebuild make the action durable even if iOS suspends the app
    /// again as soon as the response handler returns.
    func completeTaskFromNotification(_ taskID: String) async {
        let loadDeadline = Date().addingTimeInterval(15)
        while isLoading, Date() < loadDeadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !Task.isCancelled,
              !isLoading,
              let task = task(withID: taskID),
              !task.completed,
              !task.isDeleted else { return }

        toggleCompletion(taskID)
        await persistImmediately()
        await refreshNotificationsImmediately()
    }

    /// Schedules a temporary local follow-up from the notification action. Unlike completion, a
    /// snooze does not edit, save, or publish the task; it belongs only to the device where the
    /// notification was handled.
    func snoozeTaskFromNotification(_ taskID: String) async {
        let loadDeadline = Date().addingTimeInterval(15)
        while isLoading, Date() < loadDeadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !Task.isCancelled,
              !isLoading,
              isAccountActive,
              !identityPublicKey.isEmpty,
              let task = task(withID: taskID),
              !task.completed,
              !task.isDeleted else { return }

        let scheduled = await notificationCoordinator.snooze(
            task: task,
            accountID: identityPublicKey
        )
        guard scheduled else { return }
        guard let current = self.task(withID: taskID),
              !current.completed,
              !current.isDeleted else {
            await refreshNotificationsImmediately()
            return
        }
    }

    /// Bulk counterpart to `deleteTask`. Deletes through one local copy and refreshes
    /// notifications once instead of once per task.
    func deleteTasks<S: Sequence>(_ taskIDs: S) where S.Element == String {
        var updated = snapshot
        var updatedTaskIDs: Set<String> = []
        var deletedTaskIDs: Set<String> = []
        for taskID in taskIDs {
            let changes = updated.deleteTask(
                taskID: taskID,
                scope: .single,
                editorPublicKey: identityPublicKey.nilIfEmpty
            )
            guard !changes.allTaskIDs.isEmpty else { continue }
            updatedTaskIDs.formUnion(changes.updatedTaskIDs)
            deletedTaskIDs.formUnion(changes.deletedTaskIDs)
        }
        guard updated != snapshot else { return }
        snapshot = updated
        synchronizeTasks(updatedTaskIDs.sorted(), deletionTaskIDs: deletedTaskIDs.sorted())
        refreshNotifications(requestPermission: false)
        reconcileScriptureMemory()
    }

    /// Bulk counterpart to `moveTask`, for selection moves and drops. Moves through
    /// one local copy and refreshes notifications once instead of once per task.
    @discardableResult
    func moveTasks<S: Sequence>(
        _ taskIDs: S,
        toBoardID boardID: String,
        columnID: String,
        beforeTaskID: String? = nil
    ) -> Bool where S.Element == String {
        var updated = snapshot
        var movedAny = false
        var movedTaskIDs: Set<String> = []
        var crossedMoves: [(taskID: String, sourceTask: TaskItem, sourceBoard: Board)] = []
        for taskID in taskIDs {
            guard let sourceTask = updated.tasks.first(where: { $0.id == taskID }),
                  let sourceBoard = updated.boards.first(where: { $0.id == sourceTask.boardID }),
                  let result = updated.moveTask(
                    taskID: taskID,
                    toBoardID: boardID,
                    columnID: columnID,
                    beforeTaskID: beforeTaskID,
                    editorPublicKey: identityPublicKey.nilIfEmpty,
                    calendar: weekCalendar
                  ) else { continue }
            movedAny = true
            if result.crossedBoards {
                // Preserve the single-move ordering: a crossed-board task is published through
                // synchronizeTaskMove (source tombstone first), never through the batch pass.
                crossedMoves.append((taskID, sourceTask, sourceBoard))
            }
            movedTaskIDs.formUnion(result.updatedTaskIDs)
        }
        guard movedAny else { return false }
        // Order changes are local and may produce no task IDs to publish.
        guard updated != snapshot else { return true }
        snapshot = updated
        if movedTaskIDs.isEmpty {
            scheduleSave()
            return true
        }
        for move in crossedMoves {
            synchronizeTaskMove(
                move.taskID,
                sourceTask: move.sourceTask,
                sourceBoard: move.sourceBoard
            )
        }
        let crossedTaskIDs = Set(crossedMoves.map(\.taskID))
        synchronizeTasks(movedTaskIDs.sorted().filter { !crossedTaskIDs.contains($0) })
        refreshNotifications(requestPermission: false)
        return true
    }

    /// Bulk Taskify-event counterpart to `deleteTasks`, matching the PWA selection bar. A bulk
    /// delete removes the selected occurrences only; recurring-series deletion remains an
    /// explicit choice in the individual event editor.
    func deleteTaskifyEvents<S: Sequence>(_ eventIDs: S) where S.Element == String {
        for eventID in eventIDs {
            deleteTaskifyEvent(eventID, scope: .single)
        }
    }

    /// Moves editable Taskify events with the selected tasks. Cross-board moves publish source
    /// tombstones before the new target-board versions, preserving the same replay protection as
    /// an event move performed through its editor.
    func moveTaskifyEvents<S: Sequence>(
        _ eventIDs: S,
        toBoardID boardID: String,
        columnID: String
    ) where S.Element == String {
        let eventsByID = (snapshot.taskifyEvents ?? []).reduce(into: [String: TaskifyEvent]()) {
            $0[$1.id] = $1
        }
        let orderedEventIDs = Array(Set(eventIDs)).sorted { lhsID, rhsID in
            let lhsIsSeed = eventsByID[lhsID].map { $0.recurrence?.isActive == true && $0.seriesID == $0.id } == true
            let rhsIsSeed = eventsByID[rhsID].map { $0.recurrence?.isActive == true && $0.seriesID == $0.id } == true
            if lhsIsSeed != rhsIsSeed { return lhsIsSeed }
            return lhsID < rhsID
        }
        var movedAny = false
        for eventID in orderedEventIDs {
            guard let result = snapshot.moveTaskifyEvent(
                eventID: eventID,
                toBoardID: boardID,
                columnID: columnID,
                editorPublicKey: identityPublicKey.nilIfEmpty
            ) else { continue }
            movedAny = true
            if result.crossedBoards {
                synchronizeTaskifyEventMove(
                    sourceEvents: result.sourceEvents,
                    targetEventIDs: result.movedEventIDs
                )
            } else {
                synchronizeTaskifyEvents(result.movedEventIDs)
            }
        }
        if movedAny {
            refreshNotifications(requestPermission: false)
        }
    }

    struct UndoNotice: Identifiable {
        enum Action {
            case restoreTask(id: String, boardID: String, deletedAt: Int)
            case unarchiveChat(peer: String)
        }
        let id = UUID()
        let message: String
        let action: Action
    }
    private(set) var undoNotice: UndoNotice?

    func dismissUndoNotice(_ notice: UndoNotice) {
        if undoNotice?.id == notice.id { undoNotice = nil }
    }

    func undo(_ notice: UndoNotice) {
        guard undoNotice?.id == notice.id else { return }
        undoNotice = nil
        switch notice.action {
        case let .restoreTask(id, boardID, deletedAt):
            guard snapshot.undoTaskDeletion(id: id, boardID: boardID, deletedAt: deletedAt) else {
                errorMessage = "This task or its board has changed and can no longer be restored."
                return
            }
            synchronizeTasks([id], force: [id])
            refreshNotifications(requestPermission: false)
        case let .unarchiveChat(peer):
            unarchiveDirectMessageThread(peerPublicKey: peer)
        }
    }

    func deleteTask(_ taskID: String, scope: TaskDeletionScope = .single) {
        let changes = snapshot.deleteTask(
            taskID: taskID,
            scope: scope,
            editorPublicKey: identityPublicKey.nilIfEmpty
        )
        guard !changes.allTaskIDs.isEmpty else { return }
        synchronizeTasks(changes.updatedTaskIDs, deletionTaskIDs: changes.deletedTaskIDs)
        if scope == .single, let task = tasksSnapshot.tasks.first(where: { $0.id == taskID }),
           task.recurrence?.isActive != true, let stamp = task.nostrUpdatedAt {
            undoNotice = UndoNotice(message: "Deleted “\(task.title)”",
                                    action: .restoreTask(id: taskID, boardID: task.boardID, deletedAt: stamp))
        }
        refreshNotifications(requestPermission: false)
        reconcileScriptureMemory()
    }

    /// How many missed occurrences "Catch Up to Today" would clear from `taskID`'s recurring
    /// series; nil when it doesn't apply (not recurring, not overdue, or the series has ended).
    func missedOccurrenceCount(for taskID: String) -> Int? {
        let count = tasksSnapshot.missedOccurrences(ofSeriesContaining: taskID, calendar: weekCalendar).count
        return count > 0 ? count : nil
    }

    /// Gets a recurring series that fell behind back to one task, due today (see
    /// `TaskifySnapshot.catchUpRecurringSeries`).
    func catchUpRecurringTask(_ taskID: String) {
        let changes = snapshot.catchUpRecurringSeries(
            taskID: taskID,
            editorPublicKey: identityPublicKey.nilIfEmpty,
            calendar: weekCalendar
        )
        guard !changes.allTaskIDs.isEmpty else { return }
        synchronizeTasks(changes.updatedTaskIDs, deletionTaskIDs: changes.deletedTaskIDs)
        refreshNotifications(requestPermission: false)
        reconcileScriptureMemory()
    }

    /// Deletes every completed task on a board (and, for compound boards, its linked child boards),
    /// mirroring the PWA's "Clear completed" action.
    func clearCompletedTasks(forBoardID boardID: String) {
        guard let board = board(withID: boardID),
              board.kind != .bible,
              !board.clearCompletedDisabled else {
            return
        }
        let scopeIDs: Set<String>
        if board.kind == .compound {
            scopeIDs = Set(compoundChildBoards(for: boardID).map(\.id))
        } else {
            scopeIDs = [boardID]
        }

        let targetIDs = snapshot.tasks
            .filter { !$0.isDeleted && $0.completed && scopeIDs.contains($0.boardID) }
            .map(\.id)
        guard !targetIDs.isEmpty else { return }

        // Delete through one local copy so a large "Clear completed" invalidates the observed
        // snapshot once instead of once per task.
        var updated = snapshot
        var deletedTaskIDs: [String] = []
        for taskID in targetIDs
        where updated.deleteTask(taskID: taskID, editorPublicKey: identityPublicKey.nilIfEmpty) {
            deletedTaskIDs.append(taskID)
        }
        guard updated != snapshot else { return }
        snapshot = updated
        synchronizeTasks([], deletionTaskIDs: deletedTaskIDs)
        refreshNotifications(requestPermission: false)
    }

    func requestNotificationPermission() {
        refreshNotifications(requestPermission: true)
    }

    func refreshNotificationStatus() {
        refreshNotifications(requestPermission: false)
    }

    func enableDMPushNotifications(
        selection: DMPushNotificationSelection,
        relayURL rawRelayURL: String,
        serverURL rawServerURL: String
    ) async {
        guard let relayURL = TaskifyRelayURL.normalize(rawRelayURL),
              let serverURL = Self.normalizedDMPushServerURL(rawServerURL) else {
            dmPushStatus = "Enter valid wss:// and https:// addresses"
            return
        }
        let identity: NostrIdentity
        do {
            identity = try activeIdentity()
        } catch {
            dmPushStatus = error.localizedDescription
            return
        }

        dmPushStatus = "Registering with Apple…"
        do {
            let deviceToken = try await TaskifyDMPushCoordinator.shared.requestDeviceToken()
            guard acceptsAccountActivity(identity.publicKeyHex) else { return }
            dmPushStatus = "Registering this device…"
            _ = try await DMPushRegistrationClient.register(
                deviceToken: deviceToken,
                environment: Self.dmPushAPNsEnvironment,
                platform: Self.dmPushRegistrationPlatform,
                installationID: TaskifyDMPushSettings.installationID,
                baseURL: serverURL,
                identity: identity
            )
            guard acceptsAccountActivity(identity.publicKeyHex) else { return }

            if nip17InboxRelayURLs.isEmpty {
                await ensureNIP17InboxRelayPreference()
            }
            let existingRelays = nip17InboxRelayURLs.isEmpty ? appRelays : nip17InboxRelayURLs
            let relayAlreadyPresent = existingRelays.contains(relayURL)
            if !relayAlreadyPresent {
                do {
                    try await updateNIP17InboxRelayPreference(existingRelays + [relayURL], identity: identity)
                } catch {
                    _ = try? await DMPushRegistrationClient.unregister(
                        installationID: TaskifyDMPushSettings.installationID,
                        baseURL: serverURL,
                        identity: identity
                    )
                    throw error
                }
            }
            guard acceptsAccountActivity(identity.publicKeyHex) else { return }

            TaskifyDMPushSettings.saveEnabled(
                selection: selection,
                relayURL: relayURL,
                serverURL: serverURL.absoluteString,
                deviceToken: deviceToken,
                accountID: identity.publicKeyHex,
                defaults: accountDefaults
            )
            dmPushEnabled = true
            dmPushSelection = selection
            dmPushRelayURL = relayURL
            dmPushServerURL = serverURL.absoluteString
            dmPushStatus = "Enabled"
        } catch {
            dmPushStatus = error.localizedDescription
        }
    }

    func disableDMPushNotifications() async {
        guard dmPushEnabled else { return }
        guard let serverURL = Self.normalizedDMPushServerURL(dmPushServerURL),
              let identity = try? activeIdentity() else {
            dmPushStatus = "The current push registration could not be authenticated"
            return
        }
        dmPushStatus = "Disabling…"
        do {
            let response = try await DMPushRegistrationClient.unregister(
                installationID: TaskifyDMPushSettings.installationID,
                baseURL: serverURL,
                identity: identity
            )
            guard acceptsAccountActivity(identity.publicKeyHex) else { return }
            if response.remainingRegistrations == 0,
               nip17InboxRelayURLs.contains(dmPushRelayURL) {
                var remaining = nip17InboxRelayURLs.filter { $0 != dmPushRelayURL }
                if remaining.isEmpty {
                    remaining = appRelays.filter { $0 != dmPushRelayURL }
                }
                if !remaining.isEmpty {
                    try await updateNIP17InboxRelayPreference(remaining, identity: identity)
                }
            }
            TaskifyDMPushSettings.clearEnabled(defaults: accountDefaults)
            dmPushEnabled = false
            dmPushStatus = "Off"
        } catch {
            dmPushStatus = error.localizedDescription
        }
    }

    func refreshDMPushRegistration(deviceToken: String) async {
        guard dmPushEnabled,
              let serverURL = Self.normalizedDMPushServerURL(dmPushServerURL),
              let identity = try? activeIdentity() else { return }
        do {
            _ = try await DMPushRegistrationClient.register(
                deviceToken: deviceToken,
                environment: Self.dmPushAPNsEnvironment,
                platform: Self.dmPushRegistrationPlatform,
                installationID: TaskifyDMPushSettings.installationID,
                baseURL: serverURL,
                identity: identity
            )
            guard acceptsAccountActivity(identity.publicKeyHex) else { return }
            TaskifyDMPushSettings.saveDeviceToken(deviceToken)
            if nip17InboxRelayURLs.isEmpty {
                await ensureNIP17InboxRelayPreference()
            }
            if !nip17InboxRelayURLs.contains(dmPushRelayURL) {
                let existing = nip17InboxRelayURLs.isEmpty ? appRelays : nip17InboxRelayURLs
                try await updateNIP17InboxRelayPreference(existing + [dmPushRelayURL], identity: identity)
            }
            guard acceptsAccountActivity(identity.publicKeyHex) else { return }
            dmPushStatus = "Enabled"
        } catch {
            dmPushStatus = "Needs attention: \(error.localizedDescription)"
        }
    }

#if os(iOS)
    func handleDMPushWake(notifyMessages: Bool = true) async -> UIBackgroundFetchResult {
        guard dmPushEnabled, !isHandlingDMPushWake else { return .noData }
        isHandlingDMPushWake = true
        pendingDMPushCategories.removeAll()
        defer { isHandlingDMPushWake = false }

        await syncEngine.refreshSharedInboxAfterPush()
        for _ in 0..<8 {
            if !pendingDMPushCategories.isEmpty { break }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return .failed }
        }

        let categories = pendingDMPushCategories
        pendingDMPushCategories.removeAll()
        if notifyMessages,
           categories.contains(.message),
           dmPushSelection.allows(.message) {
            await TaskifyDMPushLocalNotifier.shared.notifyNewMessage(accountID: identityPublicKey)
        }
        return categories.isEmpty ? .noData : .newData
    }
#endif

    private static var dmPushAPNsEnvironment: String {
#if DEBUG
        "sandbox"
#else
        "production"
#endif
    }

    private static var dmPushRegistrationPlatform: DMPushRegistrationPlatform {
#if os(macOS)
        .macOS
#else
        .iOS
#endif
    }

    private static func normalizedDMPushServerURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.host != nil else { return nil }
        components.query = nil
        components.fragment = nil
        if components.path == "/" { components.path = "" }
        return components.url
    }

    func selectEncryptedFileServer(_ url: String) {
        guard let normalized = TaskifyMediaServerSettings.selectServer(url, defaults: accountDefaults) else { return }
        encryptedMediaServerURL = normalized
        scheduleShareRefresh()
        recordAccountBackupSettingEdit(Self.accountBackupFileServerKeys)
    }

    @discardableResult
    func addEncryptedFileServer(url: String, type: TaskifyFileServerType) -> TaskifyMediaServerSettings.AddResult {
        let result = TaskifyMediaServerSettings.addServer(url: url, type: type, defaults: accountDefaults)
        if case .added = result {
            encryptedFileServers = TaskifyMediaServerSettings.servers(defaults: accountDefaults)
            encryptedMediaServerURL = TaskifyMediaServerSettings.configuredServer(defaults: accountDefaults)
            scheduleShareRefresh()
            recordAccountBackupSettingEdit(Self.accountBackupFileServerKeys)
        }
        return result
    }

    func removeEncryptedFileServer(_ url: String) {
        guard TaskifyMediaServerSettings.removeServer(url, defaults: accountDefaults) else { return }
        encryptedFileServers = TaskifyMediaServerSettings.servers(defaults: accountDefaults)
        encryptedMediaServerURL = TaskifyMediaServerSettings.configuredServer(defaults: accountDefaults)
        scheduleShareRefresh()
        recordAccountBackupSettingEdit(Self.accountBackupFileServerKeys)
    }

    func resetEncryptedFileServers() {
        TaskifyMediaServerSettings.resetToDefaults(defaults: accountDefaults)
        encryptedFileServers = TaskifyMediaServerSettings.servers(defaults: accountDefaults)
        encryptedMediaServerURL = TaskifyMediaServerSettings.configuredServer(defaults: accountDefaults)
        scheduleShareRefresh()
        recordAccountBackupSettingEdit(Self.accountBackupFileServerKeys)
    }

    // MARK: - Local backup

    /// A device-local snapshot of every board/task/contact/Bible-tracker/scripture-memory field,
    /// matching the PWA's "Download backup" (`taskify-pwa/src/ui/settings/BackupSection.tsx`): an
    /// additional offline copy independent of the encrypted Nostr account backup, so data survives
    /// even if every relay is unreachable. Deliberately excludes the Nostr identity and wallet
    /// seed -- both already have their own dedicated export flows (Settings' nsec copy, the
    /// wallet's seed-phrase backup), and bundling secrets into a plain-JSON file here would make
    /// this backup far more sensitive to lose track of.
    func localBackupData() async throws -> Data {
        let copy = snapshot
        return try await Task.detached(priority: .userInitiated) {
            try JSONEncoder().encode(copy)
        }.value
    }

    func localBackupJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(snapshot)
        guard let json = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return json
    }

    /// Wholesale-replaces local app data from an imported local backup file. Unlike merging
    /// remote sync updates, this is a full restore -- callers must confirm with the user first,
    /// since it discards whatever was on the device. Re-runs the same post-load bookkeeping
    /// `load()` does after reading the store from disk (notification scheduling, Bible/fasting
    /// reminder reconciliation, sync reconfiguration for the restored boards' relays, Taskify-event
    /// recurrence window, contacts) so the restored state is fully wired up, not just held in
    /// memory. Identity/keys are untouched -- this only ever replaces task/board/contact data.
    @discardableResult
    func restoreLocalBackup(_ restored: TaskifySnapshot) async -> Bool {
        guard !isLoading, !restoringBackup, isAccountActive else { return false }
        restoringBackup = true
        defer { restoringBackup = false }
        saveTask?.cancel()
        do {
            try await store.restore(restored)
        } catch {
            errorMessage = "Could not restore the backup. Your existing workspace was kept."
            scheduleSave()
            return false
        }
        snapshot = restored
        noteStoreWritten(restored)
        scheduleWidgetReload()
        scheduleSearchIndexUpdate()
        applyStartupBoardPreference()
        refreshNotifications(requestPermission: false)
        reconcileFastingReminders()
        reconcileScriptureMemory()
        reconfigureSync()
        maintainTaskifyEventRecurrenceWindow()
        refreshContacts()
        return true
    }

    func retrySync() {
        syncStatus = "Connecting"
        syncDetail = "Retrying relay connections"
        if accountBackupPublishPending || accountBackupLocalEdits.hasPendingEdits {
            scheduleAccountBackupPublish()
        }
        Task { [syncEngine] in
            await syncEngine.retryNow()
        }
    }

    /// Picks up what something outside the app has written to the store -- the widget's
    /// complete-task button and the Add Task and Siri shortcuts edit the shared file directly.
    func reloadIfChangedExternally() {
        Task { @MainActor in await absorbExternalStoreChanges() }
    }

    /// Read tasks, boards and events from one revision of the shared file.
    private func absorbExternalStoreChanges() async {
        guard !isLoading, !restoringBackup, let external = try? await store.externalChanges(),
              !restoringBackup else { return }
        let onDisk = external.tasks
        let onDiskBoards = external.boards
        let onDiskEvents = external.taskifyEvents ?? []
        let merge = TaskifySnapshot.mergingExternalTaskChanges(
            base: persistedTasks,
            ours: snapshot.tasks,
            theirs: onDisk
        )
        persistedTasks = onDisk
        let pendingBoardIDs = TaskifyExternalBoardMutationStore.pendingIDs()
        var importedBoards: [Board] = []
        if !pendingBoardIDs.isEmpty {
            for board in onDiskBoards where pendingBoardIDs.contains(board.id) {
                if let index = snapshot.boards.firstIndex(where: { $0.id == board.id }) {
                    snapshot.boards[index] = board
                } else {
                    snapshot.boards.append(board)
                }
                importedBoards.append(board)
            }
        }
        let pendingEventIDs = TaskifyExternalCalendarMutationStore.pendingIDs()
        var importedEventIDs: [String] = []
        if !pendingEventIDs.isEmpty {
            for event in onDiskEvents where pendingEventIDs.contains(event.id) {
                _ = snapshot.upsertTaskifyEvent(event)
                importedEventIDs.append(event.id)
            }
        }
        guard !merge.changedTaskIDs.isEmpty || !importedBoards.isEmpty || !importedEventIDs.isEmpty else { return }
        if !merge.changedTaskIDs.isEmpty {
            snapshot.tasks = merge.tasks
        }
        // The same steps as a completion in the app: Scripture Memory reviews are reconciled
        // (and their tasks published) before the rest.
        if !merge.changedTaskIDs.isEmpty {
            let reconciledIDs = reconcileScriptureMemory()
            let liveIDs = Set(snapshot.tasks.lazy.filter { !$0.isDeleted }.map(\.id))
            let changedIDs = merge.changedTaskIDs.filter { liveIDs.contains($0) && !reconciledIDs.contains($0) }
            // Stamped by the extension but not accepted by every relay: send again (C10-4).
            let pendingIDs = Set(snapshot.tasks.lazy.filter { $0.publishPending == true }.map(\.id))
            synchronizeTasks(changedIDs, force: pendingIDs.intersection(changedIDs))
            refreshNotifications(requestPermission: false)
        }
        for board in importedBoards {
            publishBoard(board)
        }
        TaskifyExternalBoardMutationStore.removePending(importedBoards.map(\.id))
        if !importedEventIDs.isEmpty {
            synchronizeTaskifyEvents(importedEventIDs)
            TaskifyExternalCalendarMutationStore.removePending(importedEventIDs)
            refreshNotifications(requestPermission: false)
        }
        scheduleSave()
    }

    /// Records a write of `saved` to the store by this process.
    private func noteStoreWritten(_ saved: TaskifySnapshot) {
        persistedTasks = saved.tasks
    }

    func refreshSyncIfNeeded() {
        guard !isLoading else { return }
        // A background arrival may have waited for the protected identity to become available.
        startSharedInboxProcessingIfNeeded()
        switch syncState {
        case .offline, .stopped:
            retrySync()
        case .connecting, .online:
            Task { [syncEngine] in
                await syncEngine.refreshAfterForeground()
            }
        }
        // Changes that reached the relays late aren't replayed on resume; check again after a
        // while away.
        if relayHistorySettled, openTaskVerificationTask == nil,
           (openTasksVerifiedAt.map { Date().timeIntervalSince($0) > Self.openTaskVerificationInterval } ?? true) {
            openTaskVerificationTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                await self?.verifyOpenTasksWithRelays()
                self?.openTaskVerificationTask = nil
            }
        }
    }

    private static let openTaskVerificationInterval: TimeInterval = 30 * 60

    /// Brings every task this device shows as open up to the relays' current version (see
    /// `TaskSyncEngine.latestTaskRecords`): a completion or deletion that reached the relays late
    /// is never replayed to a device that already synced past it.
    func verifyOpenTasksWithRelays() async {
        let syncedBoardIDs = Set(snapshot.boardsForSync.map(\.id))
        var openTaskIDs: [String: [String]] = [:]
        for task in snapshot.tasks where !task.completed && !task.isDeleted && syncedBoardIDs.contains(task.boardID) {
            openTaskIDs[task.boardID, default: []].append(task.id)
        }
        guard !openTaskIDs.isEmpty else {
            openTasksVerifiedAt = Date()
            return
        }
        let latest = await syncEngine.latestTaskRecords(openTaskIDs)
        if !latest.records.isEmpty {
            await applySyncBatch(tasks: latest.records, calendarEvents: [])
        }
        if latest.answeredRelays > 0 { openTasksVerifiedAt = Date() }
    }

    @discardableResult
    func respondToSharedInboxItem(
        _ itemID: String,
        status: SharedInboxItemStatus,
        destinationBoardID: String? = nil,
        destinationColumnID: String? = nil,
        asCopy: Bool = false
    ) -> Bool {
        guard let item = snapshot.sharedInbox.first(where: { $0.id == itemID }),
              (asCopy || item.status == .pending),
              (!asCopy || status == .accepted),
              (status == .accepted || status == .declined || status == .tentative) else {
            return false
        }

        var updated = storedSnapshot
        var stamps: [TaskPublishStamp] = []
        if status == .accepted {
            let destination = destinationBoardID.map { (boardID: $0, columnID: destinationColumnID) }
                ?? sharedInboxDestination()
            guard let destination,
                  let task = updated.acceptSharedTask(
                      inboxItemID: itemID,
                      destinationBoardID: destination.boardID,
                      destinationColumnID: destination.columnID,
                      recipientPublicKey: identityPublicKey,
                      asCopy: asCopy
                  ) else { return false }
            stamps = TaskPublishPlanner.stamp(&updated, taskIDs: [task.id])
        } else {
            guard updated.setSharedInboxStatus(itemID: itemID, status: status) != nil else {
                return false
            }
        }

        snapshot = updated
        scheduleSave()
        enqueueStampedTasks(stamps)
        if status == .accepted {
            refreshNotifications(requestPermission: false)
        }
        if !asCopy, item.task.isAssignment,
           (status == .accepted || status == .declined || status == .tentative) {
            sendSharedTaskAssignmentResponse(item: item, status: status)
        }
        return true
    }

    func dismissSharedInboxItem(_ itemID: String) {
        guard snapshot.setSharedInboxStatus(itemID: itemID, status: .deleted) != nil else { return }
        scheduleSave()
    }

    func acceptSharedContactInboxItem(_ itemID: String) async throws {
        guard let item = snapshot.sharedContactInbox.first(where: { $0.id == itemID }),
              item.status == .pending else { return }
        if snapshot.contact(publicKeyValue: item.contact.npub) != nil {
            _ = snapshot.setSharedContactInboxStatus(itemID: itemID, status: .accepted)
            scheduleSave()
            return
        }
        _ = try await saveNostrContact(
            publicKeyValue: item.contact.npub,
            petname: item.contact.displayName ?? item.contact.name,
            relayURL: item.contact.relayURLs?.first
        )
        guard snapshot.setSharedContactInboxStatus(itemID: itemID, status: .accepted) != nil else {
            return
        }
        scheduleSave()
    }

    func dismissSharedContactInboxItem(_ itemID: String) {
        guard snapshot.setSharedContactInboxStatus(itemID: itemID, status: .deleted) != nil else { return }
        scheduleSave()
    }

    func hasVisibleSharedBoard(_ boardID: String) -> Bool {
        tasksSnapshot.visibleBoards.contains { $0.effectiveNostrBoardID == boardID }
    }

    @discardableResult
    func acceptSharedBoardInboxItem(_ itemID: String) -> Bool {
        guard let item = snapshot.sharedBoardInboxItems?.first(where: { $0.id == itemID }),
              item.status == .pending || (item.status == .accepted && !hasVisibleSharedBoard(item.board.boardID)),
              joinAccountBoard(
                  boardID: item.board.boardID,
                  name: item.board.boardName ?? "Shared Board",
                  relayURLs: item.board.relayURLs ?? []
              ) else { return false }
        _ = snapshot.setSharedBoardInboxStatus(itemID: itemID, status: .accepted)
        return true
    }

    func dismissSharedBoardInboxItem(_ itemID: String) {
        guard snapshot.setSharedBoardInboxStatus(itemID: itemID, status: .deleted) != nil else { return }
        scheduleSave()
    }

    func setSharedCalendarInviteStatus(_ itemID: String, status: SharedInboxItemStatus) {
        guard status == .accepted || status == .declined || status == .tentative || status == .deleted,
              snapshot.setSharedCalendarInviteStatus(itemID: itemID, status: status) != nil else {
            return
        }
        scheduleSave()
    }

    func respondToSharedCalendarInvite(
        _ itemID: String,
        status: SharedInboxItemStatus
    ) async throws {
        guard status == .accepted || status == .declined || status == .tentative,
              let item = snapshot.sharedCalendarInvites.first(where: { $0.id == itemID }) else {
            return
        }
        let identity = try activeIdentity()
        let relayURLs = TaskifyRelayURL.normalizedList(
            (item.event.relayURLs ?? []) + sharedInboxRelayURLs
        )
        guard !relayURLs.isEmpty else { throw StructuredShareSendError.noRelays }

        if status == .accepted || status == .tentative {
            let taskifyEvent = try await TaskifyEventInvitationResolver.resolve(
                invite: item.event,
                status: status,
                relayURLs: relayURLs
            )
            guard acceptsAccountActivity(identity.publicKeyHex) else {
                throw StructuredShareSendError.identityUnavailable
            }
            _ = snapshot.upsertTaskifyEvent(taskifyEvent)
            scheduleSave()
        }

        let event = try SharedCalendarRSVPContract.event(
            invite: item.event,
            status: status,
            identity: identity,
            createdAt: nextNostrTimestamp()
        )
        guard acceptsAccountActivity(identity.publicKeyHex) else {
            throw StructuredShareSendError.identityUnavailable
        }
        try await syncEngine.publish(
            event,
            relayURLs: relayURLs,
            outboxScope: Self.sharedInboxOutboxScope,
            recordID: "calendar-rsvp:\(item.event.eventID):\(identity.publicKeyHex)"
        )
        guard acceptsAccountActivity(identity.publicKeyHex) else { return }
        guard snapshot.setSharedCalendarInviteStatus(itemID: itemID, status: status) != nil else {
            return
        }
        scheduleSave()
    }

    private func queueTaskifyEventInvitations(
        eventID: String,
        recipientPublicKeys: [String]
    ) {
        guard !recipientPublicKeys.isEmpty,
              let event = snapshot.taskifyEvents?.first(where: { $0.id == eventID }) else { return }
        let targets = recipientPublicKeys.compactMap { value -> (
            recipient: Data,
            delivery: SharedCalendarEventDelivery,
            fallbackRelays: [String]
        )? in
            guard let recipient = NostrPublicKey.parse(value),
                  recipient.hexString != identityPublicKey,
                  let delivery = TaskifyEventInvitationPlanner.delivery(
                      event: event,
                      recipientPublicKey: recipient.hexString
                  ) else { return nil }
            let participantRelay = event.participants?
                .first(where: { $0.publicKey == recipient.hexString })?
                .relayURL
                .map { [$0] } ?? []
            let contactRelays = directMessageDiscoveryRelayURLs(
                recipientPublicKey: recipient.hexString
            )
            let fallbackRelays = TaskifyRelayURL.normalizedList(
                participantRelay + contactRelays + (event.relayURLs ?? [])
            )
            guard !fallbackRelays.isEmpty else { return nil }
            return (recipient, delivery, fallbackRelays)
        }
        guard !targets.isEmpty else { return }

        Task { [weak self] in
            guard let self,
                  let identity = try? self.outboundIdentity() else { return }
            var failed = false
            for target in targets {
                do {
                    guard let deliveryPlan = await self.nip17DeliveryPlan(
                        recipientPublicKey: target.recipient.hexString,
                        discoveryRelayURLs: target.fallbackRelays,
                        identity: identity
                    ) else {
                        failed = true
                        continue
                    }
                    let envelope = TaskifyShareEnvelope(
                        item: .calendarEvent(target.delivery),
                        senderNpub: identity.npub
                    )
                    try await self.publishNIP17Envelope(
                        envelope,
                        recipientPublicKey: target.recipient,
                        deliveryPlan: deliveryPlan,
                        identity: identity,
                        recordIDBase: "calendar-invite:\(eventID):\(target.recipient.hexString)"
                    )
                } catch {
                    failed = true
                }
            }
            if failed {
                self.errorMessage = "The event was saved, but Taskify could not queue every invitation yet."
            }
        }
    }

    func sendSharedTask(
        taskID: String,
        recipientValue: String,
        assignment: Bool
    ) async throws -> SharedTaskSendResult {
        guard let task = task(withID: taskID),
              let board = board(withID: task.boardID) else {
            throw SharedTaskSendError.taskUnavailable
        }
        if let group = groupConversation(id: recipientValue) {
            guard !assignment else { throw SharedTaskSendError.invalidRecipient }
            let identity = try outboundIdentity()
            let envelope = TaskifyShareEnvelope(
                item: .task(SharedTaskDelivery(task: task, relayURLs: board.syncRelayURLs)),
                senderNpub: identity.npub
            )
            try await sendDirectMessage(to: group.groupID, content: envelope.messageContent())
            return SharedTaskSendResult(recipientNpub: group.groupID, relayCount: 0, assignment: false)
        }
        guard let recipientPublicKey = NostrPublicKey.parse(recipientValue),
              let recipientNpub = NostrPublicKey.npub(from: recipientPublicKey) else {
            throw SharedTaskSendError.invalidRecipient
        }
        guard recipientPublicKey.hexString != identityPublicKey else {
            throw SharedTaskSendError.cannotSendToSelf
        }
        let identity = try outboundIdentity()

        let knownContactRelays = directMessageDiscoveryRelayURLs(
            recipientPublicKey: recipientPublicKey.hexString
        )
        let fallbackRelays = TaskifyRelayURL.normalizedList(
            knownContactRelays + board.syncRelayURLs
        )
        guard !fallbackRelays.isEmpty else { throw SharedTaskSendError.noRelays }
        let recipientHex = recipientPublicKey.hexString
        guard let deliveryPlan = await nip17DeliveryPlan(
            recipientPublicKey: recipientHex,
            discoveryRelayURLs: fallbackRelays,
            identity: identity
        ) else { throw SharedTaskSendError.noRelays }

        let delivery = SharedTaskDelivery(
            task: task,
            relayURLs: deliveryPlan.recipientRelayURLs,
            assignmentRecipientPublicKey: assignment ? recipientHex : nil
        )
        let envelope = TaskifyShareEnvelope(
            item: .task(delivery),
            senderNpub: identity.npub
        )

        snapshot.upsertSharedTaskRecipient(SharedTaskRecipient(
            publicKey: recipientHex,
            npub: recipientNpub,
            relayURLs: deliveryPlan.recipientRelayURLs
        ))
        scheduleSave()
        try await publishNIP17Envelope(
            envelope,
            recipientPublicKey: recipientPublicKey,
            deliveryPlan: deliveryPlan,
            identity: identity,
            recordIDBase: assignment
                ? "assignment:\(task.id):\(recipientHex)"
                : nil
        )

        if assignment,
           snapshot.markTaskAssigned(
               taskID: task.id,
               recipientPublicKey: recipientHex,
               recipientRelayURL: deliveryPlan.recipientRelayURLs.first,
               editorPublicKey: identity.publicKeyHex
           ) != nil {
            scheduleSave()
            synchronizeTask(task.id)
        }
        return SharedTaskSendResult(
            recipientNpub: recipientNpub,
            relayCount: deliveryPlan.recipientRelayURLs.count,
            assignment: assignment
        )
    }

    func sendSharedCalendarEvent(eventID: String, to recipientValue: String) async throws {
        guard let event = snapshot.taskifyEvents?.first(where: { $0.id == eventID && !$0.isDeleted }) else {
            throw SharedTaskSendError.eventUnavailable
        }
        let identity = try outboundIdentity()
        let recipients: [String]
        if let group = groupConversation(id: recipientValue) {
            guard !hasLeftDirectMessageGroup(group.groupID),
                  group.memberPublicKeys.contains(identity.publicKeyHex) else {
                throw NostrDirectMessageError.leftGroup
            }
            recipients = group.memberPublicKeys.filter { $0 != identity.publicKeyHex }
        } else {
            guard let recipient = NostrPublicKey.parse(recipientValue)?.hexString else {
                throw SharedTaskSendError.invalidRecipient
            }
            guard recipient != identity.publicKeyHex else { throw SharedTaskSendError.cannotSendToSelf }
            recipients = [recipient]
        }
        guard let firstRecipient = recipients.first else { throw SharedTaskSendError.invalidRecipient }
        if event.isReadOnly {
            let delivery = SharedCalendarEventDelivery(
                eventID: event.id, canonical: event.canonicalAddress, view: event.viewAddress,
                eventKey: event.eventKey, inviteToken: event.inviteToken, title: event.title,
                start: event.isAllDay ? event.startDateValue : event.startISO,
                end: event.isAllDay ? event.endDateValue : event.endISO, relayURLs: event.relayURLs
            )
            let envelope = TaskifyShareEnvelope(item: .calendarEvent(delivery), senderNpub: identity.npub)
            guard TaskifyShareEnvelope.decode(content: try envelope.messageContent()) != nil else {
                throw SharedTaskSendError.eventUnavailable
            }
            try await sendDirectMessage(to: recipientValue, content: envelope.messageContent())
            return
        }
        let previousParticipants = event.participants ?? []
        let participants = previousParticipants + recipients.map { TaskifyEventParticipant(publicKey: $0) }
        let plan = TaskifyEventInvitationPlanner.prepare(
            event: event, participants: participants, previousParticipants: previousParticipants,
            senderPublicKey: identity.publicKeyHex
        )
        guard let delivery = TaskifyEventInvitationPlanner.delivery(
            event: plan.event, recipientPublicKey: firstRecipient
        ) else { throw SharedTaskSendError.eventUnavailable }
        // Persist invite tokens before sending so responses remain valid after a restart.
        _ = snapshot.upsertTaskifyEvent(plan.event)
        scheduleSave()
        synchronizeTaskifyEvents([eventID])
        let envelope = TaskifyShareEnvelope(item: .calendarEvent(delivery), senderNpub: identity.npub)
        try await sendDirectMessage(to: recipientValue, content: envelope.messageContent())
    }

    func sendSharedContact(
        contactPublicKey: String,
        to recipientValue: String
    ) async throws {
        let sharedPublicKey = NostrPublicKey.parse(contactPublicKey)?.hexString
        let sharedContact = sharedPublicKey == identityPublicKey
            ? ownContactRepresentation
            : snapshot.contact(publicKeyValue: contactPublicKey)
        guard let contact = sharedContact else {
            throw StructuredShareSendError.contactUnavailable
        }
        guard let recipientPublicKey = NostrPublicKey.parse(recipientValue) else {
            throw StructuredShareSendError.invalidRecipient
        }
        guard recipientPublicKey.hexString != identityPublicKey else {
            throw StructuredShareSendError.cannotSendToSelf
        }
        let identity = try outboundIdentity()
        let fallbackRelays = directMessageDiscoveryRelayURLs(
            recipientPublicKey: recipientPublicKey.hexString
        )
        guard !fallbackRelays.isEmpty else { throw StructuredShareSendError.noRelays }
        guard let deliveryPlan = await nip17DeliveryPlan(
            recipientPublicKey: recipientPublicKey.hexString,
            discoveryRelayURLs: fallbackRelays,
            identity: identity
        ) else { throw StructuredShareSendError.noRelays }

        var delivery = SharedContactDelivery(contact: contact)
        let contactRelays = TaskifyRelayURL.normalizedList(
            (delivery.relayURLs ?? []) + deliveryPlan.recipientRelayURLs
        )
        delivery.relayURLs = contactRelays.isEmpty ? nil : contactRelays
        let envelope = TaskifyShareEnvelope(
            item: .contact(delivery),
            senderNpub: identity.npub
        )
        let pair = try await publishNIP17Envelope(
            envelope,
            recipientPublicKey: recipientPublicKey,
            deliveryPlan: deliveryPlan,
            identity: identity
        )
        let localItem = SharedContactInboxItem(
            wrapEventID: pair.senderWrap.id,
            rumorEventID: pair.rumor.id,
            sender: SharedInboxSender(
                publicKey: identity.publicKeyHex,
                npub: identity.npub,
                name: "You"
            ),
            contact: delivery,
            receivedAt: Date(timeIntervalSince1970: TimeInterval(pair.rumor.createdAt)),
            recipientPublicKey: recipientPublicKey.hexString
        )
        if snapshot.ingestSharedContactInboxItem(localItem) {
            scheduleSave()
        }
    }

    /// Shares a board over an encrypted DM, matching the PWA's board-share envelope. Takes the
    /// resolved board identity/relays directly (rather than a local board id) so it works for a
    /// template snapshot too — a template board never joins `snapshot.boards`.
    func sendSharedBoard(
        boardID: String,
        boardName: String,
        relayURLs: [String],
        to recipientValue: String
    ) async throws {
        if let group = groupConversation(id: recipientValue) {
            let identity = try outboundIdentity()
            let delivery = SharedBoardDelivery(
                boardID: boardID,
                boardName: boardName,
                relayURLs: TaskifyRelayURL.normalizedList(relayURLs)
            )
            let envelope = TaskifyShareEnvelope(
                item: .board(delivery),
                senderNpub: identity.npub
            )
            try await sendDirectMessage(to: group.groupID, content: envelope.messageContent())
            return
        }
        guard let recipientPublicKey = NostrPublicKey.parse(recipientValue) else {
            throw StructuredShareSendError.invalidRecipient
        }
        guard recipientPublicKey.hexString != identityPublicKey else {
            throw StructuredShareSendError.cannotSendToSelf
        }
        let identity = try outboundIdentity()
        let knownRecipientRelays = directMessageDiscoveryRelayURLs(
            recipientPublicKey: recipientPublicKey.hexString
        )
        let fallbackRelays = TaskifyRelayURL.normalizedList(
            knownRecipientRelays + relayURLs
        )
        guard !fallbackRelays.isEmpty else { throw StructuredShareSendError.noRelays }
        guard let deliveryPlan = await nip17DeliveryPlan(
            recipientPublicKey: recipientPublicKey.hexString,
            discoveryRelayURLs: fallbackRelays,
            identity: identity
        ) else { throw StructuredShareSendError.noRelays }

        guard acceptsAccountActivity(identity.publicKeyHex) else { throw NostrDirectMessageError.identityUnavailable }
        let delivery = SharedBoardDelivery(
            boardID: boardID,
            boardName: boardName,
            relayURLs: TaskifyRelayURL.normalizedList(
                relayURLs + deliveryPlan.recipientRelayURLs
            )
        )
        let envelope = TaskifyShareEnvelope(
            item: .board(delivery),
            senderNpub: identity.npub
        )
        try await sendDirectMessage(
            to: recipientPublicKey.hexString,
            content: envelope.messageContent(),
            resolvedDeliveryPlan: deliveryPlan
        )
    }


    func refreshContacts() {
        guard !isRefreshingContacts else { return }
        contactRefreshTask?.cancel()
        contactRefreshTask = Task { [weak self] in
            await self?.refreshContactsFromNostr(silent: false)
        }
    }

    /// Reuses the mutation-aware path so a manual refresh cannot overwrite an edit that has
    /// been shown locally but has not finished its background publication yet.
    func refreshContactsFromDirectory() {
        guard !isRefreshingContacts else { return }
        contactPublishTask?.cancel()
        contactPublishTask = Task { [weak self] in
            await self?.reconcileAndEnrichContacts()
        }
    }

    /// A lookup already in flight against the device defaults must not block the retry against
    /// the account relays supplied by the encrypted backup.
    private func restartContactsAfterRelayChange() {
        contactRefreshTask?.cancel()
        contactRefreshTask = nil
        isRefreshingContacts = false
        lastContactRefreshAt = nil
        refreshContactsFromDirectory()
    }

    func refreshContactsIfNeeded() {
#if DEBUG
        guard ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_CHAT_FIXTURE"] != "1" else { return }
#endif
        guard !isLoading,
              !isRefreshingContacts,
              lastContactRefreshAt.map({ Date().timeIntervalSince($0) > 60 }) ?? true else { return }
        refreshContactsFromDirectory()
    }

    @discardableResult
    func saveNostrContact(
        publicKeyValue: String,
        petname: String?,
        relayURL: String?
    ) async throws -> NostrContact {
        let identity = try activeIdentity()
        guard let key = NostrPublicKey.parse(publicKeyValue) else {
            throw NostrContactDirectoryError.invalidPublicKey
        }
        guard key.hexString != identity.publicKeyHex else {
            throw NostrContactDirectoryError.cannotAddSelf
        }

        let fallback = TaskifyRelayURL.normalizedList(
            (relayURL.map { [$0] } ?? []) + contactsSyncRelayURLs
        )
        guard !fallback.isEmpty else { throw NostrContactDirectoryError.noRelays }

        // Contact edits are local-first. The editor should close as soon as the encrypted list
        // is durably queued; relay reconciliation and profile/relay discovery are enrichment,
        // not prerequisites for accepting the edit. This also prevents a refresh already in
        // flight from overwriting the new contact after the sheet dismisses.
        let timestamp = nextNostrTimestamp(after: snapshot.contactsListUpdatedAt ?? 0)
        guard let localContact = snapshot.upsertContact(
            publicKeyValue: key.hexString,
            relayURLs: fallback,
            petname: petname,
            updatedAt: timestamp
        ) else { throw NostrContactDirectoryError.invalidPublicKey }
        pendingContactDeletions.remove(localContact.publicKey)
        pendingContactUpserts[localContact.publicKey] = localContact
        contactMutationGeneration &+= 1
        scheduleSave(immediate: true)
        contactSyncStatus = "Saved • syncing privately"
        scheduleContactSync()
        return snapshot.contact(publicKeyValue: localContact.publicKey) ?? localContact
    }

    func deleteNostrContact(publicKey: String) async throws {
        _ = try activeIdentity()
        guard snapshot.contact(publicKeyValue: publicKey) != nil else {
            throw NostrContactDirectoryError.contactUnavailable
        }
        let timestamp = nextNostrTimestamp(after: snapshot.contactsListUpdatedAt ?? 0)
        guard let removedKey = NostrPublicKey.parse(publicKey)?.hexString,
              snapshot.removeContact(publicKeyValue: publicKey, updatedAt: timestamp) else {
            throw NostrContactDirectoryError.contactUnavailable
        }
        pendingContactUpserts.removeValue(forKey: removedKey)
        pendingContactDeletions.insert(removedKey)
        contactMutationGeneration &+= 1
        scheduleSave(immediate: true)
        contactSyncStatus = "Removed • syncing privately"
        scheduleContactSync()
    }

    // MARK: - Own profile (My Card)

    /// The user's own contact-style representation for avatars and the chat header: the saved
    /// directory entry when one exists, otherwise the locally-known profile.
    var ownContactRepresentation: NostrContact? {
        guard !identityPublicKey.isEmpty else { return nil }
        if var stored = nostrContact(publicKey: identityPublicKey) {
            if let ownProfile { stored.profile = ownProfile }
            return stored
        }
        return NostrContact(publicKeyValue: identityPublicKey, profile: ownProfile)
    }

    func loadOwnProfileIfNeeded() {
        Task { await loadOwnProfile() }
    }

    func loadOwnProfile() async {
        if let task = ownProfileLoadTask {
            await task.value
            return
        }
        let account = identityPublicKey
        guard !account.isEmpty else { return }
        let relays = TaskifyRelayURL.normalizedList(
            contactsSyncRelayURLs
                + (accountBackupLocalEdits.previousAppRelays ?? [])
                + snapshot.boards.flatMap(\.syncRelayURLs)
                + TaskifyRelayDefaults.urls
        )
        guard !relays.isEmpty else { return }
        let previousEventID = ownProfileEventID
        isLoadingOwnProfile = true
        let task = Task { @MainActor in
            defer {
                if identityPublicKey == account {
                    isLoadingOwnProfile = false
                    ownProfileLoadTask = nil
                }
            }
            guard let event = await NostrContactFinder.latestProfileEvent(
                publicKey: account,
                relayURLs: relays,
                fetcher: syncEngine
            ), !Task.isCancelled, identityPublicKey == account,
               ownProfileEventID == previousEventID,
               let profile = NostrContactProfile.decode(event: event) else { return }
            ownProfile = profile
            ownProfileEventID = event.id
            ownProfileEventContent = event.content
            try? NostrOwnProfileStore.save(event, for: account, defaults: accountDefaults)
        }
        ownProfileLoadTask = task
        await task.value
    }

    /// Publishes the edited profile as a NIP-01 kind:0 event and deletes the superseded profile
    /// event, mirroring the PWA's `publishProfileMetadata` (`taskify-pwa/src/nostr/ProfilePublisher.ts`).
    func publishOwnProfile(_ draft: NostrProfileDraft) async throws {
        let identity = try activeIdentity()
        let relays = contactsSyncRelayURLs
        guard !relays.isEmpty else { throw NostrContactDirectoryError.noRelays }

        isPublishingProfile = true
        profilePublishMessage = nil
        defer { isPublishingProfile = false }

        // Deleting the superseded event needs its id and content, so learn the current
        // profile first; the content is merged into the new event so keys other clients
        // wrote (banner, website, …) survive the edit.
        if ownProfileEventID == nil {
            await loadOwnProfile()
        }
        guard identityPublicKey == identity.publicKeyHex, !Task.isCancelled else {
            throw NostrContactDirectoryError.identityUnavailable
        }
        let previousEventID = ownProfileEventID
        let createdAt = max(nextNostrTimestamp(), (ownProfile?.eventCreatedAt ?? 0) + 1)
        let previousContent = ownProfileEventContent
        let event = try await TaskifyRelayProofOfWork.prepare(difficulty: 0) {
            try NostrProfileContract.event(
            draft: draft,
            previousContent: previousContent,
            identity: identity,
            createdAt: createdAt
        )
        }
        guard acceptsAccountActivity(identity.publicKeyHex) else {
            throw NostrContactDirectoryError.identityUnavailable
        }
        await syncEngine.configure(
            boards: snapshot.boardsForSync,
            auxiliaryRelayURLs: TaskifyRelayURL.normalizedList(sharedInboxRelayURLs + contactsSyncRelayURLs),
            inboxPublicKey: identity.publicKeyHex,
            inboxRelayURLs: effectiveNIP17InboxRelayURLs
        )
        try await syncEngine.publish(
            event,
            relayURLs: relays,
            outboxScope: Self.profileOutboxScope,
            recordID: "kind-0"
        )
        guard identityPublicKey == identity.publicKeyHex else {
            throw NostrContactDirectoryError.identityUnavailable
        }
        ownProfileEventID = event.id
        ownProfileEventContent = event.content
        try? NostrOwnProfileStore.save(event, for: identity.publicKeyHex, defaults: accountDefaults)
        ownProfile = NostrContactProfile(
            name: draft.username,
            displayName: draft.displayName,
            username: draft.username,
            about: draft.about,
            picture: draft.picture,
            lud16: draft.lud16,
            nip05: draft.nip05,
            eventCreatedAt: createdAt
        )
        profilePublishMessage = "Profile published"

        if let previousEventID, previousEventID != event.id {
            guard acceptsAccountActivity(identity.publicKeyHex) else { return }
            let deletionTimestamp = nextNostrTimestamp()
            let deletion = try await TaskifyRelayProofOfWork.prepare(difficulty: 0) {
                try NostrProfileContract.deletionEvent(
                previousEventID: previousEventID,
                identity: identity,
                createdAt: deletionTimestamp
            )
            }
            try? await syncEngine.publish(
                deletion,
                relayURLs: contactsSyncRelayURLs,
                outboxScope: Self.profileOutboxScope,
                recordID: "kind-5-\(previousEventID)"
            )
        }
    }

    /// Uploads a profile picture to the configured file server for the public kind:0 event.
    func uploadProfilePicture(_ imageData: Data, filename: String, contentType: String) async throws -> String {
        let identity = try activeIdentity()
        let entry = TaskifyMediaServerSettings.configuredEntry(defaults: accountDefaults)
        guard let server = URL(string: entry.url) else {
            throw ProfilePictureUploadError.invalidServer
        }
        if entry.type == .blossom {
            return try await BlossomClient.upload(
                imageData,
                privateKey: identity.privateKey,
                server: server,
                contentType: contentType
            )
        }
        return try await Nip96Client.upload(
            imageData,
            filename: filename,
            privateKey: identity.privateKey,
            server: server
        )
    }

    func prepareForBackground() async {
        guard !Task.isCancelled, !isLoading, !restoringBackup else { return }
        // Finish preparing and durably queueing edits before the background delivery pass.
        await taskPublicationTask?.value
        guard !Task.isCancelled else { return }
        await persistImmediately()
        guard !Task.isCancelled else { return }
        if accountBackupPublishPending {
            accountBackupPublishTask?.cancel()
            accountBackupPublishTask = nil
            await publishAccountBackupSafely()
            guard !Task.isCancelled else { return }
        }
        await syncEngine.flushQueuedPublishes()
        guard !Task.isCancelled else { return }
        backgroundSyncStatus = pendingSyncChangeCount > 0
            ? "Queued for background delivery"
            : "Ready"

        // Edits already schedule reminders. Give that work the remaining handoff time
        // without starting another notification settings query or delaying delivery.
        await notificationTask?.value
    }

    func performBackgroundRefresh() async -> Bool {
        let loadDeadline = Date().addingTimeInterval(5)
        while isLoading, Date() < loadDeadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !Task.isCancelled, !isLoading else { return false }

        backgroundSyncStatus = "Refreshing"
        // Tasks saved from the share sheet are added here too, so they publish without a launch.
        await importSharedTaskDrafts()
        await persistImmediately()
        if accountBackupPublishPending {
            accountBackupPublishTask?.cancel()
            accountBackupPublishTask = nil
            await publishAccountBackupSafely()
        }
        if let identity = cachedIdentity {
            refreshAccountSync(identity: identity)
            let accountSyncDeadline = Date().addingTimeInterval(6)
            while !Task.isCancelled, isCheckingAccountBackup, Date() < accountSyncDeadline {
                try? await Task.sleep(for: .milliseconds(300))
            }
        }

        await syncEngine.retryNow()
        let listenUntil = Date().addingTimeInterval(3)
        let deadline = Date().addingTimeInterval(18)
        var remaining = await syncEngine.pendingPublishCount()

        while !Task.isCancelled, Date() < deadline {
            await syncEngine.flushQueuedPublishes()
            remaining = await syncEngine.pendingPublishCount()
            if remaining == 0, Date() >= listenUntil { break }
            try? await Task.sleep(for: .milliseconds(500))
        }

        guard !Task.isCancelled else { return false }
        await persistImmediately()
        backgroundSyncStatus = remaining == 0
            ? "Refreshed in background"
            : "Waiting for relay delivery"
        return remaining == 0
    }

    func backgroundRefreshExpired() {
        backgroundSyncStatus = "Waiting for another iOS refresh"
    }

    @discardableResult
    func createWeekBoard(name: String) -> Bool {
        guard let board = snapshot.createWeekBoard(name: name, relayURLs: appRelays) else {
            return false
        }
        scheduleSave()
        reconfigureSync()
        publishBoard(board)
        return true
    }

    @discardableResult
    func createListBoard(name: String) -> Bool {
        guard let board = snapshot.createListBoard(name: name, relayURLs: appRelays) else {
            return false
        }
        scheduleSave()
        reconfigureSync()
        publishBoard(board)
        return true
    }

    @discardableResult
    func createCompoundBoard(name: String, childBoardIDs: [String]) -> Bool {
        guard let board = snapshot.createCompoundBoard(
            name: name,
            childBoardIDs: childBoardIDs,
            relayURLs: appRelays
        ) else { return false }
        scheduleSave()
        reconfigureSync()
        publishBoard(board)
        return true
    }

    var bibleTrackerEnabled: Bool {
        snapshot.boards.contains { $0.id == TaskifySnapshot.bibleBoardID && !$0.hidden }
    }

    /// Toggles the singleton Bible reading tracker board on/off. Local-only: unlike other board
    /// kinds, this never publishes to Nostr since the board carries no shareable content.
    @discardableResult
    func setBibleTrackerEnabled(_ enabled: Bool) -> Bool {
        guard snapshot.setBibleTrackerEnabled(enabled) else { return false }
        scheduleSave()
        return true
    }

    /// Saves the Fasting Reminders settings and immediately reconciles the generated tasks
    /// against the new schedule (e.g. flipping from "weekday" to "random" replaces future
    /// occurrences right away rather than waiting for the next app launch).
    func updateFastingReminders(
        enabled: Bool,
        mode: FastingRemindersMode,
        perMonth: Int,
        weekday: Int,
        fromSync: Bool = false
    ) {
        let wasEnabled = fastingRemindersEnabled
        FastingRemindersSettings.save(
            enabled: enabled,
            mode: mode,
            perMonth: perMonth,
            weekday: weekday,
            defaults: accountDefaults
        )
        fastingRemindersEnabled = FastingRemindersSettings.enabled(defaults: accountDefaults)
        fastingRemindersMode = FastingRemindersSettings.mode(defaults: accountDefaults)
        fastingRemindersPerMonth = FastingRemindersSettings.perMonth(defaults: accountDefaults)
        fastingRemindersWeekday = FastingRemindersSettings.weekday(defaults: accountDefaults)
        // Turning the feature off here clears pending reminders; a synced "off" doesn't publish
        // deletions (the PWA only hides them locally).
        reconcileFastingReminders(removeExistingWhenDisabled: wasEnabled && !enabled && !fromSync)
        if !fromSync { recordAccountBackupSettingEdit(Self.accountBackupFastingKeys) }
    }

    /// Re-runs fasting-reminder task generation against the current settings. Safe to call
    /// repeatedly (e.g. on every app launch) — it only creates/prunes tasks that drifted from
    /// the desired schedule.
    func reconcileFastingReminders(removeExistingWhenDisabled: Bool = false) {
        // Turning the feature off acts at once. Generation waits for relay history and for this
        // launch's account-sync lookup: until the account's boards and their reminders are here,
        // the only week board may be this device's own startup board.
        guard (canGenerateSharedTasks && accountSyncSettled) || removeExistingWhenDisabled else { return }
        // Calling a `mutating` method directly on `snapshot` fires its `didSet` even when the
        // method changes nothing — invalidating every observing view and discarding the lookup
        // cache. Reconcile a copy and write back only when it actually differs.
        var updated = snapshot
        let result = updated.reconcileFastingReminders(
            enabled: fastingRemindersEnabled,
            mode: fastingRemindersMode,
            weekday: fastingRemindersWeekday,
            perMonth: fastingRemindersPerMonth,
            seed: FastingRemindersSettings.seed(defaults: accountDefaults),
            calendar: weekCalendar,
            removeExistingWhenDisabled: removeExistingWhenDisabled
        )
        if updated != snapshot {
            snapshot = updated
        }
        guard !result.created.isEmpty || !result.updatedIDs.isEmpty else { return }
        scheduleSave()
        let deletedIDs = Set(result.updatedIDs.filter { taskID in
            snapshot.tasks.first(where: { $0.id == taskID })?.isDeleted == true
        })
        synchronizeTasks(
            result.created.map(\.id) + result.updatedIDs.filter { !deletedIDs.contains($0) },
            deletionTaskIDs: deletedIDs.sorted()
        )
    }

    private static let scriptureMemorySeriesID = ScriptureMemoryAlgorithm.seriesID
    private static let scriptureMemoryStorageKey = "taskify.scriptureMemory.state.v1"

    static func loadScriptureMemoryState(defaults: UserDefaults) -> ScriptureMemoryState {
        guard let data = defaults.data(forKey: scriptureMemoryStorageKey),
              let decoded = try? JSONDecoder().decode(ScriptureMemoryState.self, from: data) else {
            return ScriptureMemoryState()
        }
        return decoded
    }

    func persistScriptureMemoryState() {
        guard let data = try? JSONEncoder().encode(scriptureMemoryState) else { return }
        accountDefaults.set(data, forKey: Self.scriptureMemoryStorageKey)
        if !isApplyingSyncedScriptureMemory {
            scheduleAppStatePublish(AppStateSyncContract.scriptureMemoryDTag)
        }
    }

    /// Boards a scripture-memory review task can be created on. Compound boards are excluded:
    /// their "columns" belong to child list boards, so a task can't be unambiguously placed there.
    var scriptureMemoryEligibleBoards: [Board] {
        tasksSnapshot.boards.filter { $0.isVisible && ($0.kind == .week || $0.kind == .list) }
    }

    func addScriptureMemoryEntry(bookID: String, chapter: Int, startVerse: Int?, endVerse: Int?) {
        let entry = ScriptureMemoryEntry(
            bookID: bookID,
            chapter: chapter,
            startVerse: startVerse,
            endVerse: endVerse,
            addedAtISO: ISO8601DateFormatter().string(from: Date())
        )
        scriptureMemoryState.entries.append(entry)
        persistScriptureMemoryState()
        reconcileScriptureMemory()
    }

    func updateScriptureMemoryVerseText(entryID: String, text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = scriptureMemoryState.entries.firstIndex(where: { $0.id == entryID }),
              (scriptureMemoryState.entries[index].verseText?.text ?? "") != text else { return }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let previousEdit = scriptureMemoryState.entries[index].verseText.flatMap { formatter.date(from: $0.updatedAtISO) }
        let timestamp = formatter.string(from: max(Date(), previousEdit?.addingTimeInterval(0.001) ?? .distantPast))
        scriptureMemoryState.entries[index].verseText = .init(text: text, updatedAtISO: timestamp)
        persistScriptureMemoryState()
    }

    func scriptureMemoryVerseText(for task: TaskItem) -> String? {
        guard let entryID = task.scriptureMemoryID ?? scriptureMemoryStringField(task, key: "scriptureMemoryId") else {
            return nil
        }
        return scriptureMemoryState.entries.first(where: { $0.id == entryID })?.reviewText
    }

    func removeScriptureMemoryEntry(_ entryID: String) {
        guard scriptureMemoryState.entries.contains(where: { $0.id == entryID }) else { return }
        scriptureMemoryState.entries.removeAll { $0.id == entryID }
        persistScriptureMemoryState()
        // The PWA removes every task tied to the passage. Do the same here so an older completed
        // occurrence cannot later seed another recurrence after the passage has been removed.
        let taskIDs = snapshot.tasks.compactMap { task in
            task.scriptureMemoryID == entryID && !task.isDeleted ? task.id : nil
        }
        for taskID in taskIDs {
            deleteTask(taskID)
        }
        reconcileScriptureMemory()
    }

    func updateScriptureMemorySettings(
        enabled: Bool,
        boardID: String?,
        frequency: ScriptureMemoryFrequency,
        publish: Bool = true
    ) {
        ScriptureMemorySettings.setEnabled(enabled, defaults: accountDefaults)
        ScriptureMemorySettings.setBoardID(boardID, defaults: accountDefaults)
        ScriptureMemorySettings.setFrequency(frequency, defaults: accountDefaults)
        scriptureMemoryEnabled = ScriptureMemorySettings.enabled(defaults: accountDefaults)
        scriptureMemoryBoardID = ScriptureMemorySettings.boardID(defaults: accountDefaults)
        scriptureMemoryFrequency = ScriptureMemorySettings.frequency(defaults: accountDefaults)
        reconcileScriptureMemory()
        if publish { recordAccountBackupSettingEdit(Self.accountBackupScriptureKeys) }
    }

    func setScriptureMemorySort(_ sort: ScriptureMemorySort) {
        ScriptureMemorySettings.setSort(sort, defaults: accountDefaults)
        scriptureMemorySort = sort
    }

    /// Marks an entry reviewed right now: completes its pending task if one exists (so the
    /// board reflects it too), otherwise advances the entry directly. Matches the PWA's
    /// `handleReviewScriptureMemory`.
    func reviewScriptureMemoryEntry(_ entryID: String) {
        if let pending = snapshot.tasks.first(where: {
            $0.scriptureMemoryID == entryID && !$0.completed && !$0.isDeleted
        }) {
            toggleCompletion(pending.id)
            return
        }
        guard let index = scriptureMemoryState.entries.firstIndex(where: { $0.id == entryID }) else { return }
        scriptureMemoryState.entries[index].stage = min(
            ScriptureMemoryAlgorithm.maxStage,
            max(0, scriptureMemoryState.entries[index].stage + 1)
        )
        scriptureMemoryState.entries[index].totalReviews += 1
        let completedAtISO = ISO8601DateFormatter().string(from: Date())
        scriptureMemoryState.entries[index].lastReviewISO = completedAtISO
        scriptureMemoryState.entries[index].scheduledAtISO = nil
        scriptureMemoryState.lastReviewISO = completedAtISO
        persistScriptureMemoryState()
        reconcileScriptureMemory()
    }

    /// Advances completed reviews, repairs tasks created by older native builds, and maintains
    /// the same recurring review series as the PWA. In particular, "Daily" is a real daily
    /// recurrence; spaced-repetition chooses *which passage* appears on each occurrence rather
    /// than delaying the next task beyond the configured frequency.
    @discardableResult
    /// Writes a batch of task edits to `snapshot` as a single observed mutation.
    ///
    /// Empties the batch so a caller can reuse it between passes without re-applying edits.
    private func applyPendingTaskEdits(_ edits: inout [Int: TaskItem]) {
        guard !edits.isEmpty else { return }
        var tasks = snapshot.tasks
        for (index, task) in edits where tasks.indices.contains(index) {
            tasks[index] = task
        }
        snapshot.tasks = tasks
        edits.removeAll(keepingCapacity: true)
    }

    func reconcileScriptureMemory() -> Set<String> {
        guard scriptureMemoryEnabled, !scriptureMemoryState.entries.isEmpty else { return [] }

        let isoFormatter = ISO8601DateFormatter()
        let now = Date()
        let nowISO = isoFormatter.string(from: now)
        let recurrence = ScriptureMemoryAlgorithm.recurrence(for: scriptureMemoryFrequency)
        var updatedTaskIDs: Set<String> = []
        var reviewedTasks: [(entryID: String, dueDate: Date?, completedAt: Date)] = []
        var stateChanged = false

        /// Entry position by id, so the passes below can look one up directly. They previously
        /// scanned the entry array for every task on the board, which is a full O(tasks × entries)
        /// sweep — and this runs once per merged task during a relay replay.
        var entryIndexByID: [String: Int] = [:]
        entryIndexByID.reserveCapacity(scriptureMemoryState.entries.count)
        for (index, entry) in scriptureMemoryState.entries.enumerated() {
            entryIndexByID[entry.id] = index
        }

        /// Task edits are collected and applied in a single write.
        ///
        /// `snapshot.tasks[index] = task` goes through `snapshot`'s observed setter, so each one
        /// copies the whole snapshot, fires `didSet`, wipes the lookup cache and bumps the
        /// revision every view memoizes against. Doing that once per changed task turned a
        /// routine reconcile into dozens of full invalidations.
        var pendingTaskEdits: [Int: TaskItem] = [:]

        // Older native builds left these PWA fields in preservedSyncFields and used a different
        // series id. Promote them into the native model so review history survives local storage
        // and future Nostr publishes.
        // Deleted tasks are left alone, and completed ones are updated locally but not
        // republished: stamping settings onto every task of a long review history republished
        // hundreds of them whenever a setting differed (a fresh sign-in did it twice).
        for index in snapshot.tasks.indices {
            var task = snapshot.tasks[index]
            guard isScriptureMemoryTask(task), !task.isDeleted else { continue }
            var taskChanged = false

            if task.scriptureMemoryID == nil,
               let value = scriptureMemoryStringField(task, key: "scriptureMemoryId") {
                task.scriptureMemoryID = value
                taskChanged = true
            }
            if task.scriptureMemoryStage == nil,
               let value = scriptureMemoryIntegerField(task, key: "scriptureMemoryStage") {
                task.scriptureMemoryStage = value
                taskChanged = true
            }
            if task.scriptureMemoryPreviousReviewISO == nil,
               let value = scriptureMemoryStringField(task, key: "scriptureMemoryPrevReviewISO") {
                task.scriptureMemoryPreviousReviewISO = value
                taskChanged = true
            }
            if task.scriptureMemoryScheduledAtISO == nil,
               let value = scriptureMemoryStringField(task, key: "scriptureMemoryScheduledAt") {
                task.scriptureMemoryScheduledAtISO = value
                taskChanged = true
            }
            // A review that lost its passage link (as PWA copies could before the link was in
            // task events) is linked again to the one passage its title names (C7-4).
            if let entry = ScriptureMemoryAlgorithm.passageToRelink(task, entries: scriptureMemoryState.entries) {
                task.scriptureMemoryID = entry.id
                task.scriptureMemoryStage = entry.stage
                task.scriptureMemoryPreviousReviewISO = entry.lastReviewISO
                taskChanged = true
            }
            if let entryID = task.scriptureMemoryID,
               let entryIndex = entryIndexByID[entryID] {
                let entry = scriptureMemoryState.entries[entryIndex]
                if task.scriptureMemoryStage == nil {
                    task.scriptureMemoryStage = entry.stage
                    taskChanged = true
                }
                if task.scriptureMemoryPreviousReviewISO == nil,
                   let lastReviewISO = entry.lastReviewISO {
                    task.scriptureMemoryPreviousReviewISO = lastReviewISO
                    taskChanged = true
                }
                if task.scriptureMemoryScheduledAtISO == nil,
                   let scheduledAtISO = entry.scheduledAtISO {
                    task.scriptureMemoryScheduledAtISO = scheduledAtISO
                    taskChanged = true
                }
            }
            if task.seriesID != Self.scriptureMemorySeriesID {
                task.seriesID = Self.scriptureMemorySeriesID
                taskChanged = true
            }
            if task.recurrence != recurrence {
                task.recurrence = recurrence
                taskChanged = true
            }

            if taskChanged {
                pendingTaskEdits[index] = task
                if !task.completed { updatedTaskIDs.insert(task.id) }
            }
        }

        applyPendingTaskEdits(&pendingTaskEdits)

        // Apply every newly observed completion exactly once. The stage stored on the task is the
        // pre-review stage used by the PWA, which prevents out-of-order relay events from jumping
        // an entry more than one level.
        for task in snapshot.tasks where task.completed && !task.isDeleted {
            guard let entryID = task.scriptureMemoryID,
                  let completedAt = task.completedAt,
                  let entryIndex = entryIndexByID[entryID] else { continue }
            let entry = scriptureMemoryState.entries[entryIndex]
            if ScriptureMemoryAlgorithm.reviewAlreadyApplied(
                completedAt: completedAt,
                entryLastReviewISO: entry.lastReviewISO
            ) {
                continue
            }
            let stageBefore = task.scriptureMemoryStage ?? entry.stage
            scriptureMemoryState.entries[entryIndex].stage = min(
                ScriptureMemoryAlgorithm.maxStage,
                max(0, stageBefore + 1)
            )
            scriptureMemoryState.entries[entryIndex].totalReviews += 1
            scriptureMemoryState.entries[entryIndex].lastReviewISO = isoFormatter.string(from: completedAt)
            scriptureMemoryState.entries[entryIndex].scheduledAtISO = nil
            if (scriptureMemoryState.lastReviewISO.flatMap { isoFormatter.date(from: $0) }
                ?? .distantPast) < completedAt {
                scriptureMemoryState.lastReviewISO = isoFormatter.string(from: completedAt)
            }
            reviewedTasks.append((entryID, task.dueDate, completedAt))
            stateChanged = true
        }

        let eligibleBoards = scriptureMemoryEligibleBoards
        let selectedBoard = scriptureMemoryBoardID.flatMap { boardID in
            eligibleBoards.first(where: { $0.id == boardID })
        }
        // Without a configured board, fall back to the first eligible one only once this device
        // knows the synced settings and relay history: on a fresh sign-in that fallback is the
        // empty startup board, and the real setting arrives seconds later.
        let fallbackAllowed = accountSyncSettled && canGenerateSharedTasks
        guard let targetBoard = selectedBoard ?? (fallbackAllowed ? eligibleBoards.first : nil),
              targetBoard.kind != .list || !targetBoard.columns.isEmpty else {
            if stateChanged { persistScriptureMemoryState() }
            if !updatedTaskIDs.isEmpty {
                synchronizeTasks(updatedTaskIDs.sorted())
            }
            return updatedTaskIDs
        }

        // The PWA automatically chooses the first eligible board if a saved board was removed or
        // Scripture Memory was enabled before any board existed. Persist that fallback instead of
        // merely displaying it in the picker while task creation remains blocked by a nil id.
        if scriptureMemoryBoardID != targetBoard.id {
            ScriptureMemorySettings.setBoardID(targetBoard.id, defaults: accountDefaults)
            scriptureMemoryBoardID = targetBoard.id
        }

        let calendar = weekCalendar
        // An older build ended the review series here with a series cutoff, deleting every review
        // that arrived from other devices while the relays kept them open. With no open review,
        // the current one comes back and is republished so every device converges on it.
        if canGenerateSharedTasks,
           !snapshot.tasks.contains(where: { isScriptureMemoryTask($0) && !$0.completed && !$0.isDeleted }),
           let restore = ScriptureMemoryAlgorithm.reviewDeletedByCutoffToRestore(
               snapshot.tasks,
               today: now,
               calendar: calendar
           ),
           let index = snapshot.tasks.firstIndex(where: { $0.id == restore.id }) {
            var task = snapshot.tasks[index]
            task.deleted = false
            task.recurrence = recurrence
            snapshot.tasks[index] = task
            updatedTaskIDs.insert(task.id)
        }

        // Only open review tasks follow the configured board; history stays where it was. Not
        // before this device's open tasks are checked against the relays: moving a copy another
        // device already completed or deleted republishes it, open, on the new board.
        for index in snapshot.tasks.indices where canGenerateSharedTasks {
            var task = snapshot.tasks[index]
            guard isScriptureMemoryTask(task), !task.isDeleted, !task.completed else { continue }
            var taskChanged = false
            if task.boardID != targetBoard.id {
                task.boardID = targetBoard.id
                task.columnID = targetBoard.kind == .week
                    ? task.dueDate.map { WeekdayColumn.containing($0, calendar: calendar).rawValue }
                    : targetBoard.columns.first?.id
                taskChanged = true
            } else if targetBoard.kind == .week,
                      let dueDate = task.dueDate {
                let dueColumnID = WeekdayColumn.containing(dueDate, calendar: calendar).rawValue
                if task.columnID != dueColumnID {
                    task.columnID = dueColumnID
                    taskChanged = true
                }
            } else if targetBoard.kind == .list,
                      !targetBoard.columns.contains(where: { $0.id == task.columnID }),
                      let firstColumnID = targetBoard.columns.first?.id {
                task.columnID = firstColumnID
                taskChanged = true
            }
            if taskChanged {
                pendingTaskEdits[index] = task
                updatedTaskIDs.insert(task.id)
            }
        }

        applyPendingTaskEdits(&pendingTaskEdits)

        // The generic recurrence engine initially clones the passage that was just completed.
        // Retarget that new occurrence to the passage the spaced-repetition algorithm selects,
        // exactly as the PWA's completion path does.
        var retargetedTaskIDs: Set<String> = []
        for review in reviewedTasks.sorted(by: { $0.completedAt < $1.completedAt }) {
            let candidates = snapshot.tasks.indices.filter { index in
                let task = snapshot.tasks[index]
                guard !task.completed,
                      !task.isDeleted,
                      task.scriptureMemoryID == review.entryID,
                      !retargetedTaskIDs.contains(task.id) else { return false }
                guard let reviewDueDate = review.dueDate, let dueDate = task.dueDate else {
                    return task.createdAt >= review.completedAt.addingTimeInterval(-2)
                }
                return dueDate > reviewDueDate
            }
            guard let nextIndex = candidates.min(by: {
                (snapshot.tasks[$0].dueDate ?? .distantFuture) < (snapshot.tasks[$1].dueDate ?? .distantFuture)
            }) else { continue }
            let selectionDate = snapshot.tasks[nextIndex].dueDate ?? now
            guard let selection = ScriptureMemoryAlgorithm.chooseNext(
                entries: scriptureMemoryState.entries,
                baseDays: Double(scriptureMemoryFrequency.days),
                now: selectionDate
            ) else { continue }
            applyScriptureMemorySelection(selection.entry, toTaskAt: nextIndex, scheduledAtISO: nowISO)
            if let entryIndex = entryIndexByID[selection.entry.id] {
                scriptureMemoryState.entries[entryIndex].scheduledAtISO = nowISO
            }
            stateChanged = true
            updatedTaskIDs.insert(snapshot.tasks[nextIndex].id)
            retargetedTaskIDs.insert(snapshot.tasks[nextIndex].id)
        }

        // One review at a time. Devices that diverged (a completion one of them missed, a stale
        // copy moved to the scripture board) can each leave an open review, and they'd pile up.
        // Every device keeps the same one and deletes the rest.
        if canGenerateSharedTasks {
            let openReviews = snapshot.tasks.filter {
                isScriptureMemoryTask($0) && !$0.completed && !$0.isDeleted
            }
            if let keep = ScriptureMemoryAlgorithm.reviewToKeep(openReviews) {
                var updated = snapshot
                for review in openReviews where review.id != keep.id {
                    let deleted = updated.deleteTask(taskID: review.id, scope: .single, editorPublicKey: identityPublicKey.nilIfEmpty)
                    updatedTaskIDs.formUnion(deleted.deletedTaskIDs)
                    // Its passage is no longer waiting on a review.
                    if let entryID = review.scriptureMemoryID, entryID != keep.scriptureMemoryID,
                       let entryIndex = entryIndexByID[entryID],
                       scriptureMemoryState.entries[entryIndex].scheduledAtISO != nil {
                        scriptureMemoryState.entries[entryIndex].scheduledAtISO = nil
                        stateChanged = true
                    }
                }
                if updated != snapshot { snapshot = updated }
            }
        }

        let hasActive = snapshot.tasks.contains {
            isScriptureMemoryTask($0) && !$0.completed && !$0.isDeleted
        }
        if !hasActive,
           canGenerateSharedTasks,
           let selection = ScriptureMemoryAlgorithm.chooseNext(
               entries: scriptureMemoryState.entries,
               baseDays: Double(scriptureMemoryFrequency.days),
               now: now
           ) {
            let dueDays = selection.stats.dueInDays.isFinite && selection.stats.dueInDays > 0
                ? Int(selection.stats.dueInDays.rounded(.up))
                : 0
            let dueDate = calendar.startOfDay(
                for: calendar.date(byAdding: .day, value: dueDays, to: now) ?? now
            )
            let resolvedColumnID = targetBoard.kind == .week
                ? WeekdayColumn.containing(dueDate, calendar: calendar).rawValue
                : targetBoard.columns.first?.id
            let hiddenUntil: Date?
            if targetBoard.kind == .list {
                hiddenUntil = dueDate > calendar.startOfDay(for: now) ? dueDate : nil
            } else {
                let currentWeek = WeekDateResolver.startOfWeek(
                    containing: now,
                    startingOn: weekStart,
                    calendar: calendar
                )
                let dueWeek = WeekDateResolver.startOfWeek(
                    containing: dueDate,
                    startingOn: weekStart,
                    calendar: calendar
                )
                hiddenUntil = dueWeek > currentWeek ? dueWeek : nil
            }
            let siblingOrders = snapshot.tasks.lazy
                .filter { $0.boardID == targetBoard.id && $0.columnID == resolvedColumnID && !$0.isDeleted }
                .map(\.order)
            let nextOrder = newTaskPosition == .top
                ? (siblingOrders.min() ?? 1) - 1
                : (siblingOrders.max() ?? -1) + 1
            // A date-derived id, like every later occurrence in the series: two devices that each
            // find no active review task (say, one whose passages synced before its tasks did)
            // create the same task instead of duplicates. An existing task with that id — even a
            // completed or deleted one — is never recreated.
            let bootstrapID = ScriptureMemoryAlgorithm.bootstrapTaskID(dueDate: dueDate, calendar: calendar)
            guard !snapshot.tasks.contains(where: { $0.id == bootstrapID }) else {
                if stateChanged { persistScriptureMemoryState() }
                if !updatedTaskIDs.isEmpty { synchronizeTasks(updatedTaskIDs.sorted()) }
                return updatedTaskIDs
            }
            let task = TaskItem(
                id: bootstrapID,
                boardID: targetBoard.id,
                title: "Review \(ScriptureMemoryAlgorithm.reference(for: selection.entry))",
                dueDate: dueDate,
                dueDateEnabled: true,
                recurrence: recurrence,
                seriesID: Self.scriptureMemorySeriesID,
                scriptureMemoryID: selection.entry.id,
                scriptureMemoryStage: selection.entry.stage,
                scriptureMemoryPreviousReviewISO: selection.entry.lastReviewISO,
                scriptureMemoryScheduledAtISO: nowISO,
                hiddenUntilDate: hiddenUntil,
                createdAt: now,
                order: nextOrder,
                columnID: resolvedColumnID
            )
            snapshot.tasks.append(task)
            if let entryIndex = entryIndexByID[selection.entry.id] {
                scriptureMemoryState.entries[entryIndex].scheduledAtISO = nowISO
            }
            stateChanged = true
            updatedTaskIDs.insert(task.id)
        }

        if stateChanged { persistScriptureMemoryState() }
        if !updatedTaskIDs.isEmpty {
            synchronizeTasks(updatedTaskIDs.sorted())
        }
        return updatedTaskIDs
    }

    private func isScriptureMemoryTask(_ task: TaskItem) -> Bool {
        ScriptureMemoryAlgorithm.isSeriesID(task.seriesID)
            || task.scriptureMemoryID != nil
            || scriptureMemoryStringField(task, key: "scriptureMemoryId") != nil
    }

    private func scriptureMemoryStringField(_ task: TaskItem, key: String) -> String? {
        guard case .string(let value)? = task.preservedSyncFields?[key] else { return nil }
        return value
    }

    private func scriptureMemoryIntegerField(_ task: TaskItem, key: String) -> Int? {
        switch task.preservedSyncFields?[key] {
        case .integer(let value):
            return Int(exactly: value)
        case .number(let value) where value.isFinite && value.rounded() == value:
            return Int(exactly: value)
        default:
            return nil
        }
    }

    private func applyScriptureMemorySelection(
        _ entry: ScriptureMemoryEntry,
        toTaskAt index: Int,
        scheduledAtISO: String
    ) {
        // One assignment instead of five keeps this to a single snapshot invalidation per
        // retarget, which matters on the per-merged-task replay path.
        var task = snapshot.tasks[index]
        task.title = "Review \(ScriptureMemoryAlgorithm.reference(for: entry))"
        task.scriptureMemoryID = entry.id
        task.scriptureMemoryStage = entry.stage
        task.scriptureMemoryPreviousReviewISO = entry.lastReviewISO
        task.scriptureMemoryScheduledAtISO = scheduledAtISO
        snapshot.tasks[index] = task
    }

    @discardableResult
    func renameBoard(boardID: String, name: String) -> Bool {
        var updated = snapshot
        guard updated.renameBoard(boardID: boardID, name: name),
              let board = updated.boards.first(where: { $0.id == boardID }) else { return false }
        // A rename to the same name reports success but changed nothing — don't save or publish
        // a board event for it.
        guard updated != snapshot else { return true }
        snapshot = updated
        scheduleSave()
        publishBoard(board)
        return true
    }

    /// Lets edits made outside the app (`TaskifyExternalActions`) use this device's settings.
    private func mirrorDeviceTaskSettings() {
        // Widgets, App Intents and the Watch bridge use the default/primary account store only.
        // A secondary Mac account must not rewrite that shared projection with its own identity.
        guard mirrorsPrimaryDeviceTaskSettings else { return }
        let editor = identityPublicKey.nilIfEmpty
        let streaks = streaksEnabled, weekStart = weekStart, position = newTaskPosition
        TaskifyDeviceTaskSettings.update {
            $0.streaksEnabled = streaks
            $0.weekStart = weekStart
            $0.newTaskPosition = position
            $0.editorPublicKey = editor
        }
    }

    func setStreaksEnabled(_ enabled: Bool) {
        TaskStreakSettings.setEnabled(enabled, defaults: accountDefaults)
        streaksEnabled = enabled
    }

    func setNewTaskPosition(_ position: NewTaskPosition) {
        TaskOrderingSettings.setPosition(position, defaults: accountDefaults)
        newTaskPosition = position
    }

    func setWeekStart(_ weekday: WeekdayColumn) {
        guard WeekdayColumn.supportedWeekStarts.contains(weekday),
              weekday != weekStart else { return }
        WeekLayoutSettings.setStart(weekday, defaults: accountDefaults)
        weekStart = weekday

        var updated = snapshot
        let updatedTaskIDs = updated.rebaseWeekVisibility(
            startingOn: weekday,
            calendar: weekCalendar
        )
        if updated != snapshot {
            snapshot = updated
            scheduleSave()
            synchronizeTasks(updatedTaskIDs.sorted())
        }

        reconcileFastingReminders()
        reconcileScriptureMemory()
        if showFullWeekRecurring { ensureFullWeekTaskRecurrences() }
    }

    func setShowFullWeekRecurring(_ enabled: Bool) {
        accountDefaults.set(enabled, forKey: TaskPresentationSettings.showFullWeekRecurringKey)
        showFullWeekRecurring = enabled
        if enabled { ensureFullWeekTaskRecurrences() }
    }

    func setStartupTab(_ tab: StartupTab) {
        StartupViewSettings.setTab(tab, defaults: accountDefaults)
        startupTab = tab
    }

    func startupBoardID(for weekday: WeekdayColumn) -> String? {
        startupBoardIDsByWeekday[weekday.calendarWeekday - 1]
    }

    func setStartupBoardID(_ boardID: String?, for weekday: WeekdayColumn) {
        let weekdayIndex = weekday.calendarWeekday - 1
        if let boardID {
            guard visibleBoards.contains(where: { $0.id == boardID }) else { return }
            startupBoardIDsByWeekday[weekdayIndex] = boardID
        } else {
            startupBoardIDsByWeekday.removeValue(forKey: weekdayIndex)
        }
        StartupViewSettings.setBoardIDsByWeekday(startupBoardIDsByWeekday, defaults: accountDefaults)
    }

    /// Reorders a board relative to its neighbors in the switcher. Local-only (no board-order
    /// field is synced), so this just persists locally — no publish needed.
    @discardableResult
    func moveBoard(boardID: String, direction: Int) -> Bool {
        guard snapshot.moveBoard(boardID: boardID, direction: direction) else { return false }
        scheduleSave()
        return true
    }

    func moveBoard(boardID: String, toPositionOf targetBoardID: String) -> Bool {
        guard snapshot.moveBoard(boardID: boardID, toPositionOf: targetBoardID) else { return false }
        scheduleSave()
        return true
    }

    @discardableResult
    func updateBoardRelayURLs(boardID: String, relayURLs: [String]) -> Bool {
        let normalizedRelays = TaskifyRelayURL.normalizedList(relayURLs)
        guard !normalizedRelays.isEmpty,
              snapshot.updateBoardRelayURLs(
                boardID: boardID,
                relayURLs: normalizedRelays
              ),
              let board = snapshot.boards.first(where: { $0.id == boardID }) else {
            return false
        }

        let boardsForSync = snapshot.boardsForSync
        let auxiliaryRelays = sharedInboxRelayURLs
        let inboxPublicKey = identityPublicKey.nilIfEmpty
        let inboxRelays = effectiveNIP17InboxRelayURLs
        let timestamp = nextNostrTimestamp()
        let boardRelayTargets = board.syncRelayURLs
        scheduleSave(immediate: true)
        recordAccountBackupBoardEdit(boardID, fields: [.relays])
        Task { [syncEngine] in
            do {
                try await syncEngine.replaceQueuedRelayTargets(
                    boardLocalID: board.id,
                    relayURLs: boardRelayTargets
                )
                await syncEngine.configure(
                    boards: boardsForSync,
                    auxiliaryRelayURLs: auxiliaryRelays,
                    inboxPublicKey: inboxPublicKey,
                    inboxRelayURLs: inboxRelays
                )
                let boardEvent = try await TaskEventCodec.prepareBoardEvent(
                    board: board,
                    createdAt: timestamp, forOutbox: true
                )
                try await syncEngine.publish(
                    boardEvent,
                    board: board,
                    taskID: "_board"
                )
            } catch {
                await MainActor.run {
                    self.errorMessage = "Taskify saved the relays locally but could not queue the updated board metadata."
                }
            }
        }
        return true
    }

    struct BoardRepublishResult: Equatable, Sendable {
        let taskCount: Int
        let eventCount: Int
        var publishedRecordCount: Int { 1 + taskCount + (eventCount * 2) }
    }

    struct BoardStaleCleanupResult: Equatable, Sendable {
        let staleEventCount: Int
        let scannedEventCount: Int
        let respondingRelayCount: Int
    }

    /// Replays one board from retained history, resetting its in-memory cursor and allowing
    /// already-decoded events to repair the local snapshot.
    func resyncBoardHistory(boardID: String) async throws {
        guard let board = snapshot.boards.first(where: { $0.id == boardID }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        await syncEngine.resyncBoardHistory(board)
    }

    /// Rebuilds one coherent board snapshot and enqueues it as a single outbox batch. The relay
    /// pacer can then deliver it without flooding stricter relays.
    @discardableResult
    func republishBoardSnapshot(boardID: String) async throws -> BoardRepublishResult {
        guard let board = snapshot.boards.first(where: { $0.id == boardID }) else {
            throw CocoaError(.fileNoSuchFile)
        }

        let boardTimestamp = nextNostrTimestamp()
        var refreshedTasks: [TaskItem] = []
        var refreshedEvents: [TaskifyEvent] = []
        var requests: [TaskSyncPublishRequest] = [
            TaskSyncPublishRequest(
                event: try await TaskEventCodec.prepareBoardEvent(board: board, createdAt: boardTimestamp, forOutbox: true),
                board: board,
                taskID: "_board"
            )
        ]

        for current in snapshot.tasks.filter({ $0.boardID == boardID }) {
            var task = current
            let timestamp = nextNostrTimestamp()
            task.nostrUpdatedAt = timestamp
            refreshedTasks.append(task)
            requests.append(TaskSyncPublishRequest(
                event: try await TaskEventCodec.prepareTaskEvent(task: task, board: board, createdAt: timestamp, forOutbox: true),
                board: board,
                taskID: task.id
            ))
        }

        for current in (snapshot.taskifyEvents ?? []).filter({
            $0.boardID == boardID && !$0.isReadOnly
        }) {
            let pair = try await TaskifyCalendarEventCodec.prepareEventPair(
                event: current,
                board: board,
                createdAt: nextNostrTimestamp(),
                forOutbox: true
            )
            refreshedEvents.append(pair.normalizedEvent)
            requests.append(TaskSyncPublishRequest(
                event: pair.canonical,
                board: board,
                taskID: "event:\(current.id):canonical"
            ))
            requests.append(TaskSyncPublishRequest(
                event: pair.view,
                board: board,
                taskID: "event:\(current.id):view"
            ))
        }

        try await syncEngine.queueForPublish(requests, isRepublish: true)
        await syncEngine.flushQueuedPublishes()

        // Apply every refreshed record through one local copy and a single assignment. Each
        // direct write to `snapshot` fires its didSet — a lookup-cache invalidation, a revision
        // bump, and a UI invalidation — so republishing a large board must not write per task.
        var updated = snapshot
        let tasksByID = Dictionary(refreshedTasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in updated.tasks.indices {
            if let refreshed = tasksByID[updated.tasks[index].id],
               updated.tasks[index].boardID == boardID {
                updated.tasks[index] = refreshed
            }
        }
        TaskPublishPlanner.recordQueuedEvents(&updated, events: Self.queuedTaskEvents(requests))
        refreshedEvents.forEach { _ = updated.upsertTaskifyEvent($0) }
        if let index = updated.boards.firstIndex(where: { $0.id == boardID }) {
            updated.boards[index].nostrUpdatedAt = boardTimestamp
        }
        guard updated != snapshot else {
            return BoardRepublishResult(
                taskCount: refreshedTasks.count,
                eventCount: refreshedEvents.count
            )
        }
        snapshot = updated
        scheduleSave()
        scheduleAccountBackupPublish()
        return BoardRepublishResult(
            taskCount: refreshedTasks.count,
            eventCount: refreshedEvents.count
        )
    }

    /// Stops sending this board's queued republish to public relays. It still goes to Taskify's
    /// relays, which every client reads, so other devices keep receiving it.
    func limitQueuedRepublishToFirstPartyRelays(boardID: String) async throws -> Int {
        guard snapshot.boards.contains(where: { $0.id == boardID }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try await syncEngine.limitQueuedRepublishToFirstPartyRelays(boardLocalID: boardID)
    }

    @discardableResult
    func regenerateBoardNostrID(boardID: String) async throws -> String {
        guard let index = snapshot.boards.firstIndex(where: { $0.id == boardID }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let previous = snapshot.boards[index]
        let previousID = previous.effectiveNostrBoardID
        let newID = UUID().uuidString
        snapshot.boards[index].nostrBoardID = newID
        snapshot.boards[index].nostrUpdatedAt = nil
        snapshot.boards[index].accountJoinedAt = nil

        // Imported compound boards can reference a child by its shared ID rather than local ID.
        // Keep those references attached when this board moves to a fresh relay namespace.
        for boardIndex in snapshot.boards.indices where snapshot.boards[boardIndex].kind == .compound {
            snapshot.boards[boardIndex].children = snapshot.boards[boardIndex].children.map {
                $0 == previousID ? newID : $0
            }
        }
        let snapshotToSave = snapshot
        try await store.save(snapshotToSave)
        noteStoreWritten(snapshotToSave)
        mergeAndPersistBoardTombstones([NostrBoardTombstone(
            nostrID: previousID,
            deletedAt: max(Int(Date().timeIntervalSince1970), (previous.accountJoinedAt ?? 0) + 1)
        )])
        reconfigureSync()
        scheduleAccountBackupPublish()
        _ = try await republishBoardSnapshot(boardID: boardID)
        snapshot.boards
            .filter { $0.kind == .compound && $0.children.contains(newID) }
            .forEach(publishBoard)
        return newID
    }

    func cleanStaleBoardEvents(boardID: String) async throws -> BoardStaleCleanupResult {
        guard let board = snapshot.boards.first(where: { $0.id == boardID }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let author = try BoardCrypto.signingPublicKey(
            for: board.effectiveNostrBoardID
        ).hexString
        let boardTag = BoardCrypto.boardTag(for: board.effectiveNostrBoardID)
        let relayResults = await withTaskGroup(of: (Bool, [NostrEvent]).self) { group in
            for relayURL in board.syncRelayURLs {
                group.addTask {
                    do {
                        return (true, try await NostrRelayHistoryFetcher.authoredBoardEvents(
                            relayURL: relayURL,
                            kinds: [TaskEventCodec.taskEventKind],
                            authorPublicKey: author,
                            boardTag: boardTag
                        ))
                    } catch {
                        return (false, [])
                    }
                }
            }
            var values: [(Bool, [NostrEvent])] = []
            for await result in group { values.append(result) }
            return values
        }
        let respondingRelayCount = relayResults.filter { $0.0 }.count
        guard respondingRelayCount > 0 else { throw URLError(.cannotConnectToHost) }

        let allEvents = relayResults.flatMap { $0.1 }
        // The same event normally comes back from several relays.
        let uniqueEvents = Array(Dictionary(allEvents.map {
            ($0.id, $0)
        }, uniquingKeysWith: { first, _ in first }).values)
        let staleIDs = TaskEventCodec.staleReplaceableEventIDs(
            uniqueEvents,
            expectedAuthor: author
        )
        if !staleIDs.isEmpty {
            var requests: [TaskSyncPublishRequest] = []
            for start in stride(from: 0, to: staleIDs.count, by: 50) {
                let end = min(start + 50, staleIDs.count)
                requests.append(TaskSyncPublishRequest(
                    event: try await TaskEventCodec.prepareEventDeletionRequest(
                        eventIDs: Array(staleIDs[start..<end]),
                        board: board,
                        createdAt: nextNostrTimestamp(),
                        forOutbox: true
                    ),
                    board: board,
                    taskID: "cleanup:\(start / 50)"
                ))
            }
            try await syncEngine.queueForPublish(requests)
            await syncEngine.flushQueuedPublishes()
        }
        return BoardStaleCleanupResult(
            staleEventCount: staleIDs.count,
            scannedEventCount: uniqueEvents.count,
            respondingRelayCount: respondingRelayCount
        )
    }

    @discardableResult
    func archiveBoard(boardID: String) -> Bool {
        guard snapshot.archiveBoard(boardID: boardID) else { return false }
        sanitizeStartupBoardPreferences()
        scheduleSave(immediate: true)
        reconfigureSync()
        recordAccountBackupBoardEdit(boardID, fields: [.visibility])
        return true
    }

    @discardableResult
    func unarchiveBoard(boardID: String) -> Bool {
        guard snapshot.unarchiveBoard(boardID: boardID) else { return false }
        scheduleSave(immediate: true)
        reconfigureSync()
        recordAccountBackupBoardEdit(boardID, fields: [.visibility])
        return true
    }

    private var accountBackupTombstoneAccountID: String {
        let activeID = cachedIdentity?.publicKeyHex ?? identityPublicKey
        if !activeID.isEmpty { return activeID.lowercased() }
        return expectedAccountID?.lowercased() ?? ""
    }

    private func localBoardTombstones() -> [NostrBoardTombstone] {
        let accountID = accountBackupTombstoneAccountID
        guard !accountID.isEmpty else { return [] }
        return NostrBoardTombstone.merged(
            (accountBackupBoardTombstonesByAccount[accountID] ?? [:]).map {
                NostrBoardTombstone(nostrID: $0.key, deletedAt: $0.value)
            }
        )
    }

    private func mergeAndPersistBoardTombstones(_ incoming: [NostrBoardTombstone]) {
        let accountID = accountBackupTombstoneAccountID
        guard !accountID.isEmpty else { return }
        let existing = (accountBackupBoardTombstonesByAccount[accountID] ?? [:]).map {
            NostrBoardTombstone(nostrID: $0.key, deletedAt: $0.value)
        }
        let merged = NostrBoardTombstone.merged(existing, incoming)
        accountBackupBoardTombstonesByAccount[accountID] = Dictionary(
            uniqueKeysWithValues: merged.map { ($0.nostrID, $0.deletedAt) }
        )
        guard let data = try? JSONEncoder().encode(accountBackupBoardTombstonesByAccount) else { return }
        accountDefaults.set(data, forKey: Self.accountBackupBoardTombstonesDefaultsKey)
    }

    @discardableResult
    func deleteBoard(boardID: String) -> Bool {
        let deletedBoard = snapshot.boards.first { $0.id == boardID }
        guard let result = snapshot.deleteBoard(boardID: boardID) else { return false }
        if snapshot.boards.contains(where: { $0.id == boardID }) {
            recordAccountBackupBoardEdit(boardID, fields: [.visibility])
        } else if let deletedBoard, deletedBoard.kind != .bible {
            mergeAndPersistBoardTombstones([
                NostrBoardTombstone(
                    nostrID: deletedBoard.effectiveNostrBoardID,
                    deletedAt: max(Int(Date().timeIntervalSince1970), (deletedBoard.accountJoinedAt ?? 0) + 1)
                ),
            ])
        }
        sanitizeStartupBoardPreferences()
        let updatedCompoundBoards = result.updatedCompoundBoardIDs.compactMap { boardID in
            snapshot.boards.first { $0.id == boardID }
        }
        scheduleSave(immediate: true)
        reconfigureSync()
        scheduleAccountBackupPublish()
        updatedCompoundBoards.forEach(publishBoard)
        if !result.deletedTaskIDs.isEmpty {
            refreshNotifications(requestPermission: false)
        }
        return true
    }

    @discardableResult
    func setCompoundChild(boardID: String, childBoardID: String, included: Bool) -> Bool {
        guard snapshot.setCompoundChild(
            boardID: boardID,
            childBoardID: childBoardID,
            included: included
        ), let board = snapshot.boards.first(where: { $0.id == boardID }) else { return false }
        scheduleSave()
        reconfigureSync()
        publishBoard(board)
        return true
    }

    @discardableResult
    func moveCompoundChild(boardID: String, childBoardID: String, direction: Int) -> Bool {
        guard snapshot.moveCompoundChild(
            boardID: boardID,
            childBoardID: childBoardID,
            direction: direction
        ), let board = snapshot.boards.first(where: { $0.id == boardID }) else { return false }
        scheduleSave()
        publishBoard(board)
        return true
    }

    @discardableResult
    func setCompoundHideChildBoardNames(boardID: String, hidden: Bool) -> Bool {
        guard snapshot.setCompoundHideChildBoardNames(boardID: boardID, hidden: hidden),
              let board = snapshot.boards.first(where: { $0.id == boardID }) else { return false }
        scheduleSave()
        publishBoard(board)
        return true
    }

    @discardableResult
    func setBoardIndexCardEnabled(boardID: String, enabled: Bool) -> Bool {
        guard snapshot.setBoardIndexCardEnabled(boardID: boardID, enabled: enabled),
              let board = snapshot.boards.first(where: { $0.id == boardID }) else { return false }
        scheduleSave()
        publishBoard(board)
        return true
    }

    @discardableResult
    func setBoardClearCompletedEnabled(boardID: String, enabled: Bool) -> Bool {
        guard snapshot.setBoardClearCompletedEnabled(boardID: boardID, enabled: enabled),
              let board = snapshot.boards.first(where: { $0.id == boardID }) else { return false }
        scheduleSave(immediate: true)
        recordAccountBackupBoardEdit(boardID, fields: [.clearCompleted])
        publishBoard(board)
        return true
    }

    @discardableResult
    func addListColumn(name: String) -> Bool {
        guard let board = selectedBoard,
              snapshot.addListColumn(boardID: board.id, name: name) != nil,
              let updatedBoard = snapshot.boards.first(where: { $0.id == board.id }) else {
            return false
        }
        scheduleSave()
        publishBoard(updatedBoard)
        return true
    }

    @discardableResult
    func renameListColumn(columnID: String, name: String) -> Bool {
        guard let board = selectedBoard,
              snapshot.renameListColumn(boardID: board.id, columnID: columnID, name: name),
              let updatedBoard = snapshot.boards.first(where: { $0.id == board.id }) else {
            return false
        }
        scheduleSave()
        publishBoard(updatedBoard)
        return true
    }

    @discardableResult
    func moveListColumn(columnID: String, direction: Int) -> Bool {
        guard let board = selectedBoard, board.kind == .list else { return false }
        var orderedIDs = board.columns
            .sorted {
                if $0.order != $1.order { return $0.order < $1.order }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            .map(\.id)
        guard let currentIndex = orderedIDs.firstIndex(of: columnID) else { return false }
        let destinationIndex = currentIndex + direction
        guard orderedIDs.indices.contains(destinationIndex) else { return false }
        orderedIDs.swapAt(currentIndex, destinationIndex)
        guard snapshot.reorderListColumns(boardID: board.id, orderedColumnIDs: orderedIDs),
              let updatedBoard = snapshot.boards.first(where: { $0.id == board.id }) else {
            return false
        }
        scheduleSave()
        publishBoard(updatedBoard)
        return true
    }

    @discardableResult
    func removeListColumn(columnID: String, moveTasksTo destinationColumnID: String?) -> Bool {
        guard let board = selectedBoard, board.kind == .list else { return false }
        let strategy: ListColumnRemovalStrategy = destinationColumnID.map {
            .moveTasks(toColumnID: $0)
        } ?? .deleteTasks
        guard let result = snapshot.removeListColumn(
            boardID: board.id,
            columnID: columnID,
            strategy: strategy,
            editorPublicKey: identityPublicKey.nilIfEmpty
        ), let updatedBoard = snapshot.boards.first(where: { $0.id == board.id }) else {
            errorMessage = "A list board must keep at least one list."
            return false
        }

        scheduleSave()
        publishBoard(updatedBoard)
        synchronizeTasks(result.movedTaskIDs, deletionTaskIDs: result.deletedTaskIDs)
        synchronizeTaskifyEvents(result.movedEventIDs + result.deletedEventIDs)
        if !result.deletedTaskIDs.isEmpty || !result.deletedEventIDs.isEmpty {
            refreshNotifications(requestPermission: false)
        }
        return true
    }

    @discardableResult
    func joinWeekBoard(boardID: String, name: String) -> Bool {
        joinAccountBoard(boardID: boardID, name: name, relayURLs: [])
    }

    @discardableResult
    func joinSharedBoard(shareText: String, name: String) -> Bool {
        guard let share = BoardShareContract.decode(shareText) else {
            errorMessage = "Paste a valid Taskify board share or board ID."
            return false
        }
        let customName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = customName.isEmpty ? (share.boardName ?? "Shared Board") : customName
        return joinAccountBoard(boardID: share.boardID, name: resolvedName, relayURLs: share.relayURLs)
    }

    private func joinAccountBoard(boardID: String, name: String, relayURLs: [String]) -> Bool {
        let boardID = boardID.trimmingCharacters(in: .whitespacesAndNewlines)
        let hints = TaskifyRelayURL.normalizedList(relayURLs)
        let storedRelays = snapshot.boards.first { $0.effectiveNostrBoardID == boardID }?.relayURLs
        let lastDeletedAt = localBoardTombstones().first { $0.nostrID == boardID.lowercased() }?.deletedAt
        guard let board = snapshot.joinWeekBoard(
            nostrBoardID: boardID,
            name: name,
            relayURLs: hints.isEmpty ? (storedRelays ?? appRelays) : hints,
            lastDeletedAt: lastDeletedAt
        ) else { return false }
        markBoardAsShared(boardID: board.effectiveNostrBoardID)
        scheduleSave(immediate: true)
        reconfigureSync()
        recordAccountBackupBoardEdit(board.id, fields: [.visibility, .relays])
        return true
    }

    func createTemplateShare(for boardID: String) async throws -> BoardTemplateShareResult {
        guard let sourceBoard = board(withID: boardID) else {
            throw BoardTemplateShareError.boardUnavailable
        }
        guard sourceBoard.kind == .week || sourceBoard.kind == .list else {
            throw BoardTemplateShareError.unsupportedBoard
        }

        let templateBoard = sourceBoard.templateSnapshot()
        // Every template record has a distinct addressable-event coordinate,
        // so a shared snapshot can use one current timestamp without pushing a
        // large board's later tasks artificially into the future.
        let templateCreatedAt = nextNostrTimestamp()
        // The temporary template board is not in the account's sync configuration.
        // Prepare its proof of work while its signing key is in scope.
        let boardEvent = try await TaskEventCodec.prepareBoardEvent(
            board: templateBoard,
            createdAt: templateCreatedAt
        )
        var publishRequests = [
            TaskSyncPublishRequest(
                event: boardEvent,
                board: templateBoard,
                taskID: "_board"
            )
        ]

        let boardTasks = snapshot.tasks.filter {
            $0.boardID == sourceBoard.id && !$0.isDeleted
        }
        var queuedTaskCount = 0
        var failedTaskCount = 0

        for task in boardTasks {
            do {
                let event = try await TaskEventCodec.prepareTaskEvent(
                    task: task,
                    board: templateBoard,
                    createdAt: templateCreatedAt
                )
                publishRequests.append(TaskSyncPublishRequest(
                    event: event,
                    board: templateBoard,
                    taskID: task.id
                ))
                queuedTaskCount += 1
            } catch {
                failedTaskCount += 1
            }
        }

        var queuedEventCount = 0
        var failedEventCount = 0
        let boardEvents = (snapshot.taskifyEvents ?? []).filter {
            $0.boardID == sourceBoard.id && !$0.isReadOnly && !$0.isDeleted
        }
        for event in boardEvents {
            do {
                guard let templateEvent = TaskifyEventTemplateSnapshot.make(
                    event: event,
                    sourceBoard: sourceBoard,
                    templateBoard: templateBoard
                ) else {
                    failedEventCount += 1
                    continue
                }
                let pair = try await TaskifyCalendarEventCodec.prepareEventPair(
                    event: templateEvent,
                    board: templateBoard,
                    createdAt: templateCreatedAt
                )
                publishRequests.append(TaskSyncPublishRequest(
                    event: pair.canonical,
                    board: templateBoard,
                    taskID: "event:\(event.id):canonical"
                ))
                publishRequests.append(TaskSyncPublishRequest(
                    event: pair.view,
                    board: templateBoard,
                    taskID: "event:\(event.id):view"
                ))
                queuedEventCount += 1
            } catch {
                failedEventCount += 1
            }
        }

        try await syncEngine.queueForPublish(publishRequests)
        Task { [syncEngine] in
            await syncEngine.flushQueuedPublishes()
        }

        return BoardTemplateShareResult(
            board: templateBoard,
            queuedTaskCount: queuedTaskCount,
            failedTaskCount: failedTaskCount,
            queuedEventCount: queuedEventCount,
            failedEventCount: failedEventCount
        )
    }

    /// The current identity's nsec, for the onboarding "create new login" backup step. Only
    /// meant to be read from that one deliberate, user-initiated screen — everywhere else in the
    /// app only exposes the public npub.
    func currentIdentityNsec() -> String? {
        guard let identity = try? activeIdentity(), !identity.nsec.isEmpty else { return nil }
        return identity.nsec
    }

    /// Ongoing Watch snapshots carry task display data only. Chat display state lives in the
    /// Watch's own cache; WatchConnectivity chat traffic is limited to read badges plus the
    /// on-demand chat directory request, so a full chat projection is built only for the
    /// provisioning payload and the directory reply.
    func watchSnapshot(now: Date = Date()) -> TaskifyWatchSnapshot {
        let taskSnapshot = snapshot.watchData(now: now, calendar: weekCalendar)
#if os(iOS)
        let accent = TaskifyTheme.watchAccent
#else
        let accent: TaskifyWatchAccent? = nil
#endif
        return TaskifyWatchSnapshot(
            schemaVersion: taskSnapshot.schemaVersion,
            tasks: taskSnapshot.tasks,
            boards: taskSnapshot.boards,
            selectedBoardID: taskSnapshot.selectedBoardID,
            generatedAt: taskSnapshot.generatedAt,
            acknowledgedCommandIDs: taskSnapshot.acknowledgedCommandIDs,
            accent: accent,
            accountPublicKey: identityPublicKey.isEmpty ? nil : identityPublicKey,
            tasksTruncated: taskSnapshot.tasksTruncated
        )
    }

    var watchDataCalendar: Calendar { weekCalendar }

    /// Projects the same active thread set shown by the iPhone Chat tab without copying message
    /// history or attachment secrets into WatchConnectivity. The short latest preview is local
    /// paired-device UI metadata and is persisted under complete file protection on Watch.
    func watchChatProjection(now: Date = Date()) -> TaskifyWatchChatProjection {
        let identity = identityPublicKey.lowercased()
        let discoveryRelays = TaskifyRelayURL.normalizedList(
            appRelays + snapshot.boards.flatMap(\.syncRelayURLs)
        )
        let watchFileServer = TaskifyMediaServerSettings.configuredEntry(defaults: accountDefaults)
        guard identity.count == 64 else {
            return TaskifyWatchChatProjection(
                threads: [],
                contacts: [],
                discoveryRelayURLs: discoveryRelays,
                pushRelayHTTPSURL: URL(string: dmPushServerURL),
                pushRelayWSSURL: dmPushRelayURL,
                fileServerURL: watchFileServer.url,
                fileServerType: watchFileServer.type.rawValue,
                generatedAt: now
            )
        }
        let summaries = directMessageThreads.compactMap { thread -> TaskifyWatchChatThreadSummary? in
            let conversationID = thread.peerPublicKey.lowercased()
            // The Watch NIP-17 sender intentionally requires another recipient. Keep the phone's
            // self-chat out of a list whose composer would otherwise promise an unsupported send.
            guard conversationID != identity else { return nil }
            let group = groupConversation(id: conversationID)
            let contact = group == nil ? nostrContact(publicKey: conversationID) : nil
            let members = group?.memberPublicKeys ?? [identity, conversationID]
            let watchGroup = group.flatMap {
                TaskifyWatchGroupConversation(
                    name: $0.name,
                    memberPublicKeys: $0.memberPublicKeys,
                    createdAt: $0.createdAt,
                    nameUpdatedAt: $0.nameUpdatedAt,
                    isMuted: isDirectMessageGroupMuted($0.groupID)
                )
            }
            let preview: String
            if let message = thread.latestMessage {
                preview = message.displayContent
            } else if thread.latestSharedTask != nil {
                preview = "Shared task — open on iPhone"
            } else if thread.latestSharedContact != nil {
                preview = "Shared contact — open on iPhone"
            } else if thread.latestCalendarInvite != nil {
                preview = "Calendar invitation — open on iPhone"
            } else if thread.latestSharedBoard != nil {
                preview = "Shared board — open on iPhone"
            } else {
                preview = "Start a message"
            }
            return TaskifyWatchChatThreadSummary(
                conversationID: conversationID,
                memberPublicKeys: members,
                displayName: group?.displayName ?? contact?.displayName ?? "Unknown sender",
                latestPreview: preview,
                latestActivityAt: max(thread.latestActivityTimestamp, group?.createdAt ?? 0),
                readThrough: snapshot.directMessageReadAt?[conversationID],
                unreadCount: thread.unreadCount,
                isRequest: group == nil && contact == nil,
                avatarURL: contact?.pictureURL,
                group: watchGroup
            )
        }
        // A conversation recreated inside the tombstone window is live again; its tombstone must
        // not keep deleting the Watch's copy of the new thread.
        let activeConversationIDs = Set(directMessageThreads.map { $0.peerPublicKey.lowercased() })
        let deletedConversations = (snapshot.directMessageDeletedThreadAt ?? [:])
            .filter { !activeConversationIDs.contains($0.key) }
        return TaskifyWatchChatProjection(
            threads: summaries,
            accountPublicKey: identity,
            contacts: watchContacts(discoveryRelays: discoveryRelays),
            discoveryRelayURLs: discoveryRelays,
            pushRelayHTTPSURL: URL(string: dmPushServerURL),
            pushRelayWSSURL: dmPushRelayURL,
            fileServerURL: watchFileServer.url,
            fileServerType: watchFileServer.type.rawValue,
            deletedConversationIDs: deletedConversations.keys.sorted(),
            blockedPublicKeys: snapshot.directMessageBlockedPeers,
            generatedAt: now
        )
    }

    private func watchContacts(
        discoveryRelays: [String],
        limit: Int = 500
    ) -> [TaskifyWatchContact] {
        var contactsByPublicKey: [String: TaskifyWatchContact] = [:]
        for contact in snapshot.contactDirectory {
            let publicKey = contact.publicKey.lowercased()
            guard publicKey.count == 64, publicKey.allSatisfy(\.isHexDigit) else { continue }
            contactsByPublicKey[publicKey] = TaskifyWatchContact(
                publicKey: publicKey,
                npub: contact.npub,
                displayName: contact.displayName,
                avatarURL: contact.pictureURL,
                discoveryRelayURLs: TaskifyRelayURL.normalizedList(
                    contact.relayURLs + discoveryRelays
                )
            )
        }
        return Array(contactsByPublicKey.values.sorted {
            let comparison = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
            return comparison == .orderedSame
                ? $0.publicKey < $1.publicKey
                : comparison == .orderedAscending
        }.prefix(max(0, limit)))
    }

    /// Called only after the user confirms Watch provisioning in Settings. The raw key remains
    /// binary (never converted to an nsec string) and is immediately handed to the encrypted,
    /// reachable-only WatchConnectivity message path.
    func watchProvisioningPayload() throws -> TaskifyWatchProvisioningPayload {
        let identity = try activeIdentity()
        let discoveryRelays = TaskifyRelayURL.normalizedList(
            appRelays + snapshot.boards.flatMap(\.syncRelayURLs)
        )
        let watchContacts = watchContacts(discoveryRelays: discoveryRelays)
        let accountPreference = nip17InboxRelayURLs.isEmpty
            ? nil
            : try? NIP17InboxRelayPreference.event(
                identity: identity,
                relayURLs: nip17InboxRelayURLs
            )
        let watchAccountPreference = accountPreference.flatMap {
            try? JSONDecoder().decode(
                TaskifyWatchNostrEvent.self,
                from: JSONEncoder().encode($0)
            )
        }
        let watchFileServer = TaskifyMediaServerSettings.configuredEntry(defaults: accountDefaults)
        let chatContext = TaskifyWatchChatProvisioningContext(
            contacts: watchContacts,
            threadSummaries: watchChatProjection().threads,
            discoveryRelayURLs: discoveryRelays,
            accountInboxPreferenceEvent: watchAccountPreference,
            pushRelayHTTPSURL: URL(string: dmPushServerURL)
                ?? URL(string: "https://push.solife.me")!,
            pushRelayWSSURL: dmPushRelayURL,
            fileServerURL: watchFileServer.url,
            fileServerType: watchFileServer.type.rawValue
        )
        return try TaskifyWatchProvisioningPayload(
            privateKey: identity.privateKey,
            publicKeyHex: identity.publicKeyHex,
            publicKeyNpub: identity.npub,
            relayURLs: discoveryRelays,
            snapshot: watchSnapshot(),
            chatContext: chatContext
        )
    }

    func completeFirstRunOnboarding() {
        OnboardingSettings.setCompleted(true)
        showsFirstRunOnboarding = false
    }

#if os(iOS)
    func startNewIdentityFromOnboarding() throws {
        if cachedIdentity == nil {
            let identity = try identityStore.loadOrCreate()
            applyIdentity(identity)
        }
        KeyBackupSettings.markCreatedHere()
        completeFirstRunOnboarding()
    }

    func refreshICloudKeyRecoveryStatus() {
        hasICloudKeyRecoveryCopy = !identityNpub.isEmpty
            && (try? identityStore.iCloudRecoveryIdentity(npub: identityNpub)) != nil
    }

    func enableICloudKeyRecovery() throws {
        try identityStore.saveICloudRecoveryIdentity(activeIdentity())
        hasICloudKeyRecoveryCopy = true
    }

    func removeICloudKeyRecovery() throws {
        let identity = try activeIdentity()
        try identityStore.removeICloudRecoveryIdentity(npub: identity.npub)
        hasICloudKeyRecoveryCopy = false
    }

    func iCloudKeyRecoveryAccounts() throws -> [String] {
        try identityStore.iCloudRecoveryAccounts()
    }

    func restoreIdentityFromICloud(npub: String) throws {
        guard let identity = try identityStore.iCloudRecoveryIdentity(npub: npub) else {
            throw ICloudKeyRecoveryError.missingBackup
        }
        if identityPublicKey != identity.publicKeyHex {
            try adoptImportedIdentity(identity)
        }
        hasICloudKeyRecoveryCopy = true
    }
#endif

    /// Returns the raw nsec for export. Callers are responsible for gating this behind device
    /// authentication before displaying or copying it — the model performs no auth of its own,
    /// leaving Face ID/passcode to the view layer.
    func exportIdentityNsec() throws -> String {
        return try activeIdentity().nsec
    }

    @discardableResult
    func importIdentity(_ value: String) -> Bool {
        do {
            let imported = try NostrIdentity(importedValue: value)
            try adoptImportedIdentity(imported)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func adoptImportedIdentity(_ imported: NostrIdentity) throws {
        // Persist successfully before clearing any state for the current account.
        try identityStore.save(imported)
        ShareTransferStore.clearAccount()
#if os(iOS)
        TaskifyShareIdentity.clear()
        TaskifyShareSuggestions.clear()
#endif
        for job in ShareTransferStore.all() {
#if os(iOS)
            TaskifyShareUploadSession.cancel(job)
#endif
            ShareTransferStore.remove(job.id)
        }
        applyIdentity(imported)
        accountBackupSearchTask?.cancel()
        accountBackupPublishTask?.cancel()
        relayDependentRefreshTask?.cancel()
        relayDependentRefreshTask = nil
        contactRefreshTask?.cancel()
        contactRefreshTask = nil
        contactPublishTask?.cancel()
        contactPublishTask = nil
        pendingContactUpserts.removeAll()
        pendingContactDeletions.removeAll()
        commandPermissionReceiptInbox = BotCommandPermissionReceiptInbox()
        appStateFetchTask?.cancel()
        appStateFetchTask = nil
        accountBackupBaseline = nil
        accountSyncSettled = false
        lastQueuedAccountBackup = nil
        lastAccountBackupCheckAt = nil
        accountBackupPublishPending = false
        nip17InboxRelayURLs = []
        snapshot.sharedInboxItems = nil
        snapshot.sharedContactInboxItems = nil
        snapshot.sharedBoardInboxItems = nil
        snapshot.sharedCalendarInviteItems = nil
        snapshot.taskifyEvents = nil
        snapshot.sharedTaskRecipients = nil
        snapshot.contacts = nil
        snapshot.contactsListUpdatedAt = nil
        snapshot.contactsListExtraTags = nil
        snapshot.directMessages = nil
        snapshot.directMessageReadAt = nil
        snapshot.directMessageReactions = nil
        snapshot.nostrGroupConversations = nil
        snapshot.directMessageArchivedAt = nil
        snapshot.directMessageDeletedEventIDs = nil
        snapshot.directMessageBlockedPeers = nil
        snapshot.directMessageMutedGroups = nil
        snapshot.directMessageLeftGroups = nil
        contactSyncStatus = "Preparing private contact sync"
        isRefreshingContacts = false
        lastContactRefreshAt = nil
        contactMutationGeneration &+= 1
        lastAppStateFetchAt = nil
        scheduleSave()
        Task { [syncEngine] in
            try? await syncEngine.discardQueuedPublishes(
                outboxScope: Self.accountBackupOutboxScope
            )
            try? await syncEngine.discardQueuedPublishes(
                outboxScope: Self.sharedInboxOutboxScope
            )
            try? await syncEngine.discardQueuedPublishes(
                outboxScope: Self.contactsOutboxScope
            )
            try? await syncEngine.discardQueuedPublishes(
                outboxScope: Self.directMessagesOutboxScope
            )
        }
        reconfigureSync()
        refreshAccountSync(identity: imported)
    }

    /// Manual "Sync now" entry point from Settings — loads the identity if it isn't already
    /// cached, then runs the same silent check/merge as the automatic background triggers.
    func checkAccountSyncNow() {
        if let cachedIdentity {
            refreshAccountSync(identity: cachedIdentity)
            return
        }
        do {
            guard let identity = try? activeIdentity() else {
                accountBackupMessage = "Import a Nostr identity before checking account sync."
                return
            }
            refreshAccountSync(identity: identity)
        } catch {
            accountBackupMessage = error.localizedDescription
        }
    }

    /// Throttled automatic entry point for the app-active and background-refresh triggers — an
    /// account-sync check is a relay round trip, so this avoids re-running it on every brief
    /// foreground return.
    func refreshAccountSyncIfNeeded() {
        guard !isLoading, !isCheckingAccountBackup, let identity = cachedIdentity else { return }
        guard lastAccountBackupCheckAt.map({ Date().timeIntervalSince($0) > 300 }) ?? true else {
            refreshAccountDependentData(reloadRelayScopedState: false)
            return
        }
        refreshAccountSync(identity: identity)
    }

    /// Finds the latest encrypted account-sync event for this identity and merges it in
    /// immediately — no review step. This is meant to be an ongoing background sync between
    /// every client (native or PWA) sharing this account's nsec, not a one-time restore, so a
    /// found payload is always applied silently.
    private func refreshAccountSync(identity: NostrIdentity) {
        accountBackupSearchTask?.cancel()
        isCheckingAccountBackup = true
        lastAccountBackupCheckAt = Date()
        accountBackupMessage = "Checking your linked devices for updates…"
        let relays = accountBackupLookupRelays
        accountBackupSearchTask = Task { [weak self] in
            let candidates = await NostrAccountBackupFinder.findCandidates(
                publicKey: identity.publicKeyHex,
                relayURLs: relays,
                fetcher: syncEngine
            )
            guard !Task.isCancelled, let self else { return }
            let backup = await Self.decodeLatestAccountBackup(candidates, identity: identity)
            guard !Task.isCancelled, self.acceptsAccountActivity(identity.publicKeyHex) else { return }
            isCheckingAccountBackup = false
            let wasSettled = accountSyncSettled
            accountSyncSettled = true
            if let backup {
                applyAccountSyncPayload(backup.payload, event: backup.event)
            } else if accountBackupBaseline == nil {
                accountBackupMessage = candidates.isEmpty
                    ? "No linked device found on your configured relays yet."
                    : "A sync update was found, but it could not be decrypted with this identity."
            }
            if accountBackupPublishPending || accountBackupLocalEdits.hasPendingEdits {
                scheduleAccountBackupPublish(
                    immediate: accountBackupLocalEdits.previousAppRelays != nil,
                    replacePending: false
                )
            }
            // Work deferred while settings were unknown (Scripture Memory's board, where
            // fasting reminders live) can run now.
            if !wasSettled {
                reconcileScriptureMemory()
                reconcileFastingReminders()
            }
            // The backup may have supplied the account's real app relays. Only now are the
            // contact list, Bible/unread state and private inbox preferences safe to resolve.
            refreshAccountDependentData(reloadRelayScopedState: true)
        }
    }

    /// Contacts, app state and NIP-17 inbox discovery all live on the account's relay set. The
    /// encrypted backup carries that set to a fresh device, so do not mark a lookup against the
    /// device defaults as complete before the backup has had a chance to hydrate them.
    private func refreshAccountDependentData(reloadRelayScopedState: Bool) {
        guard !isLoading, let identity = cachedIdentity else { return }
        relayDependentRefreshTask?.cancel()
        relayDependentRefreshTask = Task { [weak self] in
            guard let self else { return }
            if reloadRelayScopedState {
                self.restartContactsAfterRelayChange()
                self.restartAppStateSyncAfterRelayChange()
            } else {
                self.refreshContactsIfNeeded()
                self.refreshAppStateSyncIfNeeded()
            }
            self.loadOwnProfileIfNeeded()
            if self.nip17InboxRelayURLs.isEmpty {
                await self.ensureNIP17InboxRelayPreference()
            }
            guard !Task.isCancelled, self.identityPublicKey == identity.publicKeyHex else { return }
            self.reconfigureSync()
            self.relayDependentRefreshTask = nil
        }
    }

    private func applyAccountSyncPayload(_ payload: NostrAppBackupPayload, event: NostrEvent) {
        guard accountBackupLocalEdits.accepts(eventID: event.id, createdAt: event.createdAt) else { return }
        let isNewEvent = event.id != accountBackupLocalEdits.lastEventID || accountBackupBaseline == nil
        if let queued = lastQueuedAccountBackup, event.createdAt > queued.timestamp {
            lastQueuedAccountBackup = nil
        }
        accountBackupBaseline = payload
        let previousEdits = accountBackupLocalEdits
        accountBackupLocalEdits.observe(
            payload, eventID: event.id, createdAt: event.createdAt, localRelays: appRelays,
            localSettings: accountBackupSettingValues(in: payload), localBoards: snapshot.boards
        )
        if accountBackupLocalEdits != previousEdits { persistAccountBackupLocalEdits() }
        guard isNewEvent else { return }
        Task { [store] in try? await store.cacheAccountBackupEvent(event) }
        if accountBackupLocalEdits.previousAppRelays == nil {
            applyAppRelays(payload.resolvedAccountRelayURLs(fallback: appRelays), fromSync: true)
        }
        mergeAndPersistBoardTombstones(payload.boardTombstones)
        var incoming = accountBackupLocalEdits.protectingLocalEdits(in: payload)
        incoming.timestamp = event.createdAt
        incoming.boardTombstones = localBoardTombstones()
        PhysicalChecklistJobStore.merge(payload.printJobs, defaults: accountDefaults)
        var updated = snapshot
        let result = updated.mergePWAAccountBackup(incoming)
        if updated != snapshot {
            let tasksRemoved = updated.tasks.count != snapshot.tasks.count
                || (updated.taskifyEvents?.count ?? 0) != (snapshot.taskifyEvents?.count ?? 0)
            snapshot = updated
            sanitizeStartupBoardPreferences()
            scheduleSave()
            if tasksRemoved { refreshNotifications(requestPermission: false) }
        }
        // Settings can refer to a board this very backup imported.
        applySyncedSettings(from: incoming)
        let imported = result.importedBoardCount
        accountBackupMessage = imported > 0
            ? "Synced \(imported) new board\(imported == 1 ? "" : "s") from your other device."
            : "Account sync is up to date."
        reconfigureSync()
        let projected = projectedAccountBackup(from: payload, timestamp: payload.timestamp)
        accountBackupPublishPending = projected != payload
    }

    private func loadInitialIdentity() throws -> NostrIdentity? {
#if DEBUG && os(iOS)
        if ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_ACCOUNT_SYNC"] == "1" {
            showsFirstRunOnboarding = false
            return try NostrIdentity(privateKey: Data(repeating: 7, count: 32))
        }
#endif
        let existingIdentity = try identityStore.load()
        OnboardingSettings.determineEligibilityIfNeeded(hadExistingIdentity: existingIdentity != nil)
        showsFirstRunOnboarding = !OnboardingSettings.completed
        if let existingIdentity { return existingIdentity }
#if os(iOS)
        // A new install can restore a key before it needs a local identity.
        if showsFirstRunOnboarding { return nil }
#endif
        return try identityStore.loadOrCreate()
    }

    private func load() async {
        defer { isLoading = storeLoadFailed }
        // Brings Spotlight up to date with what was loaded (and with earlier installs).
        defer { if !storeLoadFailed { scheduleSearchIndexUpdate() } }
        // Before the first read: if the App Group capability has just been enabled, bring the
        // existing store into the shared container so enabling it doesn't look like data loss.
        // No-ops once migrated, and when the capability isn't in effect.
        TaskifySharedContainer.migrateIfNeeded()
        do {
            if let identity = try loadInitialIdentity() {
                guard expectedAccountID == nil || identity.publicKeyHex == expectedAccountID else {
                    throw AppModelAccountError.identityChanged
                }
                applyIdentity(identity)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        do {
            let loadResult = try await store.loadForApp()
            var loadedSnapshot = loadResult.snapshot
            let repairedGroupBoardShares = loadedSnapshot.routeLegacyGroupBoardShares()
            let recoveredJoinDates = loadedSnapshot.restoreSharedBoardJoinDates()
            snapshot = loadedSnapshot
            persistedTasks = loadResult.snapshot.tasks
            Task { [store] in try? await store.removeUnusedAttachments() }
            let retentionPruneChanged: Bool
            if let cutoff = chatMessageRetention.cutoffTimestamp() {
                retentionPruneChanged = snapshot.pruneDirectMessageHistory(olderThan: cutoff).changed
            } else {
                retentionPruneChanged = false
            }
            if loadResult.wasRepaired || retentionPruneChanged || repairedGroupBoardShares || recoveredJoinDates {
                do {
                    try await store.save(snapshot)
                    noteStoreWritten(snapshot)
                } catch {
                    errorMessage = "Taskify repaired your local data but could not save the repair."
                }
            }
        } catch {
            storeLoadFailed = true
            return
        }
#if DEBUG
        let fixtureApplied = applyFreshStoreForUITestIfRequested()
            || applyChatUITestFixtureIfRequested()
            || applyBoardUITestFixtureIfRequested()
            || applyPerformanceUITestFixtureIfRequested()
        if fixtureApplied {
            // A UI-test fixture lives only in this process's memory, and the scenePhase-active
            // pass calls reloadIfChangedExternally(), which treats any store file newer than our
            // last write as someone else's update and replaces the snapshot with it — wiping the
            // fixture before the test's first assertion. Persist the fixture and stamp the write
            // so that reload recognises the file as our own.
            try? await store.save(snapshot)
            noteStoreWritten(snapshot)
        }
        prepareSharePhotoUITestDraftIfRequested()
#if os(iOS)
        runPerformanceProbeIfRequested()
#endif
#endif
        // Queue state is local, durable app data, not a network service. Observe it before the
        // first frame even when relay startup is deliberately deferred (or disabled by the Mac
        // UI-test host), and restore an outbox left by the previous process immediately.
        startSyncListenerIfNeeded()
        let queuedChangeCount = await syncEngine.pendingPublishCount()
        if pendingSyncChangeCount != queuedChangeCount {
            pendingSyncChangeCount = queuedChangeCount
        }
        if queuedChangeCount > 0 {
            await refreshPendingPublishRecords()
        }
        applyStartupBoardPreference()
        let pendingExternalBoardIDs = TaskifyExternalBoardMutationStore.pendingIDs()
        let pendingExternalBoards = snapshot.boards.filter { pendingExternalBoardIDs.contains($0.id) }
        for board in pendingExternalBoards {
            publishBoard(board)
        }
        TaskifyExternalBoardMutationStore.removePending(pendingExternalBoards.map(\.id))
        let pendingExternalEventIDs = TaskifyExternalCalendarMutationStore.pendingIDs()
        let availableExternalEventIDs = (snapshot.taskifyEvents ?? [])
            .filter { pendingExternalEventIDs.contains($0.id) }
            .map(\.id)
        if !availableExternalEventIDs.isEmpty {
            synchronizeTaskifyEvents(availableExternalEventIDs)
            TaskifyExternalCalendarMutationStore.removePending(availableExternalEventIDs)
        }
        refreshNotifications(requestPermission: false)
        reconcileFastingReminders()
        reconcileScriptureMemory()
        maintainTaskifyEventRecurrenceWindow()
        prepareInitialBoardViewCache()
        // Relay replay, contact discovery, and account-backup lookup are deliberately started
        // after SwiftUI commits the first populated board frame. Starting them here let their
        // callbacks compete with the user's first scroll even though the loading indicator had
        // already disappeared.
    }

    /// Called by the root view only after the populated interface has committed its first frame.
    /// A short grace period gives the user's first gesture priority; all work remains automatic.
    func initialContentDidAppear(prioritizeChat: Bool = false) {
        guard !isLoading, !didStartDeferredServices else { return }
        didStartDeferredServices = true
#if DEBUG
        // Keep deterministic chat fixtures from being replaced by real account discovery.
        let environment = ProcessInfo.processInfo.environment
        if environment["TASKIFY_UI_TEST_CHAT_FIXTURE"] == "1" {
            if environment["TASKIFY_UI_TEST_CHAT_ARRIVALS_ON_STARTUP"] == "1" {
                Task { [weak self] in
                    guard let self, let peer = self.snapshot.contacts?.first?.publicKey else { return }
                    await self.receiveChatUITestMessagesIfRequested(peer: peer)
                }
            }
            return
        }
#endif
        // On a Chat launch, the first frame is already committed and the inbox is visible.
        if prioritizeChat { startSync() }
        deferredStartupTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            if self.showFullWeekRecurring {
                self.ensureFullWeekTaskRecurrences()
            }
            if !prioritizeChat { self.startSync() }
            self.republishPendingTasks()
            if let identity = self.cachedIdentity {
                self.refreshAccountSync(identity: identity)
            } else {
                self.refreshAccountDependentData(reloadRelayScopedState: true)
            }
        }
    }

    private func ensureFullWeekTaskRecurrences(now: Date = Date()) {
        guard canGenerateSharedTasks else { return }
        var updated = snapshot
        let result = updated.ensureCurrentWeekTaskRecurrences(
            weekStartsOn: weekStart,
            newTaskPosition: newTaskPosition,
            now: now,
            calendar: weekCalendar
        )
        guard updated != snapshot else { return }
        snapshot = updated
        scheduleSave()
        synchronizeTasks(result.updatedIDs + result.created.map(\.id))
        refreshNotifications(requestPermission: false)
    }

    /// Refreshes the current-week recurrence window after a day or week boundary while the app
    /// was suspended. Stable occurrence IDs make this a no-op when the week is already complete.
    func refreshFullWeekRecurrencesIfNeeded(now: Date = Date()) {
        guard showFullWeekRecurring, !isLoading else { return }
        ensureFullWeekTaskRecurrences(now: now)
    }

    /// The current calendar day, updated only by `refreshCalendarDayIfNeeded`. A phone reliably
    /// backgrounds and resumes with a fresh `Date()` of its own accord, so nothing on iOS reads
    /// this; a Mac can sit open and active straight through midnight, so its "today" agenda keys
    /// off this property instead of calling `Date()` directly in its own body, and Mac-specific
    /// code calls the refresh below when the system reports a day or time zone change.
    private(set) var currentCalendarDay = Calendar.current.startOfDay(for: Date())

    func refreshCalendarDayIfNeeded(now: Date = Date()) {
        let startOfToday = Calendar.current.startOfDay(for: now)
        guard startOfToday != currentCalendarDay else { return }
        currentCalendarDay = startOfToday
    }

    private func prepareInitialBoardViewCache(now: Date = Date()) {
        guard startupTab == .boards, let board = selectedBoard else { return }
        let boardIDs: [String]
        switch board.kind {
        case .compound:
            boardIDs = snapshot.compoundChildBoards(for: board.id).map(\.id)
        case .week, .list:
            boardIDs = [board.id]
        case .bible:
            return
        }
        let completedTabEnabled = (accountDefaults.object(
            forKey: TaskPresentationSettings.completedTabKey
        ) as? Bool) ?? TaskPresentationSettings.completedTabDefault
        snapshotLookupCache.prewarmBoardTasks(
            boardIDs: boardIDs,
            includeCompleted: !completedTabEnabled,
            snapshot: snapshot,
            weekStartsOn: weekStart,
            now: now,
            calendar: weekCalendar
        )
        _ = snapshotLookupCache.activeTaskIDs(snapshot: snapshot)
        _ = snapshotLookupCache.completedTaskCount(
            boardIDs: Set(boardIDs),
            snapshot: snapshot
        )
    }

    private func applyStartupBoardPreference(
        date: Date = Date(),
        calendar: Calendar = .current
    ) {
        sanitizeStartupBoardPreferences()
        guard let boardID = StartupBoardSelection.boardID(
            boards: snapshot.boards,
            preferredBoardIDsByWeekday: startupBoardIDsByWeekday,
            date: date,
            calendar: calendar
        ) else { return }
        snapshot.selectBoard(boardID)
    }

    private func sanitizeStartupBoardPreferences() {
        let sanitized = StartupBoardSelection.sanitizedPreferences(
            startupBoardIDsByWeekday,
            boards: snapshot.boards
        )
        guard sanitized != startupBoardIDsByWeekday else { return }
        startupBoardIDsByWeekday = sanitized
        StartupViewSettings.setBoardIDsByWeekday(sanitized, defaults: accountDefaults)
    }

#if DEBUG
    /// Returns true when the fixture was applied.
    private func applyBoardUITestFixtureIfRequested() -> Bool {
        guard ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_BOARD_FIXTURE"] == "1" else {
            return false
        }
        let board = Board.week(name: "UI Test Board")
        snapshot = TaskifySnapshot(
            boards: [board],
            tasks: [],
            selectedBoardID: board.id
        )
        // A list board holding one task, for moving tasks onto the week board.
        if ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_LIST_BOARD"] == "1" {
            let list = Board(
                id: "ui-test-list",
                name: "UI Test List",
                kind: .list,
                columns: [BoardColumn(id: "ui-test-list-todo", name: "To do", order: 0)]
            )
            snapshot.boards.append(list)
            snapshot.tasks.append(TaskItem(
                id: "ui-test-list-task",
                boardID: list.id,
                title: "Move me",
                columnID: "ui-test-list-todo"
            ))
            if ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_BOARD_SHARING"] == "1" {
                // Unsigned simulator builds may have no Keychain identity.
                if identityPublicKey.isEmpty { identityPublicKey = String(repeating: "a", count: 64) }
                snapshot.contacts = (1...9).compactMap { number in
                    NostrContact(
                        publicKeyValue: String(repeating: String(number), count: 64),
                        petname: "Contact \(number)",
                        profile: NostrContactProfile(
                            displayName: "Public name \(number)",
                            username: "maya_chen\(number)",
                            eventCreatedAt: 1
                        )
                    )
                }
                snapshot.nostrGroupConversations = [
                    NostrGroupConversation(
                        name: "Project Crew",
                        memberPublicKeys: [
                            identityPublicKey,
                            String(repeating: "1", count: 64),
                            String(repeating: "2", count: 64),
                        ],
                        createdAt: 1
                    ),
                ].compactMap { $0 }
                snapshot.tasks.append(TaskItem(
                    id: "ui-test-shared-list-task",
                    boardID: list.id,
                    title: "Shopping item",
                    columnID: "ui-test-list-todo",
                    createdBy: String(repeating: "9", count: 64),
                    lastEditedBy: identityPublicKey
                ))
            }
        }
        // An event with a document, for the event attachment UI (C8-5).
        if ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_EVENT_ATTACHMENT"] == "1" {
            let start = Calendar.current.date(byAdding: .hour, value: 2, to: Date()) ?? Date()
            snapshot.taskifyEvents = [TaskifyEvent(
                id: "ui-test-event",
                boardID: board.id,
                title: "Event with attachments",
                documents: [TaskDocument(
                    id: "ui-test-doc", name: "Agenda.pdf", mimeType: "application/pdf", kind: "pdf",
                    remoteURL: "https://files.example/agenda.bin", encrypted: true,
                    encryptionBoardID: board.effectiveNostrBoardID
                )],
                schedule: .time,
                startISO: ISO8601DateFormatter().string(from: start),
                endISO: ISO8601DateFormatter().string(from: start.addingTimeInterval(3600)),
                startTimeZoneID: TimeZone.current.identifier,
                canonicalAddress: "", viewAddress: "",
                eventKey: TaskifyCalendarEventCodec.generateEventKey(),
                inviteToken: "", rsvpStatus: .accepted
            )]
        }
        errorMessage = nil
        return true
    }

    /// Returns true when the fixture was applied.
    private func applyPerformanceUITestFixtureIfRequested() -> Bool {
        guard ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_PERFORMANCE_FIXTURE"] == "1" else {
            return false
        }

        let board = Board.week(name: "Performance")
        let today = WeekdayColumn.containing(Date())
        var tasks = (0..<140).map { index in
            let weekday = index < 70
                ? today
                : WeekdayColumn.allCases[index % WeekdayColumn.allCases.count]
            let hasDetails = index.isMultiple(of: 4)
            return TaskItem(
                id: "performance-task-\(index)",
                boardID: board.id,
                title: "Performance task \(index + 1)",
                note: hasDetails
                    ? "A realistic task note used to exercise multi-line card layout while scrolling."
                    : "",
                dueDate: hasDetails ? Date().addingTimeInterval(TimeInterval(index * 900)) : nil,
                dueDateEnabled: hasDetails,
                dueTimeEnabled: hasDetails && index.isMultiple(of: 8),
                dueTimeZone: hasDetails ? TimeZone.current.identifier : nil,
                priority: index.isMultiple(of: 7) ? .medium : nil,
                subtasks: index.isMultiple(of: 6)
                    ? [
                        TaskSubtask(title: "First step", completed: true),
                        TaskSubtask(title: "Second step"),
                    ]
                    : nil,
                createdAt: Date().addingTimeInterval(TimeInterval(-index)),
                order: index,
                columnID: weekday.rawValue
            )
        }
        if ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_BOARD_SECONDARY_FIXTURE"] == "1" {
            let now = Date()
            let calendar = Calendar.current
            let upcomingDate = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!
            tasks += (0..<500).map { index in
                TaskItem(
                    id: "dense-upcoming-\(index)", boardID: board.id,
                    title: "Dense upcoming \(index)", dueDate: upcomingDate, dueDateEnabled: true,
                    order: index, columnID: today.rawValue
                )
            }
            tasks += (0..<500).map { index in
                TaskItem(
                    id: "dense-completed-\(index)", boardID: board.id,
                    title: "Dense completed \(index)", order: index, columnID: today.rawValue,
                    completed: true, completedAt: now.addingTimeInterval(TimeInterval(-index))
                )
            }
        }
        snapshot = TaskifySnapshot(
            boards: [board],
            tasks: tasks,
            selectedBoardID: board.id
        )
        errorMessage = nil
        return true
    }

    /// UI tests that assume a new install's single "Week" board start from it, whatever earlier
    /// tests left in the simulator. Returns true when applied.
    private func applyFreshStoreForUITestIfRequested() -> Bool {
        guard ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_FRESH_STORE"] == "1" else { return false }
        snapshot = .empty
        // Device relay edits from earlier tests would otherwise carry over.
        AppRelaySettings.reset(defaults: accountDefaults)
        appRelays = AppRelaySettings.urls(defaults: accountDefaults)
        errorMessage = nil
        return true
    }

    /// Leaves a real image draft in the share extension's isolated App Group. The UI test then
    /// exercises the normal importer and configured media server instead of relying on a photo
    /// that happens to be present in the simulator's library (C10-6).
    private func prepareSharePhotoUITestDraftIfRequested() {
        guard ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_SHARE_PHOTO_DRAFT"] == "1",
              !identityPublicKey.isEmpty,
              let image = Data(base64Encoded:
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Y9Z4xQAAAAASUVORK5CYII=")
        else { return }
        let id = UUID(uuidString: "C1060000-0000-4000-8000-000000000001")!
        let draft = ShareTaskDraft(
            id: id,
            account: identityPublicKey,
            title: "Shared photo",
            note: "",
            boardName: nil
        )
        guard let source = try? AttachmentFiles.write(image) else { return }
        defer { try? FileManager.default.removeItem(at: source) }
        try? ShareTaskDraftStore.save(
            draft,
            files: [(source, "Shared photo.png", "image/png")]
        )
    }

    /// Returns true when the fixture was applied.
    private func applyChatUITestFixtureIfRequested() -> Bool {
        guard ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_CHAT_FIXTURE"] == "1" else {
            return false
        }
        let receivesLiveFixture = ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_CHAT_ARRIVALS"] == "1"
        let includesContactLinks =
            ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_CONTACT_LINKS"] == "1"
        let peerPublicKey = receivesLiveFixture
            ? (try! NostrIdentity(privateKey: Data(repeating: 1, count: 32))).publicKeyHex
            : String(repeating: "1", count: 64)
        let ownPublicKey = identityPublicKey.isEmpty
            ? String(repeating: "2", count: 64)
            : identityPublicKey
        snapshot.contacts = [
            NostrContact(
                publicKeyValue: peerPublicKey,
                petname: "UI Test Contact"
            ),
        ].compactMap { $0 }
        // 300 messages so the thread is several screens deep: short fixtures realize their
        // whole LazyVStack almost immediately, which hides scroll anchoring problems that only
        // show up while rows are still being realized mid-drag.
        let requestedCount = ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_CHAT_COUNT"].flatMap(Int.init) ?? 300
        let fixtureMessageCount = min(1_000, max(40, requestedCount))
        let variableHeights = ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_CHAT_VARIABLE_HEIGHTS"] == "1"
        let fixtureStart = Int(Date().timeIntervalSince1970) - fixtureMessageCount - 60
        snapshot.directMessages = (1...fixtureMessageCount).map { index in
            let content: String
            switch index {
            case 2:
                content = "Searchable early fixture needle"
            case 8, 20, 32:
                content = "Repeatable fixture match \(index)"
            case 296:
                content = "Hi"
            case 297:
                content = "Could we make replies look more like Messages?"
            case 298:
                content = "Yes — the referenced message is separate now."
            case 299:
                content = "And reactions sit above the opposite corner."
            case fixtureMessageCount:
                content = "Newest fixture message"
            default:
                content = variableHeights && index.isMultiple(of: 3)
                    ? "Fixture conversation message \(index)\n\n" + Array(
                        repeating: "A longer message with **formatted text**, several sentences, and enough wrapping to change the timeline's estimated row heights.",
                        count: 3 + index % 11
                    ).joined(separator: "\n\n")
                    : "Fixture conversation message \(index)"
            }
            let incoming = index.isMultiple(of: 2)
            let contactLink = includesContactLinks
                ? "\nhttps://fixture.example/shared-link-\(index)"
                : ""
            return NostrDirectMessage(
                rumorEventID: "ui-message-\(index)",
                wrapEventID: "ui-wrap-\(index)",
                peerPublicKey: peerPublicKey,
                senderPublicKey: incoming ? peerPublicKey : ownPublicKey,
                content: content + contactLink,
                createdAt: fixtureStart + index,
                isIncoming: incoming,
                replyToEventID: index == 298 ? "ui-message-297" : nil
            )
        }
        let attachmentFixtures = ChatAttachmentUITestFixture.entries
        if !attachmentFixtures.isEmpty, var messages = snapshot.directMessages,
           messages.count > attachmentFixtures.count {
            // The newest messages become attachments whose decrypted files are already in the
            // attachment disk cache, so they render and play without a file server.
            for (offset, entry) in attachmentFixtures.enumerated() {
                let index = messages.count - attachmentFixtures.count + offset
                messages[index].content = entry.attachment.url
                messages[index].attachment = entry.attachment
                messages[index].isIncoming = entry.isIncoming
                messages[index].senderPublicKey = entry.isIncoming ? peerPublicKey : ownPublicKey
                messages[index].deliveryState = entry.isIncoming ? nil : .sent
                messages[index].replyToEventID = nil
            }
            snapshot.directMessages = messages
            Task { await ChatAttachmentUITestFixture.seedDiskCache(attachmentFixtures) }
        }
        snapshot.directMessageReactions = [
            NostrDirectMessageReaction(
                rumorEventID: "ui-reaction-1",
                wrapEventID: "ui-reaction-wrap-1",
                targetEventID: "ui-message-299",
                senderPublicKey: peerPublicKey,
                peerPublicKey: peerPublicKey,
                emoji: "❤️",
                createdAt: fixtureStart + 300
            ),
            NostrDirectMessageReaction(
                rumorEventID: "ui-reaction-2",
                wrapEventID: "ui-reaction-wrap-2",
                targetEventID: "ui-message-300",
                senderPublicKey: ownPublicKey,
                peerPublicKey: peerPublicKey,
                emoji: "👍",
                createdAt: fixtureStart + 301
            ),
            NostrDirectMessageReaction(
                rumorEventID: "ui-reaction-3",
                wrapEventID: "ui-reaction-wrap-3",
                targetEventID: "ui-message-300",
                senderPublicKey: ownPublicKey,
                peerPublicKey: peerPublicKey,
                emoji: "❤️",
                createdAt: fixtureStart + 302
            ),
            NostrDirectMessageReaction(
                rumorEventID: "ui-reaction-4",
                wrapEventID: "ui-reaction-wrap-4",
                targetEventID: "ui-message-296",
                senderPublicKey: ownPublicKey,
                peerPublicKey: peerPublicKey,
                emoji: "❤️",
                createdAt: fixtureStart + 303
            ),
        ]
        if ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_BOT_CALL"] == "1" {
            callPeers.insert("\(identityPublicKey):\(peerPublicKey)")
            voiceGrants["\(identityPublicKey):\(peerPublicKey)"] = ("wss://voice.example.invalid/v1", Date().addingTimeInterval(600))
        }
        if ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_HERMES_MENU"] == "1" {
            botCommandsCache.save(
                [
                    BotCommand(name: "model", description: "Configure the Hermes model"),
                    BotCommand(name: "status", description: "Show session status"),
                    BotCommand(name: "queue", description: "Queue a prompt", requiresArguments: true),
                ],
                for: peerPublicKey
            )
            botCommandsVersion += 1
            let listingID = String(repeating: "a", count: 64)
            var messages = snapshot.directMessages ?? []
            messages.append(NostrDirectMessage(
                rumorEventID: listingID,
                wrapEventID: String(repeating: "b", count: 64),
                peerPublicKey: peerPublicKey,
                senderPublicKey: peerPublicKey,
                content: """
                Current: `deepseek-v4.1-flash:cloud` on custom:local

                **local** `--provider custom:local` (current):
                  `lfm3-audio:latest`, `lfm3-omni:latest`, `phonon:40m-multilingual`, `phonon:latest`, `bonsai-2:27b` (+8 more)

                **Nous Portal** `--provider nous`:
                  `anthropic/claude-fable-5.1`, `anthropic/claude-fable-5`, `anthropic/claude-opus-5.5`, `anthropic/claude-opus-5`, `anthropic/claude-opus-4.8` (+64 more)

                **Ollama Cloud** `--provider ollama-cloud`:
                  `nemotron-3-nano:30b`, `minimax-m3.1-flash`, `glm-5.3`, `mistral-large-3:675b`, `clef:27b` (+19 more)
                """,
                createdAt: fixtureStart + fixtureMessageCount + 1,
                isIncoming: true
            ))
            snapshot.directMessages = messages
        }
        if ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_HERMES_SESSIONS"] == "1" {
            botCommandsCache.save(
                [
                    BotCommand(name: "sessions", description: "List named sessions"),
                    BotCommand(name: "resume", description: "Resume a named session"),
                ],
                for: peerPublicKey
            )
            botCommandsVersion += 1
            var messages = snapshot.directMessages ?? []
            messages.append(NostrDirectMessage(
                rumorEventID: String(repeating: "c", count: 64),
                wrapEventID: String(repeating: "d", count: 64),
                peerPublicKey: peerPublicKey,
                senderPublicKey: peerPublicKey,
                content: """
                📋 **Named Sessions**

                1. **Give MCP access to Nextcloud server** (current) — `20261109_020143_82e5b835` — _nextcloud_
                2. **Write comprehensive audit plan paper** — `20261109_013330_790ece03` — _audit_

                Resume: `/resume <session id>` or `/resume <number>` from `/resume`.
                """,
                createdAt: fixtureStart + fixtureMessageCount + 2,
                isIncoming: true,
                botMenuKind: ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_HERMES_BOUND_SESSIONS"] == "1"
                    ? .sessions : nil
            ))
            snapshot.directMessages = messages
        }
        if ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_HERMES_APPROVAL"] == "1" {
            botCommandsCache.save([BotCommand(name: "status", description: "Show session status")], for: peerPublicKey)
            botCommandsVersion += 1
            let now = Int(Date.now.timeIntervalSince1970)
            let warning = """
            ⚠️ **Hermes wants to run a command that needs your OK**

            Reply `/approve` to run it once, or `/deny` to cancel.
            If you don't answer within 10 minutes it will NOT run.

            Why it was flagged: Write to protected agent-instruction file(s): SOUL.md.
            ```
            <write to SOUL.md>
            ```
            """
            var messages = snapshot.directMessages ?? []
            messages.append(NostrDirectMessage(
                rumorEventID: String(repeating: "e", count: 64),
                wrapEventID: String(repeating: "f", count: 64),
                peerPublicKey: peerPublicKey,
                senderPublicKey: peerPublicKey,
                content: warning,
                createdAt: now,
                isIncoming: true
            ))
            snapshot.directMessages = messages
        }
        snapshot.directMessageReadAt = [:]
        snapshot.directMessageArchivedAt = [:]
        snapshot.directMessageDeletedEventIDs = [:]
        errorMessage = nil
        return true
    }

    /// Delivers real encrypted fixtures through the production inbox queue. The three copies
    /// model redundant relays; no fixture message is published or sent to an external service.
    private func receiveChatUITestMessagesIfRequested(peer: String) async {
        guard ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_CHAT_ARRIVALS"] == "1",
              !snapshot.directMessageHistory.contains(where: { $0.content == "Live fixture message 3" }) else { return }
        do {
            // Conversation setup and identity restoration race during repeated UI-test launches.
            // Wait briefly instead of silently skipping the requested arrival fixture.
            var restoredIdentity = cachedIdentity
            for _ in 0..<50 where restoredIdentity == nil {
                try await Task.sleep(for: .milliseconds(100))
                restoredIdentity = cachedIdentity
            }
            guard let identity = restoredIdentity else {
                errorMessage = "Could not prepare incoming chat test messages."
                return
            }
            let delay = ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_CHAT_ARRIVAL_DELAY"]
                .flatMap(Double.init) ?? 3
            let variableHeights = ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_CHAT_VARIABLE_HEIGHTS"] == "1"
            try await Task.sleep(for: .seconds(min(30, max(0, delay))))
            let events = try await Task.detached(priority: .userInitiated) {
                let sender = try NostrIdentity(privateKey: Data(repeating: 1, count: 32))
                guard sender.publicKeyHex == peer else { return [NostrEvent]() }
                return try (1...3).map { index in
                    let rumor = try NIP17Rumor(publicKey: sender.publicKeyHex,
                        createdAt: Int(Date().timeIntervalSince1970) + index,
                        kind: NIP17GiftWrap.rumorKind, tags: [["p", identity.publicKeyHex]],
                        content: variableHeights && index < 3
                            ? "Live fixture message \(index)\n\n" + Array(
                                repeating: "A long incoming message changes the scroll layout while the composer and keyboard occupy the bottom of the screen.",
                                count: index * 8
                            ).joined(separator: "\n\n")
                            : "Live fixture message \(index)")
                    return try NIP17GiftWrap.wrap(rumor: rumor, sender: sender, recipientPublicKey: identity.publicKey)
                }
            }.value
            for event in events {
                try Task.checkCancellation()
                enqueueSharedInboxEvents([event, event, event], isHistory: false)
                try await Task.sleep(for: .milliseconds(150))
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = "Could not prepare incoming chat test messages."
        }
    }
#endif

    /// Every signing/decryption lookup is bound to this model's account. A Keychain identity can
    /// change globally during an account switch, so the current key must never be accepted merely
    /// because it exists.
    private func activeIdentity() throws -> NostrIdentity {
        guard isAccountActive else { throw AppModelAccountError.identityChanged }
        if let cachedIdentity,
           expectedAccountID == nil || cachedIdentity.publicKeyHex == expectedAccountID {
            return cachedIdentity
        }
        guard let identity = try identityStore.load(),
              expectedAccountID == nil || identity.publicKeyHex == expectedAccountID,
              identityPublicKey.isEmpty || identity.publicKeyHex == identityPublicKey else {
            throw AppModelAccountError.identityChanged
        }
        cachedIdentity = identity
        return identity
    }

    private func acceptsAccountActivity(_ accountID: String) -> Bool {
        isAccountActive && identityPublicKey == accountID
    }

    private func applyIdentity(_ identity: NostrIdentity) {
        guard isAccountActive,
              expectedAccountID == nil || identity.publicKeyHex == expectedAccountID else {
            errorMessage = AppModelAccountError.identityChanged.localizedDescription
            isAccountActive = false
            return
        }
        if identityPublicKey != identity.publicKeyHex {
            let key = Self.accountBackupLocalEditsKey(identity.publicKeyHex)
            accountBackupLocalEdits = accountDefaults.data(forKey: key)
                .flatMap { try? JSONDecoder().decode(NostrAccountBackupLocalEdits.self, from: $0) }
                ?? NostrAccountBackupLocalEdits()
            if let pending = accountBackupLocalEdits.pendingAppRelays {
                applyAppRelays(pending, fromSync: true)
            }
            ownProfileLoadTask?.cancel()
            ownProfileLoadTask = nil
            ownProfile = nil
            ownProfileEventID = nil
            ownProfileEventContent = nil
            isLoadingOwnProfile = false
            profilePublishMessage = nil
            taskCreatorProfileBatch?.cancel()
            taskCreatorProfileBatch = nil
            pendingTaskCreatorProfileKeys.removeAll()
            taskCreatorProfileRequestedAt.removeAll()
            taskCreatorProfiles.removeAll()
        }
        if let cached = NostrOwnProfileStore.load(
            publicKey: identity.publicKeyHex,
            defaults: accountDefaults
        ) {
            ownProfile = cached.profile
            ownProfileEventID = cached.event.id
            ownProfileEventContent = cached.event.content
        }
        cachedIdentity = identity
        identityPublicKey = identity.publicKeyHex
        identityNpub = identity.npub
#if os(iOS)
        refreshICloudKeyRecoveryStatus()
#endif
        taskCreatorSharedBoardStatus.removeAll(keepingCapacity: true)
        locallySharedBoardTags = Set(accountDefaults.stringArray(forKey: sharedBoardTagsDefaultsKey) ?? [])
        Task { [syncEngine] in
            await syncEngine.setIdentity(identity)
        }
    }

    private func startSync() {
        startSyncListenerIfNeeded()
        reconfigureSync()
        // Unreachable relays never send a backlog; generate anyway after this long.
        scheduleRelayHistorySettle(after: .seconds(25))
    }

    /// Listening is passive: it creates no sockets and is also required by intentionally offline
    /// hosts so durable outbox changes reach the UI. Relay configuration remains in `startSync`.
    private func startSyncListenerIfNeeded() {
        guard syncListenerTask == nil else { return }
        let updates = syncEngine.updates()
        syncListenerTask = Task { [weak self] in
            for await update in updates {
                guard !Task.isCancelled else { return }
                await self?.handleSyncUpdate(update)
            }
        }
    }

    private func scheduleRelayHistorySettle(after delay: Duration) {
        guard !relayHistorySettled else { return }
        relayHistorySettleTask?.cancel()
        relayHistorySettleTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.settleRelayHistory()
        }
    }

    /// Runs the task generation that waited for relay history, once this device's open tasks have
    /// been checked against the relays: generating from, or moving, a task another device already
    /// completed or deleted would publish it back.
    private func settleRelayHistory() {
        guard !relayHistorySettled, openTaskVerificationTask == nil else { return }
        relayHistorySettleTask = nil
        openTaskVerificationTask = Task { [weak self] in
            await self?.verifyOpenTasksWithRelays()
            self?.finishRelayHistorySettle()
        }
    }

    private func finishRelayHistorySettle() {
        openTaskVerificationTask = nil
        guard !relayHistorySettled else { return }
        relayHistorySettled = true
        reconcileFastingReminders()
        if showFullWeekRecurring { ensureFullWeekTaskRecurrences() }
        _ = reconcileScriptureMemory()
    }

    private func reconfigureSync() {
        let boards = snapshot.boardsForSync
        let auxiliaryRelays = sharedInboxRelayURLs
        let inboxPublicKey = identityPublicKey.nilIfEmpty
        let inboxRelays = effectiveNIP17InboxRelayURLs
        let excludedRelayURLs = excludedSyncRelayURLs
        // Other devices' read markers, inbox answers and Bible/scripture state stream in live.
        let appStateAuthor = isAccountActive && cachedIdentity != nil ? inboxPublicKey : nil
        let appStateRelays = appStateRelayURLs
        Task { [syncEngine] in
            await syncEngine.configure(
                boards: boards,
                auxiliaryRelayURLs: auxiliaryRelays,
                inboxPublicKey: inboxPublicKey,
                inboxRelayURLs: inboxRelays,
                excludedRelayURLs: excludedRelayURLs
            )
            await syncEngine.setAppStateSubscription(authorPublicKey: appStateAuthor, relayURLs: appStateRelays)
        }
    }

    private func handleSyncUpdate(_ update: TaskSyncUpdate) async {
        guard isAccountActive else { return }
        switch update {
        // Each of these merges runs against a copy and assigns back only when it reports a real
        // change. Merging straight into `snapshot` fired its `didSet` for every event — and a
        // relay replay is mostly events we already have, so the common case was a full view
        // invalidation and lookup-cache wipe for a merge that did nothing.
        case .board(let record):
            lastNostrCreatedAt = max(lastNostrCreatedAt, record.eventCreatedAt)
            var updated = snapshot
            if updated.mergeRemoteBoard(record.board, eventCreatedAt: record.eventCreatedAt) {
                let isCompound = record.board.kind == .compound
                if isCompound {
                    _ = updated.ensureCompoundChildBoards(parentBoardID: record.board.id)
                }
                snapshot = updated
                if isCompound {
                    // Reads `snapshot.boardsForSync`, so it has to see the merged value.
                    reconfigureSync()
                }
                scheduleSave()
                scheduleAccountBackupPublish()
            }
        case .task(let record):
            lastNostrCreatedAt = max(lastNostrCreatedAt, record.eventCreatedAt)
            var updated = snapshot
            if updated.mergeRemoteTask(record.task, eventCreatedAt: record.eventCreatedAt, eventID: record.eventID) {
                snapshot = updated
                if showFullWeekRecurring {
                    ensureFullWeekTaskRecurrences()
                }
                // A completion or recurrence created by the PWA must advance the same Scripture
                // Memory state and choose the same next "Needs review" passage as a local action.
                reconcileScriptureMemory()
                scheduleSave()
                refreshNotifications(requestPermission: false)
            }
        case .calendarEvent(let record):
            lastNostrCreatedAt = max(lastNostrCreatedAt, record.eventCreatedAt)
            var updated = snapshot
            if updated.mergeRemoteTaskifyEvent(
                record.event,
                eventCreatedAt: record.eventCreatedAt
            ) {
                snapshot = updated
                scheduleSave()
                maintainTaskifyEventRecurrenceWindow()
                refreshNotifications(requestPermission: false)
            }
        case .batch(let taskRecords, let calendarRecords):
            await applySyncBatch(tasks: taskRecords, calendarEvents: calendarRecords)
            // A relay's stored backlog; settle once they stop arriving.
            scheduleRelayHistorySettle(after: .seconds(3))
        case .sharedInbox(let event):
            enqueueSharedInboxEvents([event], isHistory: false)
        case .sharedInboxBatch(let events):
            enqueueSharedInboxEvents(events, isHistory: true)
        case .appState(let event):
            await receiveAppStateEvent(event)
        case .publishState(let recordID, let state):
            await applyDirectMessagePublishState(recordID: recordID, state: state)
        case .status(let report):
            applySyncReport(report)
        }
    }

    private func applyDirectMessagePublishState(
        recordID: String,
        state: TaskPublishDeliveryState
    ) async {
        guard Self.tracksDirectMessageDelivery(recordID),
              let separator = recordID.firstIndex(of: ":") else { return }
        let rumorID = String(recordID[..<separator])
        guard rumorID.count == 64 else { return }
        let deliveryState: NostrDirectMessageDeliveryState
        switch state {
        case .queued: deliveryState = .queued
        case .sent: deliveryState = .sent
        case .failed: deliveryState = .failed
        }
        if case .failed = state {
            let accountID = identityPublicKey
            let pending = await syncEngine.hasPendingPublish(
                outboxScope: Self.directMessagesOutboxScope,
                recordIDPrefix: rumorID + ":",
                matching: Self.tracksDirectMessageDelivery
            )
            guard acceptsAccountActivity(accountID), !pending else { return }
        }
        var updated = snapshot
        if updated.setDirectMessageDeliveryState(
            rumorEventID: rumorID,
            state: deliveryState
        ) {
            snapshot = updated
            scheduleSave()
        }
    }

    nonisolated private static func tracksDirectMessageDelivery(_ recordID: String) -> Bool {
        recordID.hasSuffix(":recipient") ||
            (recordID.contains(":group:") && !recordID.hasSuffix(":group:sender"))
    }

    /// Merges a relay's stored-event backlog in one pass. Mutating a local copy and assigning
    /// `snapshot` once means the whole backlog costs a single observation invalidation (and one
    /// save/notification refresh) instead of one per event.
    private struct SyncBatchMergeResult: Sendable {
        let snapshot: TaskifySnapshot
        let tasksChanged: Bool
        let calendarChanged: Bool
    }

    private func applySyncBatch(
        tasks taskRecords: [TaskRelayRecord],
        calendarEvents calendarRecords: [TaskifyCalendarRelayRecord]
    ) async {
        for record in taskRecords {
            lastNostrCreatedAt = max(lastNostrCreatedAt, record.eventCreatedAt)
        }
        for record in calendarRecords {
            lastNostrCreatedAt = max(lastNostrCreatedAt, record.eventCreatedAt)
        }

        var baseRevision = snapshotRevision
        var baseSnapshot = snapshot
        let taskInputs = taskRecords

        while !Task.isCancelled {
            // Initial relay history can contain hundreds of encrypted records. Merge and
            // recurrence deduplication are pure value work, so keep them off MainActor. If the
            // user edits while that work is running, retry against the new snapshot instead of
            // overwriting the local change.
            let mergeBase = baseSnapshot
            let result = await Task.detached(priority: .utility) {
                var updated = mergeBase
                let tasksChanged = updated.mergeRemoteTasks(taskInputs)
                var calendarChanged = false
                for record in calendarRecords {
                    if updated.mergeRemoteTaskifyEvent(
                        record.event,
                        eventCreatedAt: record.eventCreatedAt
                    ) {
                        calendarChanged = true
                    }
                }
                return SyncBatchMergeResult(
                    snapshot: updated,
                    tasksChanged: tasksChanged,
                    calendarChanged: calendarChanged
                )
            }.value

            guard snapshotRevision == baseRevision else {
                baseRevision = snapshotRevision
                baseSnapshot = snapshot
                continue
            }

            guard result.tasksChanged || result.calendarChanged else { return }
            snapshot = result.snapshot
            if result.tasksChanged, showFullWeekRecurring {
                ensureFullWeekTaskRecurrences()
            }
            if result.tasksChanged {
                reconcileScriptureMemory()
            }
            scheduleSave()
            if result.calendarChanged {
                maintainTaskifyEventRecurrenceWindow()
            }
            refreshNotifications(requestPermission: false)
            return
        }
    }

    private struct SharedInboxApplyEffects {
        var snapshotChanged = false
        var shouldReconfigureSync = false
        var taskIDsToSynchronize: Set<String> = []
    }

    private func enqueueSharedInboxEvents(_ events: [NostrEvent], isHistory: Bool) {
        guard !events.isEmpty else { return }
        if sharedInboxQueueIdentity != identityPublicKey {
            sharedInboxQueueIdentity = identityPublicKey
            sharedInboxQueue = NIP17InboxProcessingQueue(knownEventIDs: snapshot.savedInboxEventIDs())
        }
        sharedInboxQueue.enqueue(events, isHistory: isHistory)
        startSharedInboxProcessingIfNeeded()
    }

    private func startSharedInboxProcessingIfNeeded() {
        guard sharedInboxProcessingTask == nil, !sharedInboxQueue.isEmpty,
              sharedInboxQueueIdentity == identityPublicKey else { return }
        sharedInboxProcessingTask = Task(priority: .userInitiated) { [weak self] in
            await self?.processPendingSharedInboxEvents()
        }
    }

    private func processPendingSharedInboxEvents() async {
        let processingIdentity = identityPublicKey
        // A locked/unavailable identity must not leave a completed task blocking later arrivals.
        defer {
            sharedInboxProcessingTask = nil
            if !Task.isCancelled, sharedInboxQueueIdentity != processingIdentity {
                startSharedInboxProcessingIfNeeded()
            }
        }
        let identity: NostrIdentity
        if let cachedIdentity {
            identity = cachedIdentity
        } else {
            do { identity = try activeIdentity() } catch { return }
        }

        while !sharedInboxQueue.isEmpty, !Task.isCancelled,
              identityPublicKey == identity.publicKeyHex {
            let events = sharedInboxQueue.nextBatch()
            // Bound crypto itself, not just the later UI merge. Previously hundreds of wraps
            // were decrypted before the first message could appear.
            let decryptedEvents: [NIP17DecryptedRumor] = await Task.detached(priority: .userInitiated) {
                () -> [NIP17DecryptedRumor] in
                var seenEventIDs: Set<String> = []
                return events.compactMap { event in
                    guard !Task.isCancelled, seenEventIDs.insert(event.id).inserted else { return nil }
                    return try? NIP17GiftWrap.unwrapRumor(event, recipient: identity)
                }
            }.value
            guard !Task.isCancelled, identityPublicKey == identity.publicKeyHex else { break }

            // Merge onto the latest snapshot after crypto completes, then yield so the next
            // batch can include new live arrivals and the UI can render these messages.
            var updatedSnapshot = snapshot
            var effects = SharedInboxApplyEffects()
            let connectedInboxRelays = Set(sharedInboxRelayURLs)
            var pendingChatMessages: [NostrDirectMessage] = []
            var pendingPushContents: [String: String] = [:]
            for decrypted in decryptedEvents {
                applySharedInboxRumor(
                    decrypted,
                    identity: identity,
                    connectedInboxRelays: connectedInboxRelays,
                    snapshot: &updatedSnapshot,
                    effects: &effects,
                    pendingChatMessages: &pendingChatMessages,
                    pendingPushContents: &pendingPushContents
                )
            }
            let accepted = pendingChatMessages.isEmpty
                ? Set<String>() : updatedSnapshot.ingestDirectMessages(pendingChatMessages)
            // One copy, one sort and one cap for the batch. Ingesting each message on its
            // own re-sorted the whole history per message during a relay backfill.
            for message in pendingChatMessages
            where accepted.contains(message.rumorEventID)
                && message.botControlTags?.contains(where: {
                    $0.first == BotCommandPermissionContract.marker[0]
                }) == true {
                commandPermissionReceiptInbox.retain(message)
            }
            if !accepted.isEmpty {
                effects.snapshotChanged = true
                for (rumorID, content) in pendingPushContents where accepted.contains(rumorID) {
                    recordDMPushCategory(forIncomingContent: content)
                }
            }
            if effects.snapshotChanged {
                // A shared item can arrive here after another device already answered it.
                let previousInvites = updatedSnapshot.sharedCalendarInviteItems ?? []
                if let known = appStateLedger.chat.synced?.inboxResponses, !known.isEmpty {
                    updatedSnapshot.applySyncedInboxResponses(known)
                }
                applyPendingCommandPermissions(identity: identity, snapshot: updatedSnapshot)
                snapshot = updatedSnapshot
                scheduleSave()
                materializeSyncedCalendarInvites(previous: previousInvites)
            }
            if effects.shouldReconfigureSync {
                reconfigureSync()
            }
            synchronizeTasks(effects.taskIDsToSynchronize.sorted())
            sharedInboxQueue.recordProcessed(decryptedEvents.map(\.wrapEventID))
            await Task.yield()
        }
    }

    /// Resolve receipts against the snapshot returned by the current ingest. A receipt and its
    /// request are commonly delivered in one relay batch; validating against the previous
    /// snapshot discarded the receipt and left role-gated catalogs with no visible commands.
    private func applyPendingCommandPermissions(
        identity: NostrIdentity,
        snapshot: TaskifySnapshot
    ) {
        let resolutions = commandPermissionReceiptInbox.resolve(
            snapshot: snapshot,
            identityPublicKey: identity.publicKeyHex
        )
        guard !resolutions.isEmpty else { return }
        for resolution in resolutions {
            botCommandsCache.savePermission(
                resolution.receipt,
                for: resolution.botPublicKey,
                identityPublicKey: identity.publicKeyHex
            )
        }
        botCommandsVersion += 1
    }

    private func applySharedInboxRumor(
        _ decrypted: NIP17DecryptedRumor,
        identity: NostrIdentity,
        connectedInboxRelays: Set<String>,
        snapshot updatedSnapshot: inout TaskifySnapshot,
        effects: inout SharedInboxApplyEffects,
        pendingChatMessages: inout [NostrDirectMessage],
        pendingPushContents: inout [String: String]
    ) {
        let rumor = decrypted.rumor
        let group = NostrGroupConversation(
            rumor: rumor,
            identityPublicKey: identity.publicKeyHex
        )
        if let group {
            let inserted = updatedSnapshot.upsertGroupConversation(group)
            if inserted {
                effects.snapshotChanged = true
            }
            if rumor.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               rumor.tags.contains(where: { $0.count >= 2 && $0[0] == "subject" }) {
                return
            }
            if inserted, rumor.publicKey != identity.publicKeyHex {
                recordDMPushCategory(
                    forIncomingContent: rumor.content
                )
            }
        }
        if rumor.kind == NIP17GiftWrap.rumorKind,
           let envelope = TaskifyShareEnvelope.decode(content: rumor.content) {
            let authoredByIdentity = rumor.publicKey == identity.publicKeyHex
            guard authoredByIdentity || InboundSharePolicy.allows(
                rumor.publicKey, account: identity.publicKeyHex, defaults: accountDefaults
            ) else { return }
            let isSentBoard: Bool
            if case .board = envelope.item {
                isSentBoard = authoredByIdentity
            } else {
                isSentBoard = false
            }
            if group != nil || isSentBoard,
               let chatMessage = NostrDirectMessage(decrypted: decrypted, identityPublicKey: identity.publicKeyHex),
               chatMessage.createdAt >= (chatMessageRetention.cutoffTimestamp() ?? 0) {
                pendingChatMessages.append(chatMessage)
            }
            let message = NIP17InboxMessage(
                wrapEventID: decrypted.wrapEventID,
                rumorEventID: rumor.id,
                senderPublicKey: rumor.publicKey,
                createdAt: rumor.createdAt,
                envelope: envelope
            )
            switch envelope.item {
            case .task(let delivery):
                guard !authoredByIdentity else { return }
                let senderKey = try? Data(hex: message.senderPublicKey)
                let sender = SharedInboxSender(
                    publicKey: message.senderPublicKey,
                    npub: message.envelope.senderNpub
                        ?? senderKey.flatMap { try? Bech32.encode(prefix: "npub", data: $0) },
                    name: message.envelope.senderName
                )
                let item = SharedInboxItem(
                    wrapEventID: message.wrapEventID,
                    rumorEventID: message.rumorEventID,
                    sender: sender,
                    task: delivery,
                    receivedAt: Date(timeIntervalSince1970: TimeInterval(message.createdAt)),
                    groupID: NostrGroupConversation(rumor: rumor, identityPublicKey: identity.publicKeyHex)?.groupID
                )
                if updatedSnapshot.ingestSharedInboxItem(item) {
                    effects.snapshotChanged = true
                    let addsRelay = TaskifyRelayURL.normalizedList(delivery.relayURLs ?? [])
                        .contains { !connectedInboxRelays.contains($0) }
                    effects.shouldReconfigureSync = effects.shouldReconfigureSync || addsRelay
                }
            case .contact(let delivery):
                let recipientPublicKey = authoredByIdentity
                    ? rumor.recipientPublicKeys.first {
                        $0.caseInsensitiveCompare(identity.publicKeyHex) != .orderedSame
                    }
                    : nil
                guard !authoredByIdentity || recipientPublicKey != nil else { return }
                let item = SharedContactInboxItem(
                    wrapEventID: message.wrapEventID,
                    rumorEventID: message.rumorEventID,
                    sender: authoredByIdentity
                        ? SharedInboxSender(
                            publicKey: identity.publicKeyHex,
                            npub: identity.npub,
                            name: "You"
                        )
                        : sharedInboxSender(for: message),
                    contact: delivery,
                    receivedAt: Date(timeIntervalSince1970: TimeInterval(message.createdAt)),
                    recipientPublicKey: recipientPublicKey
                )
                if updatedSnapshot.ingestSharedContactInboxItem(item) {
                    effects.snapshotChanged = true
                    let addsRelay = TaskifyRelayURL.normalizedList(delivery.relayURLs ?? [])
                        .contains { !connectedInboxRelays.contains($0) }
                    effects.shouldReconfigureSync = effects.shouldReconfigureSync || addsRelay
                }
            case .calendarEvent(let delivery):
                guard !authoredByIdentity else { return }
                let item = SharedCalendarInviteInboxItem(
                    wrapEventID: message.wrapEventID,
                    rumorEventID: message.rumorEventID,
                    sender: sharedInboxSender(for: message),
                    event: delivery,
                    receivedAt: Date(timeIntervalSince1970: TimeInterval(message.createdAt)),
                    groupID: NostrGroupConversation(rumor: rumor, identityPublicKey: identity.publicKeyHex)?.groupID
                )
                if updatedSnapshot.ingestSharedCalendarInvite(item) {
                    effects.snapshotChanged = true
                    let addsRelay = TaskifyRelayURL.normalizedList(delivery.relayURLs ?? [])
                        .contains { !connectedInboxRelays.contains($0) }
                    effects.shouldReconfigureSync = effects.shouldReconfigureSync || addsRelay
                }
            case .assignmentResponse(let response):
                guard !authoredByIdentity else { return }
                let respondedAt = response.respondedAt.flatMap(Self.parseSharedResponseDate)
                    ?? Date(timeIntervalSince1970: TimeInterval(message.createdAt))
                if let updatedTask = updatedSnapshot.applyTaskAssignmentResponse(
                    taskID: response.taskID,
                    senderPublicKey: message.senderPublicKey,
                    status: response.status,
                    respondedAt: respondedAt,
                    editorPublicKey: message.senderPublicKey
                ) {
                    effects.snapshotChanged = true
                    effects.taskIDsToSynchronize.insert(updatedTask.id)
                }
            case .board(let delivery):
                guard !authoredByIdentity else { return }
                let item = SharedBoardInboxItem(
                    wrapEventID: message.wrapEventID,
                    rumorEventID: message.rumorEventID,
                    sender: sharedInboxSender(for: message),
                    board: delivery,
                    receivedAt: Date(timeIntervalSince1970: TimeInterval(message.createdAt)),
                    groupID: group?.groupID
                )
                if updatedSnapshot.ingestSharedBoardInboxItem(item) {
                    effects.snapshotChanged = true
                    let addsRelay = TaskifyRelayURL.normalizedList(delivery.relayURLs ?? [])
                        .contains { !connectedInboxRelays.contains($0) }
                    effects.shouldReconfigureSync = effects.shouldReconfigureSync || addsRelay
                }
            }
            return
        }

        if let reaction = NostrDirectMessageReaction(
            decrypted: decrypted,
            identityPublicKey: identity.publicKeyHex
        ) {
            if let cutoff = chatMessageRetention.cutoffTimestamp(),
               reaction.createdAt < cutoff {
                return
            }
            if updatedSnapshot.ingestDirectMessageReaction(reaction) {
                effects.snapshotChanged = true
            }
            return
        }

        guard let directMessage = NostrDirectMessage(
            decrypted: decrypted,
            identityPublicKey: identity.publicKeyHex
        ) else { return }
        if let cutoff = chatMessageRetention.cutoffTimestamp(),
           directMessage.createdAt < cutoff,
           !directMessage.holdsReceivedCashuToken {
            return
        }

        pendingChatMessages.append(directMessage)
        if directMessage.isIncoming {
            pendingPushContents[directMessage.rumorEventID] = directMessage.content
        }
    }

    private func recordDMPushCategory(forIncomingContent content: String) {
        guard isHandlingDMPushWake else { return }
        pendingDMPushCategories.insert(
            DMPushNotificationPolicy.category(forIncomingContent: content)
        )
    }

    private func sharedInboxSender(for message: NIP17InboxMessage) -> SharedInboxSender {
        let senderKey = try? Data(hex: message.senderPublicKey)
        return SharedInboxSender(
            publicKey: message.senderPublicKey,
            npub: message.envelope.senderNpub
                ?? senderKey.flatMap { try? Bech32.encode(prefix: "npub", data: $0) },
            name: message.envelope.senderName
        )
    }

    private func sharedInboxDestination() -> (boardID: String, columnID: String?)? {
        guard let selectedBoard else { return nil }
        switch selectedBoard.kind {
        case .week:
            return (selectedBoard.id, nil)
        case .list:
            guard let column = selectedBoard.columns.sorted(by: { $0.order < $1.order }).first else {
                return nil
            }
            return (selectedBoard.id, column.id)
        case .compound:
            guard let child = snapshot.compoundChildBoards(for: selectedBoard.id).first,
                  let column = child.columns.sorted(by: { $0.order < $1.order }).first else {
                return nil
            }
            return (child.id, column.id)
        case .bible:
            return nil
        }
    }

    private func sendSharedTaskAssignmentResponse(
        item: SharedInboxItem,
        status: SharedInboxItemStatus
    ) {
        guard let sourceTaskID = item.task.sourceTaskID,
              let responseStatus = SharedTaskAssignmentStatus(rawValue: status.rawValue),
              responseStatus != .pending else { return }
        let respondedAt = Self.sharedResponseDateFormatter.string(from: Date())
        let senderNpub = identityNpub.nilIfEmpty
        let accountID = identityPublicKey
        let envelope = TaskifyShareEnvelope(
            item: .assignmentResponse(SharedTaskAssignmentResponse(
                taskID: sourceTaskID,
                status: responseStatus,
                respondedAt: respondedAt
            )),
            senderNpub: senderNpub
        )
        Task { [weak self] in
            do {
                guard let self, self.acceptsAccountActivity(accountID),
                      let identity = try? self.outboundIdentity(),
                      let recipientPublicKey = try? Data(hex: item.sender.publicKey) else { return }
                let responseRelayURLs = TaskifyRelayURL.normalizedList(
                    self.directMessageDiscoveryRelayURLs(recipientPublicKey: item.sender.publicKey)
                        + (item.task.relayURLs ?? [])
                )
                guard let deliveryPlan = await self.nip17DeliveryPlan(
                    recipientPublicKey: item.sender.publicKey,
                    discoveryRelayURLs: responseRelayURLs,
                    identity: identity
                ) else { throw NostrDirectMessageError.noRelays }
                guard self.acceptsAccountActivity(accountID) else { return }
                try await self.publishNIP17Envelope(
                    envelope,
                    recipientPublicKey: recipientPublicKey,
                    deliveryPlan: deliveryPlan,
                    identity: identity,
                    recordIDBase: "assignment-response:\(sourceTaskID):\(item.sender.publicKey)"
                )
            } catch {
                guard let self, self.acceptsAccountActivity(accountID) else { return }
                self.errorMessage = "Your response is saved, but Taskify could not queue its delivery yet."
            }
        }
    }

    private func applySyncReport(_ report: TaskSyncReport) {
        // Status reports arrive frequently during initial sync; skip writes when nothing
        // changed so observation doesn't invalidate views for identical values.
        if report.state == .online, syncState != .online {
            republishPendingTasks()
        }
        syncState = report.state
        if relayStatuses != report.relays {
            relayStatuses = report.relays
        }
        if pendingSyncChangeCount != report.queuedChangeCount {
            pendingSyncChangeCount = report.queuedChangeCount
            Task { await refreshPendingPublishRecords() }
        }

        let onlineCount = report.relays.filter { $0.phase == .online }.count
        let activeCount = report.relays.filter {
            $0.phase == .online || $0.phase == .syncing
        }.count
        let relaySummary = report.relays.isEmpty
            ? "No relays configured"
            : "\(onlineCount) of \(report.relays.count) relays synced"

        let newStatus: String
        let newDetail: String
        switch report.state {
        case .stopped:
            newStatus = "Stopped"
            newDetail = relaySummary
        case .connecting:
            newStatus = report.queuedChangeCount > 0
                ? "Connecting • \(report.queuedChangeCount) queued"
                : "Connecting"
            newDetail = activeCount > 0
                ? "\(activeCount) of \(report.relays.count) relays responding"
                : "Contacting \(report.relays.count) relays"
        case .online:
            newStatus = report.queuedChangeCount > 0
                ? "Syncing \(report.queuedChangeCount) change\(report.queuedChangeCount == 1 ? "" : "s")"
                : "Synced"
            newDetail = relaySummary
        case .offline(let message):
            newStatus = report.queuedChangeCount > 0
                ? "Offline • \(report.queuedChangeCount) queued"
                : "Offline"
            newDetail = message
        }
        if syncStatus != newStatus { syncStatus = newStatus }
        if syncDetail != newDetail { syncDetail = newDetail }
    }

    private func synchronizeTask(_ taskID: String, includeDeletionEvent: Bool = false) {
        synchronizeTasks(
            includeDeletionEvent ? [] : [taskID],
            deletionTaskIDs: includeDeletionEvent ? [taskID] : []
        )
    }

    /// Batched counterpart to `synchronizeTask` for callers that touched many tasks at once
    /// (bulk edits, reconciles, recurrence creation). Stamps every task through one local copy —
    /// a single snapshot invalidation instead of one per task — and publishes one board event per
    /// involved board instead of one per task. Peers merge task records by each task event's own
    /// timestamp, so the single board event still carries the same final state the per-task
    /// board events would have.
    private func synchronizeTasks(
        _ taskIDs: [String],
        deletionTaskIDs: [String] = [],
        force: Set<String> = []
    ) {
        guard !taskIDs.isEmpty || !deletionTaskIDs.isEmpty else { return }

        // A deleted task publishes only its tombstone. The tombstone replaces the task at its
        // address on every relay, and every client reads it; a NIP-09 deletion on top doubled
        // each delete, and made strfry refuse the tombstone ("deleted:") when it arrived first.
        // A task whose publishable state matches what relays last saw is skipped (unless still
        // pending from an earlier attempt): whatever asked for it changed nothing another client
        // can see. This is what keeps a settings change from republishing years of tombstones.
        // Stamped tasks are marked pending in the snapshot saved below, before any slow work, so
        // an interrupted publish is sent again (TaskPublishPlanner, C7-1).
        var updated = snapshot
        let stamps = TaskPublishPlanner.stamp(&updated, taskIDs: taskIDs + deletionTaskIDs, force: force)

        if !stamps.isEmpty { snapshot = updated }
        scheduleSave()
        enqueueStampedTasks(stamps)
    }

    private func enqueueStampedTasks(_ stamps: [TaskPublishStamp]) {
        guard !stamps.isEmpty else { return }
        var seenBoardIDs = Set<String>()
        var boardPublishes: [(board: Board, timestamp: Int)] = []
        for stamp in stamps where !seenBoardIDs.contains(stamp.board.id) {
            seenBoardIDs.insert(stamp.board.id)
            boardPublishes.append((stamp.board, nextNostrTimestamp()))
        }

        // Preserve edit order while moving expensive encoding/encryption/signing off
        // MainActor. Await only durable queueing, never a slow relay's delivery window.
        let accountID = identityPublicKey
        let previousPublication = taskPublicationTask
        taskPublicationTask = Task { [syncEngine, weak self] in
            await previousPublication?.value
            do {
                let requests = try await Task.detached(priority: .utility) {
                    try TaskPublishPlanner.publishRequests(stamps: stamps, boardPublishes: boardPublishes)
                }.value
                guard let self, self.acceptsAccountActivity(accountID) else { return }
                try await syncEngine.enqueueForPublish(requests)
                guard self.acceptsAccountActivity(accountID) else { return }
                self.markTasksQueued(stamps, requests: requests)
            } catch {
                guard let self, self.acceptsAccountActivity(accountID) else { return }
                self.errorMessage = "Taskify could not queue these tasks for Nostr sync. It will try again."
                // Nothing was queued: the tasks stay pending and are published again shortly.
                self.schedulePendingTaskRepublish()
            }
        }
    }

    private func markTasksQueued(_ stamps: [TaskPublishStamp], requests: [TaskSyncPublishRequest]) {
        var updated = snapshot
        TaskPublishPlanner.markQueued(&updated, stamps: stamps, events: Self.queuedTaskEvents(requests))
        guard updated != snapshot else { return }
        snapshot = updated
        scheduleSave()
        pendingTaskRepublishAttempt = 0
    }

    private func recordQueuedTaskEvents(_ events: [String: NostrEvent]) {
        var updated = snapshot
        TaskPublishPlanner.recordQueuedEvents(&updated, events: events)
        guard updated != snapshot else { return }
        snapshot = updated
        scheduleSave()
    }

    /// Task id -> the task event queued for it (board events left out).
    private static func queuedTaskEvents(_ requests: [TaskSyncPublishRequest]) -> [String: NostrEvent] {
        Dictionary(
            requests.filter { $0.taskID != "_board" && $0.event.kind == TaskEventCodec.taskEventKind }
                .map { ($0.taskID, $0.event) },
            uniquingKeysWith: { _, last in last }
        )
    }

    /// Publishes tasks stamped but never queued: at launch, on reconnecting and after a failure.
    func republishPendingTasks() {
        let pending = TaskPublishPlanner.pendingTaskIDs(in: snapshot)
        guard !pending.isEmpty else { return }
        synchronizeTasks(pending, force: Set(pending))
    }

    /// 5 s, 15 s, 60 s, then every 5 minutes, as on the PWA.
    private func schedulePendingTaskRepublish() {
        let delays: [Int] = [5, 15, 60, 300]
        let delay = delays[min(pendingTaskRepublishAttempt, delays.count - 1)]
        pendingTaskRepublishAttempt += 1
        pendingTaskRepublishTask?.cancel()
        pendingTaskRepublishTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            guard let self, self.isAccountActive else { return }
            self.republishPendingTasks()
        }
    }

    private func synchronizeTaskifyEvents(_ eventIDs: [String]) {
        let requestedIDs = Set(eventIDs)
        guard !requestedIDs.isEmpty else { return }
        // Generated occurrences are never published: every client generates them from the
        // series seed (`TaskifyEvent.generated`).
        let eventsByBoard = Dictionary(grouping: (snapshot.taskifyEvents ?? []).filter {
            requestedIDs.contains($0.id) && $0.boardID != nil && !$0.isGenerated
        }) { $0.boardID! }

        // Upsert the normalized events through one local copy so a batch of events invalidates
        // the observed snapshot once instead of once per event.
        var updated = snapshot
        var batches: [(board: Board, pairs: [TaskifyCalendarEventPair], boardTimestamp: Int)] = []
        do {
            for (boardID, events) in eventsByBoard {
                guard let board = snapshot.boards.first(where: { $0.id == boardID }) else { continue }
                let boardTimestamp = nextNostrTimestamp()
                var pairs: [TaskifyCalendarEventPair] = []
                for event in events {
                    let pair = try TaskifyCalendarEventCodec.eventPair(
                        event: event,
                        board: board,
                        createdAt: nextNostrTimestamp()
                    )
                    _ = updated.upsertTaskifyEvent(pair.normalizedEvent)
                    pairs.append(pair)
                }
                batches.append((board, pairs, boardTimestamp))
            }
        } catch {
            errorMessage = "Taskify could not prepare these events for Nostr sync."
            scheduleSave()
            return
        }
        if updated != snapshot {
            snapshot = updated
        }
        scheduleSave()
        Task { [syncEngine] in
            do {
                for batch in batches {
                    let boardEvent = try await TaskEventCodec.prepareBoardEvent(
                        board: batch.board,
                        createdAt: batch.boardTimestamp, forOutbox: true
                    )
                    try await syncEngine.publish(boardEvent, board: batch.board, taskID: "_board")
                    for stagedPair in batch.pairs {
                        let pair = try await TaskifyCalendarEventCodec.prepareEventPair(
                            event: stagedPair.normalizedEvent, board: batch.board,
                            createdAt: stagedPair.canonical.createdAt, forOutbox: true
                        )
                        try await syncEngine.publish(
                            pair.canonical,
                            board: batch.board,
                            taskID: "event:\(pair.normalizedEvent.id):canonical"
                        )
                        try await syncEngine.publish(
                            pair.view,
                            board: batch.board,
                            taskID: "event:\(pair.normalizedEvent.id):view"
                        )
                    }
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = "Taskify could not queue these events for Nostr sync."
                }
            }
        }
    }

    /// Publishes tombstones to every source board before publishing newer versions to the target
    /// board. The target timestamps are deliberately allocated last so relay replay and clients
    /// that merge Taskify events globally by ID always prefer the moved event over its tombstone.
    private func synchronizeTaskifyEventMove(
        sourceEvents: [TaskifyEvent],
        targetEventIDs: [String]
    ) {
        typealias Batch = (
            board: Board,
            pairs: [TaskifyCalendarEventPair],
            boardTimestamp: Int
        )
        let requestedTargetIDs = Set(targetEventIDs)
        guard !sourceEvents.isEmpty, !requestedTargetIDs.isEmpty else {
            synchronizeTaskifyEvents(targetEventIDs)
            return
        }

        var updated = snapshot
        var sourceBatches: [Batch] = []
        var targetBatches: [Batch] = []
        do {
            let sourceByBoard = Dictionary(grouping: sourceEvents.compactMap {
                event -> TaskifyEvent? in
                // A generated occurrence was never published on the source board.
                guard event.boardID != nil, !event.isGenerated else { return nil }
                var tombstone = event
                tombstone.deleted = true
                tombstone.lastEditedBy = identityPublicKey.nilIfEmpty ?? tombstone.lastEditedBy
                return tombstone
            }) { $0.boardID! }
            for (boardID, events) in sourceByBoard {
                guard let board = snapshot.boards.first(where: { $0.id == boardID }) else { continue }
                let boardTimestamp = nextNostrTimestamp()
                let pairs = try events.map {
                    try TaskifyCalendarEventCodec.eventPair(
                        event: $0,
                        board: board,
                        createdAt: nextNostrTimestamp()
                    )
                }
                sourceBatches.append((board, pairs, boardTimestamp))
            }

            let targetByBoard = Dictionary(grouping: (snapshot.taskifyEvents ?? []).filter {
                requestedTargetIDs.contains($0.id) && $0.boardID != nil && !$0.isGenerated
            }) { $0.boardID! }
            for (boardID, events) in targetByBoard {
                guard let board = snapshot.boards.first(where: { $0.id == boardID }) else { continue }
                let boardTimestamp = nextNostrTimestamp()
                var pairs: [TaskifyCalendarEventPair] = []
                for event in events {
                    let pair = try TaskifyCalendarEventCodec.eventPair(
                        event: event,
                        board: board,
                        createdAt: nextNostrTimestamp()
                    )
                    _ = updated.upsertTaskifyEvent(pair.normalizedEvent)
                    pairs.append(pair)
                }
                targetBatches.append((board, pairs, boardTimestamp))
            }
        } catch {
            errorMessage = "Taskify could not prepare this event move for Nostr sync."
            scheduleSave()
            return
        }

        if updated != snapshot {
            snapshot = updated
        }
        scheduleSave()
        let batches = sourceBatches + targetBatches
        Task { [syncEngine] in
            do {
                for batch in batches {
                    let boardEvent = try await TaskEventCodec.prepareBoardEvent(
                        board: batch.board,
                        createdAt: batch.boardTimestamp, forOutbox: true
                    )
                    try await syncEngine.publish(boardEvent, board: batch.board, taskID: "_board")
                    for stagedPair in batch.pairs {
                        let pair = try await TaskifyCalendarEventCodec.prepareEventPair(
                            event: stagedPair.normalizedEvent, board: batch.board,
                            createdAt: stagedPair.canonical.createdAt, forOutbox: true
                        )
                        try await syncEngine.publish(
                            pair.canonical,
                            board: batch.board,
                            taskID: "event:\(pair.normalizedEvent.id):canonical"
                        )
                        try await syncEngine.publish(
                            pair.view,
                            board: batch.board,
                            taskID: "event:\(pair.normalizedEvent.id):view"
                        )
                    }
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = "Taskify could not queue this event move for Nostr sync."
                }
            }
        }
    }

    private func maintainTaskifyEventRecurrenceWindow(now: Date = Date()) {
        // Same `didSet` trap as `reconcileFastingReminders`: mutate a copy, write back only
        // when the recurrence window actually moved.
        var updated = snapshot
        let changes = updated.ensureTaskifyEventRecurrenceWindow(now: now)
        if updated != snapshot {
            snapshot = updated
        }
        guard !changes.allEventIDs.isEmpty else { return }
        synchronizeTaskifyEvents(changes.allEventIDs)
        refreshNotifications(requestPermission: false)
    }

    private static func taskifyDateValue(_ date: Date) -> String {
        let components = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }

    private static func taskifyISOValue(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private func synchronizeTaskMove(
        _ taskID: String,
        sourceTask: TaskItem,
        sourceBoard: Board
    ) {
        guard let index = snapshot.tasks.firstIndex(where: { $0.id == taskID }),
              let targetBoard = snapshot.boards.first(where: { $0.id == snapshot.tasks[index].boardID }) else {
            scheduleSave()
            return
        }

        let sourceTombstoneTimestamp = nextNostrTimestamp()
        let targetTimestamp = nextNostrTimestamp()
        snapshot.tasks[index].nostrUpdatedAt = targetTimestamp
        let targetTask = snapshot.tasks[index]
        var sourceTombstone = sourceTask
        sourceTombstone.deleted = true
        sourceTombstone.lastEditedBy = identityPublicKey.nilIfEmpty ?? sourceTombstone.lastEditedBy
        scheduleSave()

        Task { [syncEngine] in
            do {
                let sourceBoardEvent = try await TaskEventCodec.prepareBoardEvent(
                    board: sourceBoard,
                    createdAt: sourceTombstoneTimestamp, forOutbox: true
                )
                try await syncEngine.publish(
                    sourceBoardEvent,
                    board: sourceBoard,
                    taskID: "_board"
                )
                let sourceTaskEvent = try await TaskEventCodec.prepareTaskEvent(
                    task: sourceTombstone,
                    board: sourceBoard,
                    createdAt: sourceTombstoneTimestamp, forOutbox: true
                )
                try await syncEngine.publish(
                    sourceTaskEvent,
                    board: sourceBoard,
                    taskID: sourceTombstone.id
                )

                let targetBoardEvent = try await TaskEventCodec.prepareBoardEvent(
                    board: targetBoard,
                    createdAt: targetTimestamp, forOutbox: true
                )
                try await syncEngine.publish(
                    targetBoardEvent,
                    board: targetBoard,
                    taskID: "_board"
                )
                let targetTaskEvent = try await TaskEventCodec.prepareTaskEvent(
                    task: targetTask,
                    board: targetBoard,
                    createdAt: targetTimestamp, forOutbox: true
                )
                try await syncEngine.publish(
                    targetTaskEvent,
                    board: targetBoard,
                    taskID: targetTask.id
                )
                await MainActor.run {
                    self.recordQueuedTaskEvents([targetTask.id: targetTaskEvent])
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = "Taskify could not queue this task move for Nostr sync."
                }
            }
        }
    }

    private func publishBoard(_ board: Board) {
        scheduleAccountBackupPublish()
        let timestamp = nextNostrTimestamp()
        Task { [syncEngine] in
            do {
                let event = try await TaskEventCodec.prepareBoardEvent(board: board, createdAt: timestamp, forOutbox: true)
                try await syncEngine.publish(event, board: board, taskID: "_board")
            } catch {
                await MainActor.run {
                    self.errorMessage = "Taskify could not queue this board for Nostr sync."
                }
            }
        }
    }

    func nextNostrTimestamp() -> Int {
        lastNostrCreatedAt = EventVersion.nextCreatedAt(
            now: Int(Date().timeIntervalSince1970),
            previous: lastNostrCreatedAt
        )
        return lastNostrCreatedAt
    }

    private func nextNostrTimestamp(after timestamp: Int) -> Int {
        lastNostrCreatedAt = max(lastNostrCreatedAt, timestamp)
        return nextNostrTimestamp()
    }

    @ObservationIgnored private var shareRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var shareRefreshing = false
    @ObservationIgnored private var shareSeenMessages: Set<String>?

    func scheduleShareRefresh() {
        shareRefreshTask?.cancel()
        shareRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            await self?.refreshShareState()
        }
    }

    /// Boards the share sheet offers for a new task, by name, the default first (C10-6).
    private func shareTaskBoardNames() -> [String] {
        let tasks = tasksSnapshot
        var names: [String] = []
        if let defaultName = TaskifyAddTaskDestination.resolve(in: tasks, requestedBoardName: nil)?.boardName {
            names.append(defaultName)
        }
        for board in TaskifyAddTaskDestination.namedBoards(in: tasks)
        where [.week, .list, .compound].contains(board.kind) && !names.contains(board.name) {
            names.append(board.name)
        }
        return names
    }

    /// Adds the tasks saved from the share sheet (C10-6). Each draft's files are uploaded and
    /// attached, the task is added and published like one made in the app, and the draft goes.
    /// A draft whose upload fails stays for the next run; its task id is fixed, so a draft
    /// interrupted after its task was added is only removed.
    func importSharedTaskDrafts() async {
#if os(iOS)
        guard !isLoading, !isImportingSharedTaskDrafts else { return }
        let drafts = ShareTaskDraftStore.all()
        guard !drafts.isEmpty else { return }
        isImportingSharedTaskDrafts = true
        defer { isImportingSharedTaskDrafts = false }
        for draft in drafts {
            guard draft.account == identityPublicKey else {
                ShareTaskDraftStore.remove(draft)
                continue
            }
            if task(withID: draft.taskID) != nil {
                ShareTaskDraftStore.remove(draft)
                continue
            }
            let tasks = tasksSnapshot
            guard let destination = TaskifyAddTaskDestination.resolve(in: tasks, requestedBoardName: draft.boardName)
                    ?? TaskifyAddTaskDestination.resolve(in: tasks, requestedBoardName: nil),
                  let board = board(withID: destination.boardID) else { continue }
            var documents: [TaskDocument] = []
            do {
                for file in draft.files {
                    documents.append(try await TaskAttachmentUploadService.shared.uploadDocument(
                        fileURL: ShareTaskDraftStore.fileURL(file, of: draft),
                        name: file.name,
                        mimeType: file.mimeType,
                        boardID: board.effectiveNostrBoardID,
                        identity: cachedIdentity,
                        settingsDefaults: accountDefaults
                    ))
                }
            } catch {
                continue
            }
            guard acceptsAccountActivity(draft.account) else { continue }
            guard task(withID: draft.taskID) == nil else {
                ShareTaskDraftStore.remove(draft)
                continue
            }
            let added = addDetailedTask(
                id: draft.taskID, title: draft.title, note: draft.note,
                boardID: destination.boardID, columnID: destination.columnID,
                dueDate: destination.dueDate, dueDateEnabled: destination.dueDate != nil,
                dueTimeEnabled: false, dueTimeZone: nil, urgent: false, priority: nil,
                subtasks: [], recurrence: nil, reminders: [], reminderTime: nil,
                images: [], documents: documents
            )
            if added != nil { ShareTaskDraftStore.remove(draft) }
        }
#endif
    }

    func refreshShareState(retry: Bool = false) async {
        guard !isLoading, let identity = try? activeIdentity() else { return }
        do {
            let old = try? ShareTransferStore.account()
            if old?.publicKey != identity.publicKeyHex {
#if os(iOS)
                TaskifyShareSuggestions.clear()
#endif
                ShareTransferStore.clearAccount()
#if os(iOS)
                TaskifyShareIdentity.clear()
#endif
                shareSeenMessages = nil
                for job in ShareTransferStore.all() {
#if os(iOS)
                    TaskifyShareUploadSession.cancel(job)
#endif
                    ShareTransferStore.remove(job.id)
                }
            }
#if os(iOS)
            try TaskifyShareIdentity.save(identity)
#endif
            let contacts = Dictionary((snapshot.contacts ?? []).map { ($0.publicKey, $0) }, uniquingKeysWith: { first, _ in first })
            let history = snapshot.directMessageHistory
            var peers = Set(contacts.keys)
            peers.formUnion(history.filter { $0.groupID == nil }.map(\.peerPublicKey))
            peers.insert(identity.publicKeyHex)
            var recipients = peers.compactMap { peer -> ShareRecipient? in
                guard NostrPublicKey.parse(peer) != nil else { return nil }
                let contact = contacts[peer]
                return ShareRecipient(id: peer, name: peer == identity.publicKeyHex ? "Note to Self" : contact?.displayName ?? String(peer.prefix(12)),
                    members: [peer], isGroup: false,
                    discoveryRelays: TaskifyRelayURL.normalizedList((contact?.relayURLs ?? []) + nip17DiscoveryRelayURLs))
            }
            recipients += snapshot.groupConversations.filter { !snapshot.hasLeftDirectMessageGroup($0.groupID) }.map { group in
                ShareRecipient(id: group.groupID, name: group.displayName, members: group.memberPublicKeys, isGroup: true,
                    discoveryRelays: TaskifyRelayURL.normalizedList(group.memberPublicKeys.flatMap { contacts[$0]?.relayURLs ?? [] } + nip17DiscoveryRelayURLs))
            }
            let latest = Dictionary(history.map { ($0.groupID ?? $0.peerPublicKey, $0.createdAt) }, uniquingKeysWith: max)
            recipients.sort {
                if latest[$0.id, default: 0] != latest[$1.id, default: 0] { return latest[$0.id, default: 0] > latest[$1.id, default: 0] }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            let account = ShareAccount(publicKey: identity.publicKeyHex, recipients: recipients,
                server: TaskifyMediaServerSettings.configuredEntry(defaults: accountDefaults),
                senderRelays: effectiveNIP17InboxRelayURLs,
                taskBoards: shareTaskBoardNames(), chatAttachmentRetention: chatAttachmentRetention)
            if account != old { try ShareTransferStore.saveAccount(account) }
#if os(iOS)
            for removed in old?.recipients ?? [] where !recipients.contains(where: { $0.id == removed.id }) {
                TaskifyShareSuggestions.remove(account: identity.publicKeyHex, recipient: removed)
            }
#endif
            let ids = Set(history.map(\.rumorEventID))
#if os(iOS)
            if let seen = shareSeenMessages {
                let new = history.filter { !seen.contains($0.rumorEventID) }
                var donated = Set<String>()
                for message in new.reversed() {
                    let id = message.groupID ?? message.peerPublicKey
                    if donated.insert(id).inserted, let recipient = recipients.first(where: { $0.id == id }) {
                        TaskifyShareSuggestions.donate(account: account.publicKey, recipient: recipient, incoming: message.isIncoming)
                    }
                }
            }
#endif
            shareSeenMessages = ids
            // Account/recipient exports above must stay current even while another
            // refresh is awaiting a slow upload or relay acknowledgement.
            guard !shareRefreshing else { return }
            shareRefreshing = true
            defer { shareRefreshing = false }
            for input in ShareTransferStore.all() {
                guard identityPublicKey == identity.publicKeyHex else { return }
                if input.account != account.publicKey || !recipients.contains(where: { $0.id == input.recipient.id && $0.members == input.recipient.members })
                    || input.createdAt < Date().addingTimeInterval(-48 * 3_600) {
#if os(iOS)
                    TaskifyShareUploadSession.cancel(input)
#endif
                    ShareTransferStore.remove(input.id)
                    continue
                }
#if os(iOS)
                if retry { await TaskifyShareUploadSession.retry(input) }
#endif
                guard identityPublicKey == identity.publicKeyHex else { return }
                let job = (try? ShareTransferStore.load(input.id)) ?? input
                let messages = job.messages
                if !messages.isEmpty {
                    if let updated = snapshot.reconcilingSharedMessages(messages) {
                        // Mutating `snapshot` even for a duplicate fires didSet. That
                        // scheduled another share refresh 500 ms later, indefinitely
                        // while a partial delivery remained in the share queue.
                        snapshot = updated
                        scheduleSave()
                    }
                    if job.state == "sent" {
                        // Persist even an unchanged receipt before consuming it: a
                        // previous save may have failed after its in-memory merge.
                        try await store.save(snapshot)
                        noteStoreWritten(snapshot)
                        ShareTransferStore.remove(job.id)
                    }
                }
                if retry, job.state == "failed" { errorMessage = "A shared item is waiting to send: \(job.error ?? "Please try again when connected.")" }
            }
        } catch {
            // Missing share provisioning must not prevent normal app use.
            if retry { errorMessage = "Sharing is unavailable: \(error.localizedDescription)" }
        }
    }

    func scheduleSave(immediate: Bool = false) {
        saveImmediatelyPending = saveImmediatelyPending || immediate
        let skipDebounce = saveImmediatelyPending
        saveTask?.cancel()
        saveTask = Task { [store, weak self] in
            // Debounce before snapshotting: initial sync calls this once per merged event,
            // and encoding the full snapshot each time is wasted work. Sleeping first (and
            // reading `snapshot` only after) collapses a burst into one save of the final state.
            if !skipDebounce { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled, let self else { return }
            guard self.isAccountActive, !self.restoringBackup, !self.isLoading else { return }
            // Never write over a change the widget or a shortcut made since our last write.
            await self.absorbExternalStoreChanges()
            guard !Task.isCancelled else { return }
            self.saveImmediatelyPending = false
            let snapshotToSave = self.snapshot
            do {
                let written = try await store.save(snapshotToSave)
                await MainActor.run {
                    self.noteStoreWritten(snapshotToSave)
                    // Widgets show tasks only; a chat or inbox change need not wake them.
                    if written.contains(.tasks) {
                        self.scheduleWidgetReload()
                        self.scheduleSearchIndexUpdate()
                    }
                }
            } catch JSONTaskStore.StoreError.changedExternally {
                if !Task.isCancelled { self.scheduleSave() }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.errorMessage = "Taskify could not save the latest change."
                }
            }
        }
    }

    /// WidgetKit reloads are an XPC round trip that wakes every widget extension, and this
    /// fires after every completed save — dozens of times across a relay-replay burst. A short
    /// trailing debounce keeps the same freshness (widgets still refresh ~seconds after the last
    /// change) while collapsing the burst into one reload. `persistImmediately` deliberately
    /// reloads directly: it runs right before background suspension, where a delayed reload
    /// could be dropped and leave a widget stale for up to an hour.
    /// Spotlight's copy of the open tasks follows saves the same way, debounced (C10-7).
    private func scheduleSearchIndexUpdate() {
#if os(iOS) || os(macOS)
        searchIndexTask?.cancel()
        searchIndexTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled, let self else { return }
            guard self.isAccountActive else { return }
            searchIndexTask = nil
            let items = TaskifySpotlightIndex.items(in: tasksSnapshot)
            await TaskifySpotlightIndexer.shared.update(with: items, accountID: identityPublicKey)
        }
#endif
    }

    private func scheduleWidgetReload() {
        guard mirrorsPrimaryDeviceTaskSettings else { return }
        widgetReloadTask?.cancel()
        widgetReloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled, let self else { return }
            guard self.isAccountActive else { return }
            widgetReloadTask = nil
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    private func persistImmediately(retry: Bool = true) async {
        guard !restoringBackup, !isLoading else { return }
        saveTask?.cancel()
        saveTask = nil
        await absorbExternalStoreChanges()
        saveTask?.cancel()
        saveTask = nil
        let snapshotToSave = snapshot
        saveImmediatelyPending = false
        do {
            try await store.save(snapshotToSave)
            noteStoreWritten(snapshotToSave)
            if mirrorsPrimaryDeviceTaskSettings {
                WidgetCenter.shared.reloadAllTimelines()
            }
        } catch JSONTaskStore.StoreError.changedExternally where retry {
            await persistImmediately(retry: false)
        } catch {
            errorMessage = "Taskify could not save the latest change."
        }
    }

    /// Mac's quit path: await in-flight task-publication preparation, then save the durable local
    /// snapshot before the app terminates. Does not wait for relay acknowledgement — the sync
    /// engine's outbox picks up unsent events on next launch. Returns whether the local save
    /// succeeded so a failed save can cancel termination instead of losing the change.
    func persistBeforeTermination() async -> Bool {
        guard !isLoading, !restoringBackup else { return false }
        await taskPublicationTask?.value
        saveTask?.cancel()
        saveTask = nil
        await absorbExternalStoreChanges()
        saveTask?.cancel()
        saveTask = nil
        let snapshotToSave = snapshot
        saveImmediatelyPending = false
        do {
            try await store.save(snapshotToSave)
            noteStoreWritten(snapshotToSave)
            return true
        } catch {
            errorMessage = "Taskify could not save the latest change."
            return false
        }
    }

    private var accountBackupRelayURLs: [String] {
        guard let baseline = accountBackupBaseline else { return [] }
        return baseline.defaultRelayURLs.isEmpty
            ? appRelays
            : baseline.defaultRelayURLs
    }

    private var nip17DiscoveryRelayURLs: [String] {
        TaskifyRelayURL.normalizedList(
            appRelays + snapshot.boards.flatMap(\.syncRelayURLs)
        )
    }

    /// Listen on configured fallback relays until an inbox preference is available, so
    /// discovery or publication failures do not prevent accounts without a list receiving DMs.
    var effectiveNIP17InboxRelayURLs: [String] {
        nip17InboxRelayURLs.isEmpty
            ? TaskifyRelayURL.normalizedList(appRelays)
            : nip17InboxRelayURLs
    }

    /// Existing Taskify users predate the native kind-10050 publisher. Preserve their configured
    /// relay choice, but only bootstrap a preference when the account has no signed list already;
    /// never overwrite another NIP-17 client's valid preference during startup.
    func ensureNIP17InboxRelayPreference() async {
        guard let identity = cachedIdentity else { return }
        let advertised = await NIP17InboxRelayResolver.resolveAdvertised(
            recipientPublicKey: identity.publicKeyHex,
            discoveryRelayURLs: nip17DiscoveryRelayURLs
        )
        if !advertised.isEmpty {
            guard advertised != nip17InboxRelayURLs else { return }
            nip17InboxRelayURLs = advertised
            reconfigureSync()
            return
        }

        do {
            try await updateNIP17InboxRelayPreference(appRelays, identity: identity)
        } catch {
            #if DEBUG
            print("Taskify could not publish its NIP-17 inbox preference: \(error.localizedDescription)")
            #endif
        }
    }

    /// Single mutation point for inbox preferences, including the DM-push toggle. APNs device
    /// registration remains an authenticated HTTPS concern; only standard relay URLs are
    /// published to Nostr.
    func updateNIP17InboxRelayPreference(_ relayURLs: [String]) async throws {
        let identity = try activeIdentity()
        try await updateNIP17InboxRelayPreference(relayURLs, identity: identity)
    }

    private func updateNIP17InboxRelayPreference(
        _ relayURLs: [String],
        identity: NostrIdentity
    ) async throws {
        let inboxRelays = TaskifyRelayURL.normalizedList(relayURLs)
        guard !inboxRelays.isEmpty else { throw NostrDirectMessageError.noRelays }
        let publicationRelays = TaskifyRelayURL.normalizedList(
            nip17DiscoveryRelayURLs + nip17InboxRelayURLs + inboxRelays
        )
        let timestamp = nextNostrTimestamp()
        let event = try await TaskifyRelayProofOfWork.prepare(difficulty: 0) {
            try NIP17InboxRelayPreference.event(
            identity: identity,
            relayURLs: inboxRelays,
            createdAt: timestamp
        )
        }
        try await syncEngine.publish(
            event,
            relayURLs: publicationRelays,
            outboxScope: Self.nip17PreferencesOutboxScope,
            recordID: "kind-10050"
        )
        nip17InboxRelayURLs = inboxRelays
        reconfigureSync()
    }

    enum NIP17InboxRelayChangeResult: Equatable {
        case changed
        case invalidURL
        case duplicate
        case lastRelay
        case pushRelayLocked
        case failed(String)
    }

    /// Adds a relay to the account's published NIP-17 inbox relay list — the list other clients
    /// resolve to know where to deliver this account's direct messages.
    func addNIP17InboxRelay(_ relayURL: String) async -> NIP17InboxRelayChangeResult {
        guard let normalized = TaskifyRelayURL.normalize(relayURL) else { return .invalidURL }
        guard !nip17InboxRelayURLs.contains(normalized) else { return .duplicate }
        do {
            try await updateNIP17InboxRelayPreference(nip17InboxRelayURLs + [normalized])
            return .changed
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Refuses to remove the DM-push gateway relay while push is enabled (the gateway learns
    /// about new direct messages through the `#p` subscription on that relay) and the last
    /// remaining relay (an empty inbox list leaves direct messages nowhere to arrive).
    func removeNIP17InboxRelay(_ relayURL: String) async -> NIP17InboxRelayChangeResult {
        guard let normalized = TaskifyRelayURL.normalize(relayURL) else { return .invalidURL }
        guard nip17InboxRelayURLs.contains(normalized) else { return .invalidURL }
        if dmPushEnabled,
           normalized == (TaskifyRelayURL.normalize(dmPushRelayURL) ?? dmPushRelayURL) {
            return .pushRelayLocked
        }
        guard nip17InboxRelayURLs.count > 1 else { return .lastRelay }
        do {
            try await updateNIP17InboxRelayPreference(
                nip17InboxRelayURLs.filter { $0 != normalized }
            )
            return .changed
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// The settings screen can resolve the advertised inbox relay list when it opens before the
    /// lazy startup resolution has run.
    func resolveNIP17InboxRelayPreferenceIfNeeded() async {
        if nip17InboxRelayURLs.isEmpty {
            await ensureNIP17InboxRelayPreference()
        }
    }

    func nip17DeliveryPlan(
        recipientPublicKey: String,
        discoveryRelayURLs: [String],
        identity: NostrIdentity
    ) async -> NIP17DeliveryPlan? {
        async let recipientRelays = NIP17InboxRelayResolver.resolve(
            recipientPublicKey: recipientPublicKey,
            discoveryRelayURLs: discoveryRelayURLs
        )
        if nip17InboxRelayURLs.isEmpty {
            await ensureNIP17InboxRelayPreference()
        }
        return NIP17RelayRouting.deliveryPlan(
            recipientInboxRelayURLs: await recipientRelays,
            senderInboxRelayURLs: effectiveNIP17InboxRelayURLs
        )
    }

    func outboundIdentity() throws -> NostrIdentity {
        try activeIdentity()
    }

    /// Relay discovery for one peer is intentionally scoped to that peer. The previous global
    /// shared-inbox union grew with every contact and conversation, causing a DM to query and
    /// publish to relays that had no relationship to its recipient.
    func directMessageDiscoveryRelayURLs(
        recipientPublicKey: String,
        groupID: String? = nil
    ) -> [String] {
        let recipient = NostrPublicKey.parse(recipientPublicKey)?.hexString ?? recipientPublicKey
        let contactRelays = nostrContact(publicKey: recipient)?.relayURLs ?? []
        let rememberedRelays: [String]
        if let groupID {
            rememberedRelays = chatSnapshot.directMessageHistory.lazy
                .filter { $0.groupID == groupID || $0.senderPublicKey == recipientPublicKey }
                .flatMap { $0.relayURLs ?? [] }
        } else {
            rememberedRelays = directMessages(with: recipient).flatMap { $0.relayURLs ?? [] }
        }
        return TaskifyRelayURL.normalizedList(
            contactRelays + rememberedRelays + appRelays
        )
    }

    /// Starts relay discovery when a conversation opens so a cold contact lookup usually
    /// finishes while the user is reading or typing rather than after they tap Send.
    func prepareDirectMessageRecipient(_ recipientValue: String) async {
#if DEBUG
        if ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_CHAT_FIXTURE"] == "1" {
            if ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_CHAT_ARRIVALS_ON_STARTUP"] != "1" {
                await receiveChatUITestMessagesIfRequested(peer: recipientValue)
            }
            return
        }
#endif
        guard snapshot.groupConversation(id: recipientValue) == nil,
              let publicKey = NostrPublicKey.parse(recipientValue) else { return }
        let recipient = publicKey.hexString
        let discoveryRelays = directMessageDiscoveryRelayURLs(
            recipientPublicKey: recipient
        )
        guard !discoveryRelays.isEmpty else { return }
        _ = await NIP17InboxRelayResolver.resolve(
            recipientPublicKey: recipient,
            discoveryRelayURLs: discoveryRelays
        )
    }

    @discardableResult
    private func publishNIP17Envelope(
        _ envelope: TaskifyShareEnvelope,
        recipientPublicKey: Data,
        deliveryPlan: NIP17DeliveryPlan,
        identity: NostrIdentity,
        recordIDBase: String? = nil
    ) async throws -> NIP17GiftWrapPair {
        let createdAt = nextNostrTimestamp()
        let (pair, recipientKey, senderKey) = try await TaskifyRelayProofOfWork.prepare(difficulty: 0) {
            let recipientKey = try NostrIdentity.generate()
            let senderKey = try NostrIdentity.generate()
            let pair = try NIP17GiftWrap.wrapPair(
                envelope: envelope,
                sender: identity,
                recipientPublicKey: recipientPublicKey,
                createdAt: createdAt,
                recipientEphemeralIdentity: recipientKey,
                senderEphemeralIdentity: senderKey
            )
            return (pair, try NIP17GiftWrap.encryptOutboxKey(recipientKey, sender: identity),
                    try NIP17GiftWrap.encryptOutboxKey(senderKey, sender: identity))
        }
        let base = recordIDBase ?? pair.rumor.id
        let allDeliveryRelays = TaskifyRelayURL.normalizedList(
            deliveryPlan.senderRelayURLs + deliveryPlan.recipientRelayURLs
        )
        let expiresAt = Date().addingTimeInterval(48 * 60 * 60)
        try await syncEngine.enqueueForPublish([
            TaskSyncRelayPublishRequest(
                event: pair.recipientWrap,
                relayURLs: deliveryPlan.recipientRelayURLs,
                outboxScope: Self.sharedInboxOutboxScope,
                recordID: "\(base):recipient",
                acknowledgementPolicy: .firstRelay,
                expiresAt: expiresAt,
                encryptedProofOfWorkKey: recipientKey
            ),
            TaskSyncRelayPublishRequest(
                event: pair.senderWrap,
                relayURLs: deliveryPlan.senderRelayURLs,
                outboxScope: Self.sharedInboxOutboxScope,
                recordID: "\(base):sender",
                acknowledgementPolicy: .firstRelay,
                expiresAt: expiresAt,
                encryptedProofOfWorkKey: senderKey
            ),
        ])
        let boards = snapshot.boardsForSync
        Task { [syncEngine] in
            await syncEngine.configure(
                boards: boards,
                auxiliaryRelayURLs: allDeliveryRelays,
                inboxPublicKey: identity.publicKeyHex,
                inboxRelayURLs: deliveryPlan.senderRelayURLs
            )
        }
        return pair
    }

    /// Relays used for everything that is not board sync: the shared inbox, direct messages,
    /// shared tasks and invites. Rooted on the app relay set, plus whatever relays the people
    /// and shares involved have told us to use.
    var sharedInboxRelayURLs: [String] {
        TaskifyRelayURL.normalizedList(
            appRelays
                + nip17InboxRelayURLs
                + accountBackupRelayURLs
                + (snapshot.sharedInboxItems ?? []).flatMap { $0.task.relayURLs ?? [] }
                + (snapshot.sharedContactInboxItems ?? []).flatMap { $0.contact.relayURLs ?? [] }
                + (snapshot.sharedCalendarInviteItems ?? []).flatMap { $0.event.relayURLs ?? [] }
                + (snapshot.sharedTaskRecipients ?? []).flatMap(\.relayURLs)
                + (snapshot.contacts ?? []).flatMap(\.relayURLs)
                + (snapshot.directMessages ?? []).flatMap { $0.relayURLs ?? [] }
        )
    }

    private var contactsSyncRelayURLs: [String] {
        TaskifyRelayURL.normalizedList(
            appRelays
                + accountBackupRelayURLs
        )
    }

    /// Runs the slow half of a contact edit after the local snapshot is already visible and
    /// durable. Bursts of edits coalesce; every pass rereads the current snapshot and relay
    /// configuration instead of publishing a stale list captured by the first tap. A refresh
    /// never applies a list older than the local edit clock, so it cannot undo the edit.
    private func scheduleContactSync() {
        contactPublishTask?.cancel()
        contactPublishTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            await self.reconcileAndEnrichContacts()
            guard !Task.isCancelled else { return }
            self.contactPublishTask = nil
        }
    }

    private func reconcileAndEnrichContacts() async {
        guard let identity = try? activeIdentity() else { return }
        let relays = contactsSyncRelayURLs
        guard !relays.isEmpty else { return }
        let generation = contactMutationGeneration
        isRefreshingContacts = true
        defer {
            isRefreshingContacts = false
            lastContactRefreshAt = Date()
        }

        // Fetch the latest encrypted list without applying it through the generic refresh path.
        // The local deltas recorded by save/delete are replayed over the fetched list, then the
        // result is published and committed together. That keeps an edit made while this pass
        // was in flight instead of replacing the optimistic local snapshot with stale relay data.
        let candidates = await NostrContactFinder.findPrivateListCandidates(
            publicKey: identity.publicKeyHex,
            relayURLs: relays,
            fetcher: syncEngine
        )
        guard acceptsAccountActivity(identity.publicKeyHex), !Task.isCancelled else { return }
        let decodedList: NIP51ContactList? = await Task.detached(priority: .utility) {
            for event in candidates {
                if let list = try? NIP51ContactListContract.decode(event: event, identity: identity) {
                    return list
                }
            }
            return nil
        }.value
        guard acceptsAccountActivity(identity.publicKeyHex), !Task.isCancelled else { return }

        var merged = snapshot
        if let decodedList,
           decodedList.eventCreatedAt >= (merged.contactsListUpdatedAt ?? 0) {
            // A relay list is a complete snapshot, including removals. Rebuild from it while
            // preserving the profiles this device already cached, then replay only local
            // mutations made since the fetch began.
            let existingProfiles = Dictionary(
                (merged.contacts ?? []).compactMap { contact in
                    contact.profile.map { (contact.publicKey, $0) }
                },
                uniquingKeysWith: { first, _ in first }
            )
            merged.contacts = decodedList.contacts.map { remote in
                var contact = remote
                contact.profile = existingProfiles[remote.publicKey]
                return contact
            }
            merged.contactsListUpdatedAt = decodedList.eventCreatedAt
            merged.contactsListExtraTags = decodedList.extraTags
            lastNostrCreatedAt = max(lastNostrCreatedAt, decodedList.eventCreatedAt)
        }
        for deleted in pendingContactDeletions {
            _ = merged.removeContact(publicKeyValue: deleted, updatedAt: merged.contactsListUpdatedAt ?? 0)
        }
        for contact in pendingContactUpserts.values {
            _ = merged.upsertContact(
                publicKeyValue: contact.publicKey,
                relayURLs: contact.relayURLs,
                petname: contact.petname,
                updatedAt: merged.contactsListUpdatedAt ?? 0
            )
        }

        let contacts = merged.contacts ?? []
        let fallback = TaskifyRelayURL.normalizedList(relays + contacts.flatMap(\.relayURLs))
        let discoveryCandidates = contacts.filter { $0.relayURLs.isEmpty }.prefix(12)
        let discovered = await withTaskGroup(
            of: (String, [String]).self,
            returning: [String: [String]].self
        ) { group in
            for contact in discoveryCandidates {
                group.addTask {
                    let relays = await NIP17InboxRelayResolver.resolve(
                        recipientPublicKey: contact.publicKey,
                        discoveryRelayURLs: fallback
                    )
                    return (contact.publicKey, relays)
                }
            }
            var result: [String: [String]] = [:]
            for await (publicKey, relayURLs) in group {
                result[publicKey] = relayURLs
            }
            return result
        }
        guard acceptsAccountActivity(identity.publicKeyHex), !Task.isCancelled else { return }
        if let current = merged.contacts {
            merged.contacts = current.map { contact in
                guard let relays = discovered[contact.publicKey], !relays.isEmpty else {
                    return contact
                }
                var enriched = contact
                enriched.relayURLs = relays
                return enriched
            }
        }

        // Do not advance the local edit clock before publishing: a remote NIP-51 event that is
        // one second newer than the last accepted local event must still be mergeable. The
        // published timestamp itself is monotonic and persisted in the snapshot.
        let publishedAt = nextNostrTimestamp(after: merged.contactsListUpdatedAt ?? 0)
        merged.contactsListUpdatedAt = publishedAt
        snapshot = merged
        scheduleSave(immediate: true)
        try? await enqueueContactsPublication(
            identity: identity,
            createdAt: publishedAt,
            contacts: merged.contacts ?? []
        )
        if generation == contactMutationGeneration {
            pendingContactUpserts.removeAll()
            pendingContactDeletions.removeAll()
        }
        contactSyncStatus = "Contacts synced privately"

        let profiles = await NostrContactFinder.profiles(
            publicKeys: contacts.map(\.publicKey),
            relayURLs: TaskifyRelayURL.normalizedList(
                relays + (snapshot.contacts ?? []).flatMap(\.relayURLs)
            ),
            fetcher: syncEngine
        )
        guard acceptsAccountActivity(identity.publicKeyHex), !Task.isCancelled else { return }
        if snapshot.applyContactProfiles(profiles) { scheduleSave() }
    }

    private func enqueueContactsPublication(
        identity: NostrIdentity,
        createdAt: Int,
        contacts: [NostrContact]
    ) async throws {
        let relays = contactsSyncRelayURLs
        guard !relays.isEmpty else { throw NostrContactDirectoryError.noRelays }
        let extraTags = snapshot.contactsListExtraTags ?? []
        let event = try await TaskifyRelayProofOfWork.prepare(difficulty: 0) {
            try NIP51ContactListContract.event(
                contacts: contacts,
                identity: identity,
                createdAt: createdAt,
                extraTags: extraTags
            )
        }
        guard acceptsAccountActivity(identity.publicKeyHex) else {
            throw AppModelAccountError.identityChanged
        }
        await syncEngine.configure(
            boards: snapshot.boardsForSync,
            auxiliaryRelayURLs: TaskifyRelayURL.normalizedList(sharedInboxRelayURLs + relays),
            inboxPublicKey: identity.publicKeyHex,
            inboxRelayURLs: effectiveNIP17InboxRelayURLs
        )
        try await syncEngine.enqueueForPublish([TaskSyncRelayPublishRequest(
            event: event,
            relayURLs: relays,
            outboxScope: Self.contactsOutboxScope,
            recordID: NIP51ContactListContract.eventDTag
        )])
    }

    private func refreshContactsFromNostr(silent: Bool, loadProfiles: Bool = true) async {
        guard !isRefreshingContacts else { return }
        guard let identity = try? activeIdentity() else {
            if !silent { contactSyncStatus = "Import a Nostr identity to sync contacts" }
            return
        }
        let relays = contactsSyncRelayURLs
        guard !relays.isEmpty else {
            if !silent { contactSyncStatus = "Add a relay to sync contacts" }
            return
        }

        isRefreshingContacts = true
        if !silent { contactSyncStatus = "Syncing private contacts…" }
        defer {
            isRefreshingContacts = false
            lastContactRefreshAt = Date()
        }

        let candidates = await NostrContactFinder.findPrivateListCandidates(
            publicKey: identity.publicKeyHex,
            relayURLs: relays,
            fetcher: syncEngine
        )
        guard !Task.isCancelled, acceptsAccountActivity(identity.publicKeyHex) else { return }
        let decodedList: NIP51ContactList? = await Task.detached(priority: .utility) {
            () -> NIP51ContactList? in
            for event in candidates {
                if let list = try? NIP51ContactListContract.decode(
                    event: event,
                    identity: identity
                ) {
                    return list
                }
            }
            return nil
        }.value
        guard acceptsAccountActivity(identity.publicKeyHex) else { return }
        if let decodedList {
            lastNostrCreatedAt = max(lastNostrCreatedAt, decodedList.eventCreatedAt)
            if snapshot.replaceContacts(from: decodedList) { scheduleSave() }
        }

        if loadProfiles {
            let profileRelays = TaskifyRelayURL.normalizedList(
                relays + (snapshot.contacts ?? []).flatMap(\.relayURLs)
            )
            let profiles = await NostrContactFinder.profiles(
                publicKeys: (snapshot.contacts ?? []).map(\.publicKey),
                relayURLs: profileRelays,
                fetcher: syncEngine
            )
            guard !Task.isCancelled, acceptsAccountActivity(identity.publicKeyHex) else { return }
            if snapshot.applyContactProfiles(profiles) { scheduleSave() }
        }
        if !silent {
            if decodedList != nil || !(snapshot.contacts ?? []).isEmpty {
                let count = snapshot.contacts?.count ?? 0
                contactSyncStatus = "Synced \(count) private contact\(count == 1 ? "" : "s")"
            } else if candidates.isEmpty {
                contactSyncStatus = "No private contacts have been synced yet"
            } else {
                contactSyncStatus = "A contact list was found but could not be decrypted"
            }
        }
    }

    private static let sharedResponseDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func parseSharedResponseDate(_ value: String) -> Date? {
        if let date = sharedResponseDateFormatter.date(from: value) { return date }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: value)
    }

    private static let accountBackupFileServerKeys: Set<String> = [
        TaskifyMediaServerSettings.selectedServerPWAKey, TaskifyMediaServerSettings.serverListPWAKey,
        TaskifyMediaServerSettings.blossomMigrationPWAKey,
    ]
    private static let accountBackupFastingKeys: Set<String> = [
        FastingRemindersSettings.enabledPWAKey, FastingRemindersSettings.modePWAKey,
        FastingRemindersSettings.perMonthPWAKey, FastingRemindersSettings.weekdayPWAKey,
        FastingRemindersSettings.seedPWAKey,
    ]
    private static let accountBackupScriptureKeys: Set<String> = [
        ScriptureMemorySettings.enabledPWAKey, ScriptureMemorySettings.frequencyPWAKey,
        ScriptureMemorySettings.boardIDPWAKey,
    ]

    private static func accountBackupLocalEditsKey(_ publicKey: String) -> String {
        "taskify.accountBackup.localEdits.v1.\(publicKey)"
    }

    private func persistAccountBackupLocalEdits() {
        guard !identityPublicKey.isEmpty,
              let data = try? JSONEncoder().encode(accountBackupLocalEdits) else { return }
        accountDefaults.set(data, forKey: Self.accountBackupLocalEditsKey(identityPublicKey))
    }

    private func recordAccountBackupSettingEdit(_ keys: Set<String>) {
        accountBackupLocalEdits.settingKeys.formUnion(keys)
        persistAccountBackupLocalEdits()
        scheduleAccountBackupPublish()
    }

    private func recordAccountBackupBoardEdit(_ boardID: String, fields: Set<NostrAccountBackupLocalEdits.BoardField>) {
        guard let board = snapshot.boards.first(where: { $0.id == boardID }) else { return }
        accountBackupLocalEdits.changeBoard(board, fields: fields)
        persistAccountBackupLocalEdits()
        scheduleAccountBackupPublish()
    }

    private var accountBackupLookupRelays: [String] {
        TaskifyRelayURL.normalizedList(
            appRelays + accountBackupRelayURLs + (accountBackupLocalEdits.previousAppRelays ?? [])
                + snapshot.boards.flatMap(\.syncRelayURLs)
        ).filter { !excludedSyncRelayURLs.contains($0) }
    }

    private nonisolated static func decodeLatestAccountBackup(
        _ candidates: [NostrEvent],
        identity: NostrIdentity
    ) async -> (event: NostrEvent, payload: NostrAppBackupPayload)? {
        await Task.detached(priority: .utility) {
            for event in candidates {
                if let payload = try? NostrAppBackupContract.decode(event: event, identity: identity) {
                    return (event, payload)
                }
            }
            return nil
        }.value
    }

    private func scheduleAccountBackupPublish(immediate: Bool = false, replacePending: Bool = true) {
        guard isAccountActive else { return }
        accountBackupPublishPending = true
        guard replacePending || accountBackupPublishTask == nil else { return }
        let publishNow = immediate || accountBackupLocalEdits.previousAppRelays != nil
        guard publishNow || accountBackupBaseline != nil else { return }
        accountBackupPublishTask?.cancel()
        accountBackupPublishTask = Task { [weak self] in
            if !publishNow {
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            await self.publishAccountBackupSafely(relayChange: publishNow)
            if !Task.isCancelled { self.accountBackupPublishTask = nil }
        }
    }

    /// Saves the printable row-to-task manifest locally and queues it in encrypted account sync.
    func recordPhysicalChecklistJob(_ job: PhysicalChecklistJob) {
        PhysicalChecklistJobStore.save(job, defaults: accountDefaults)
        scheduleAccountBackupPublish()
    }

    private func accountBackupSettingValues(in payload: NostrAppBackupPayload) -> [String: TaskPayloadValue] {
        var settings: [String: TaskPayloadValue] = [
            TaskifyMediaServerSettings.selectedServerPWAKey: .string(encryptedMediaServerURL),
            TaskifyMediaServerSettings.serverListPWAKey: .string(TaskifyFileServerList.serialize(encryptedFileServers)),
            TaskifyMediaServerSettings.blossomMigrationPWAKey: .boolean(
                TaskifyMediaServerSettings.hasMigratedToBlossom(defaults: accountDefaults)
            ),
            ChatHistorySettings.pwaSettingsKey: .string(chatMessageRetention.rawValue),
            FastingRemindersSettings.enabledPWAKey: .boolean(fastingRemindersEnabled),
            FastingRemindersSettings.modePWAKey: .string(fastingRemindersMode == .random ? "random" : "weekday"),
            FastingRemindersSettings.perMonthPWAKey: .integer(Int64(fastingRemindersPerMonth)),
            FastingRemindersSettings.weekdayPWAKey: .integer(Int64(fastingRemindersWeekday)),
            FastingRemindersSettings.seedPWAKey: .string(FastingRemindersSettings.seed(defaults: accountDefaults)),
            ScriptureMemorySettings.enabledPWAKey: .boolean(scriptureMemoryEnabled),
            ScriptureMemorySettings.frequencyPWAKey: .string(scriptureMemoryFrequency.rawValue),
        ]
        if let nostrBoardID = scriptureMemoryBoardID
            .flatMap({ id in snapshot.boards.first(where: { $0.id == id }) })?.effectiveNostrBoardID,
           let pwaBoardID = payload.boards.first(where: { $0.nostrID == nostrBoardID })?.id {
            settings[ScriptureMemorySettings.boardIDPWAKey] = .string(pwaBoardID)
        } else if scriptureMemoryBoardID == nil {
            settings[ScriptureMemorySettings.boardIDPWAKey] = .null
        }
        return settings
    }

    private func projectedAccountBackup(from baseline: NostrAppBackupPayload, timestamp: Int) -> NostrAppBackupPayload {
        var updated = baseline.updatingNativeBoards(
            snapshot.boards,
            boardTombstones: localBoardTombstones(),
            timestamp: timestamp
        )
        updated.printJobs = NostrPrintJobManifest.merged(
            remote: baseline.printJobs,
            local: PhysicalChecklistJobStore.loadAll(defaults: accountDefaults).values.map(NostrPrintJobManifest.init(job:))
        )
        return accountBackupLocalEdits.applyingLocalEdits(
            to: updated, localRelays: appRelays, localSettings: accountBackupSettingValues(in: updated)
        )
    }

    private func publishAccountBackupSafely(relayChange: Bool = false) async {
        guard isAccountActive, let identity = try? activeIdentity() else { return }
        var relayChange = relayChange || accountBackupLocalEdits.previousAppRelays != nil
        if relayChange, accountBackupBaseline == nil,
           let cached = await store.cachedAccountBackupEvent(),
           let backup = await Self.decodeLatestAccountBackup([cached], identity: identity) {
            guard !Task.isCancelled, acceptsAccountActivity(identity.publicKeyHex) else { return }
            applyAccountSyncPayload(backup.payload, event: backup.event)
        }

        if !relayChange || accountBackupBaseline == nil {
            let candidates = await NostrAccountBackupFinder.findCandidates(
                publicKey: identity.publicKeyHex, relayURLs: accountBackupLookupRelays, fetcher: syncEngine
            )
            let backup = await Self.decodeLatestAccountBackup(candidates, identity: identity)
            guard !Task.isCancelled, acceptsAccountActivity(identity.publicKeyHex) else { return }
            if let backup {
                applyAccountSyncPayload(backup.payload, event: backup.event)
            } else if !candidates.isEmpty {
                accountBackupMessage = "Account backup update paused because the remote copy could not be verified."
                return
            }
        }

        guard !Task.isCancelled, acceptsAccountActivity(identity.publicKeyHex) else { return }
        relayChange = relayChange || accountBackupLocalEdits.previousAppRelays != nil
        let baseline: NostrAppBackupPayload
        if let known = accountBackupBaseline {
            baseline = known
        } else if relayChange && accountBackupLocalEdits.lastEventID == nil {
            // An account that has never synced can seed its encrypted backup on the new relays.
            baseline = NostrAppBackupPayload(timestamp: 0, boards: [], defaultRelayURLs: appRelays)
        } else {
            accountBackupMessage = "Account backup update is waiting until a backup relay is reachable."
            return
        }
        var projected = projectedAccountBackup(from: baseline, timestamp: baseline.timestamp)
        if relayChange { projected.defaultRelayURLs = appRelays }
        if baseline.timestamp == 0 {
            projected.settings = accountBackupSettingValues(in: projected)
        }
        let targetRelays = projected.resolvedAccountRelayURLs(fallback: appRelays)
            .filter { !excludedSyncRelayURLs.contains($0) }
        guard !targetRelays.isEmpty else {
            accountBackupMessage = "Account backup is waiting for an available app relay."
            return
        }
        var queued = lastQueuedAccountBackup
        queued?.timestamp = projected.timestamp
        if (projected == baseline && !relayChange) || projected == queued {
            accountBackupPublishPending = false
            return
        }

        let createdAt = accountBackupLocalEdits.nextPublicationTimestamp(
            baseline: baseline.timestamp,
            now: Int(Date().timeIntervalSince1970)
        )
        let baselineEventID = accountBackupLocalEdits.lastEventID
        projected.timestamp = createdAt
        let preparedPayload = projected
        do {
            let event = try await TaskifyRelayProofOfWork.prepare(difficulty: 0) {
                try NostrAppBackupContract.event(payload: preparedPayload, identity: identity, createdAt: createdAt)
            }
            guard !Task.isCancelled, acceptsAccountActivity(identity.publicKeyHex) else { return }
            guard accountBackupLocalEdits.lastEventID == baselineEventID else {
                scheduleAccountBackupPublish(immediate: relayChange)
                return
            }
            // Reserve the timestamp before enqueueing so a restart cannot repeat it.
            accountBackupLocalEdits.reservePublicationTimestamp(createdAt)
            persistAccountBackupLocalEdits()
            await syncEngine.configure(
                boards: snapshot.boardsForSync,
                auxiliaryRelayURLs: TaskifyRelayURL.normalizedList(sharedInboxRelayURLs + targetRelays),
                inboxPublicKey: identity.publicKeyHex,
                inboxRelayURLs: effectiveNIP17InboxRelayURLs,
                excludedRelayURLs: excludedSyncRelayURLs
            )
            guard !Task.isCancelled, acceptsAccountActivity(identity.publicKeyHex) else { return }
            try await syncEngine.enqueueForPublish([TaskSyncRelayPublishRequest(
                event: event,
                relayURLs: targetRelays,
                outboxScope: Self.accountBackupOutboxScope,
                recordID: NostrAppBackupContract.eventDTag
            )])
            guard !Task.isCancelled, acceptsAccountActivity(identity.publicKeyHex) else { return }
            lastQueuedAccountBackup = projected
            accountBackupMessage = "Your encrypted account changes are queued for sync."
            accountBackupPublishPending = false
        } catch {
            guard !Task.isCancelled else { return }
            accountBackupMessage = "Taskify could not queue the encrypted account backup update."
        }
    }

    private func applySyncedMediaSettings(from payload: NostrAppBackupPayload) {
        let selected: String?
        if case .string(let url)? = payload.settings[TaskifyMediaServerSettings.selectedServerPWAKey] {
            selected = url
        } else {
            selected = nil
        }
        let usesLegacyDefault = payload.settings[TaskifyMediaServerSettings.blossomMigrationPWAKey] != .boolean(true)
            && selected.map(TaskifyFileServerList.isLegacyEncryptedMediaServer) == true
        // A backup made before the migration can still arrive after the local preference changed.
        if usesLegacyDefault && TaskifyMediaServerSettings.hasMigratedToBlossom(defaults: accountDefaults) { return }
        // Applied before the selected-server value below, since selectServer only accepts a URL
        // that's already present in the list.
        if case .string(let value)? = payload.settings[TaskifyMediaServerSettings.serverListPWAKey] {
            encryptedFileServers = TaskifyMediaServerSettings.applyServerList(
                value,
                defaults: accountDefaults
            )
        }
        if usesLegacyDefault {
            TaskifyMediaServerSettings.migrateLegacySelection(selected, defaults: accountDefaults)
            encryptedFileServers = TaskifyMediaServerSettings.servers(defaults: accountDefaults)
        } else if let selected {
            TaskifyMediaServerSettings.selectServer(selected, defaults: accountDefaults)
        }
        encryptedMediaServerURL = TaskifyMediaServerSettings.configuredServer(defaults: accountDefaults)
    }

    private func applySyncedSettings(from payload: NostrAppBackupPayload) {
        applySyncedMediaSettings(from: payload)
        if case .string(let value)? = payload.settings[ChatHistorySettings.pwaSettingsKey],
           let retention = ChatMessageRetention(rawValue: value) {
            ChatHistorySettings.setRetention(retention, defaults: accountDefaults)
            chatMessageRetention = retention
            if let cutoff = retention.cutoffTimestamp(),
               snapshot.pruneDirectMessageHistory(olderThan: cutoff).changed {
                scheduleSave()
            }
        }
        applySyncedScriptureMemorySettings(from: payload)
        applySyncedFastingReminderSettings(from: payload)
    }

    private static func syncedInteger(_ value: TaskPayloadValue) -> Int? {
        switch value {
        case .integer(let number): return Int(exactly: number)
        case .number(let number) where number.isFinite && number.rounded() == number: return Int(exactly: number)
        default: return nil
        }
    }

    /// Fasting Reminders settings shared with the PWA, including the random-mode seed, so every
    /// client generates the same reminders instead of replacing each other's.
    private func applySyncedFastingReminderSettings(from payload: NostrAppBackupPayload) {
        var seedChanged = false
        if case .string(let seed)? = payload.settings[FastingRemindersSettings.seedPWAKey],
           !seed.isEmpty, seed != FastingRemindersSettings.seed(defaults: accountDefaults) {
            FastingRemindersSettings.setSeed(seed, defaults: accountDefaults)
            seedChanged = true
        }
        var enabled = fastingRemindersEnabled
        var mode = fastingRemindersMode
        var perMonth = fastingRemindersPerMonth
        var weekday = fastingRemindersWeekday
        if case .boolean(let value)? = payload.settings[FastingRemindersSettings.enabledPWAKey] { enabled = value }
        if case .string(let value)? = payload.settings[FastingRemindersSettings.modePWAKey] {
            mode = value == "random" ? .random : .weekday
        }
        if let value = payload.settings[FastingRemindersSettings.perMonthPWAKey].flatMap(Self.syncedInteger) { perMonth = value }
        if let value = payload.settings[FastingRemindersSettings.weekdayPWAKey].flatMap(Self.syncedInteger) { weekday = value }
        guard seedChanged
            || enabled != fastingRemindersEnabled
            || mode != fastingRemindersMode
            || perMonth != fastingRemindersPerMonth
            || weekday != fastingRemindersWeekday else { return }
        updateFastingReminders(enabled: enabled, mode: mode, perMonth: perMonth, weekday: weekday, fromSync: true)
    }

    /// Scripture Memory settings shared with the PWA. Every client re-homes review tasks onto its
    /// own configured board and frequency, so two devices set differently would keep moving the
    /// same tasks back and forth. The PWA names boards by local id; `payload.boards` maps that to
    /// the shared Nostr board id this device knows the board by.
    private func applySyncedScriptureMemorySettings(from payload: NostrAppBackupPayload) {
        var enabled = scriptureMemoryEnabled
        var boardID = scriptureMemoryBoardID
        var frequency = scriptureMemoryFrequency
        if case .boolean(let value)? = payload.settings[ScriptureMemorySettings.enabledPWAKey] {
            enabled = value
        }
        if case .string(let value)? = payload.settings[ScriptureMemorySettings.frequencyPWAKey],
           let parsed = ScriptureMemoryFrequency(rawValue: value) {
            frequency = parsed
        }
        if payload.settings[ScriptureMemorySettings.boardIDPWAKey] == .null {
            boardID = nil
        } else if case .string(let pwaBoardID)? = payload.settings[ScriptureMemorySettings.boardIDPWAKey],
           let nostrBoardID = payload.boards.first(where: { $0.id == pwaBoardID })?.nostrID,
           let board = snapshot.boards.first(where: { $0.effectiveNostrBoardID == nostrBoardID }) {
            boardID = board.id
        }
        guard enabled != scriptureMemoryEnabled
            || boardID != scriptureMemoryBoardID
            || frequency != scriptureMemoryFrequency else { return }
        updateScriptureMemorySettings(enabled: enabled, boardID: boardID, frequency: frequency, publish: false)
    }

    private func refreshNotifications(requestPermission: Bool) {
        guard isAccountActive, !identityPublicKey.isEmpty else { return }
        let accountID = identityPublicKey
        notificationTask?.cancel()
        notificationTask = Task { [notificationCoordinator, weak self] in
            // Debounce: this is called once per merged task during initial sync, and a
            // full UNUserNotificationCenter reschedule per event is expensive. The sleep
            // lets the cancel-and-respawn above collapse a burst into one reschedule.
            // Permission requests skip the delay so the system prompt isn't lagged.
            if !requestPermission {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
            }
            // Read the snapshot *after* the debounce, the same way `scheduleSave` does. Reading
            // it up front meant every merged event paid for `acceptedTaskifyEvents` — a filter
            // and sort of the whole event array — on the main actor, only for the surrounding
            // task to be cancelled a moment later and the result thrown away. Going through the
            // model's accessor also shares the lookup cache's copy instead of rebuilding it.
            guard let self else { return }
            let tasks = self.snapshot.tasks
            let events = self.taskifyEvents
            let status = await notificationCoordinator.reschedule(
                accountID: accountID,
                tasks: tasks,
                events: events,
                requestPermission: requestPermission
            )
            guard !Task.isCancelled, self.acceptsAccountActivity(accountID) else { return }
            await MainActor.run {
                self.notificationStatus = status
            }
        }
    }

    private func refreshNotificationsImmediately() async {
        guard isAccountActive, !identityPublicKey.isEmpty else { return }
        let accountID = identityPublicKey
        notificationTask?.cancel()
        notificationTask = nil
        let status = await notificationCoordinator.reschedule(
            accountID: accountID,
            tasks: snapshot.tasks,
            events: taskifyEvents,
            requestPermission: false
        )
        guard acceptsAccountActivity(accountID) else { return }
        notificationStatus = status
    }

    private static func normalizedTaskifyEventReminders(
        _ reminders: [TaskReminder],
        isAllDay: Bool
    ) -> [TaskReminder] {
        var seenMinutes = Set<Int>()
        return reminders.compactMap { reminder in
            guard let minutes = reminder.minutesBefore,
                  seenMinutes.insert(minutes).inserted else { return nil }
            return TaskReminder(minutesBefore: minutes, dateOnly: isAllDay)
        }.sorted { ($0.minutesBefore ?? 0) < ($1.minutesBefore ?? 0) }
    }

    private static func normalizedTaskifyEventReminderTime(_ value: String?) -> String {
        let parts = (value ?? "09:00").split(separator: ":")
        let hour = parts.first.flatMap { Int($0) }.map { min(max($0, 0), 23) } ?? 9
        let minute = parts.dropFirst().first.flatMap { Int($0) }.map { min(max($0, 0), 59) } ?? 0
        return String(format: "%02d:%02d", hour, minute)
    }
}


private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
