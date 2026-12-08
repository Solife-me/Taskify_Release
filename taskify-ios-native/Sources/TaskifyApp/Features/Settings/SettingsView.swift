import LocalAuthentication
import SwiftUI
import TaskifyCore
import TaskifyWallet
import UIKit
import UniformTypeIdentifiers
import VisionKit
import PhotosUI

struct SettingsView: View {
    private static let watchCardID = "taskify-settings-watch-authorization"
    private static let nostrGroupTitle = "Nostr & Sync"
    private static let developerGroupTitle = "Developer settings"

    @Environment(AppModel.self) private var model
    @Environment(BlossomRenewals.self) private var blossomRenewals
    @EnvironmentObject private var wallet: WalletViewModel
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var watchBridge = TaskifyWatchBridge.shared
    @Binding private var watchSetupRequestID: UUID?
    private let requestLocalReset: () throws -> Void
    private let reviewExpiringAttachments: () -> Void
    @State private var confirmingLocalReset = false
    @State private var showingLocalResetError = false
    @State private var newBoardName = ""
    @State private var newBoardKind: BoardKind = .week
    @State private var selectedCompoundChildIDs: Set<String> = []
    @State private var managingBoard: Board?
    @State private var managingCompoundBoard: Board?
    @State private var sharedBoardID = ""
    @State private var sharedBoardName = ""
    @State private var showingSyncQueue = false
    @State private var showingBoardScanner = false
    @State private var identityInput = ""
    @State private var revealedNsec: String?
    @State private var npubCopied = false
    @State private var nsecCopyChangeCount: Int?
    @State private var isAuthenticatingNsec = false
    @State private var nsecAuthError: String?
    @State private var showingICloudBackup = false
    @State private var showingBlossomStorage = false
    @State private var showingMediaServers = false
    @State private var showingAddFileServer = false
    @State private var newFileServerType: TaskifyFileServerType = .originless
    @State private var newFileServerURL = ""
    @State private var fileServerMessage: String?
    @State private var newAppRelayURL = ""
    @State private var showingAppRelays = false
    @State private var showingInboxRelays = false
    @FocusState private var editingAppRelay: Bool
    @State private var appRelayMessage: String?
    @State private var newInboxRelayURL = ""
    @State private var inboxRelayMessage: String?
    @State private var syncRelayMessage: String?
    @State private var showingClearChatHistoryConfirmation = false
    @State private var localBackupExportDocument: LocalBackupDocument?
    @State private var showingLocalBackupExporter = false
    @State private var showingLocalBackupImporter = false
    @State private var pendingLocalBackupRestore: TaskifySnapshot?
    @State private var confirmingLocalBackupRestore = false
    @State private var localBackupMessage: String?
    @State private var confirmingWatchProvisioning = false
    @State private var showingP2PKImport = false
    @State private var p2pkImportSecret = ""
    @State private var p2pkImportLabel = ""
    @State private var p2pkMessage: String?
    @State private var p2pkKeyToRemove: CashuP2PKKey?
    @State private var backgroundPhotoItem: PhotosPickerItem?
    @State private var backgroundPhotoIsLoading = false
    @State private var appearanceMessage: String?
    @State private var dmPushSelection = TaskifyDMPushSettings.selection
    @State private var dmPushRelayURL = TaskifyDMPushSettings.relayURL
    @State private var dmPushServerURL = TaskifyDMPushSettings.serverURL
    /// Empty by default -- every settings group starts collapsed, matching the PWA's
    /// collapsed-by-default accordions, so opening Settings shows a scannable list of category
    /// headers instead of every card's full contents at once.
    @State private var expandedSettingsGroups: Set<String> = []
    @AppStorage(KeyBackupSettings.storageKey) private var keyBackupRaw = ""
    @AppStorage(TaskPresentationSettings.completedTabKey)
    private var completedTabEnabled = TaskPresentationSettings.completedTabDefault
    @AppStorage(TaskPresentationSettings.hideCompletedSubtasksKey)
    private var hideCompletedSubtasks = TaskPresentationSettings.hideCompletedSubtasksDefault
    @AppStorage(TaskifyAppearanceSettings.accentKey)
    private var accentChoiceRaw = TaskifyAccentChoice.blue.rawValue
    @AppStorage(TaskifyAppearanceSettings.scaleKey)
    private var interfaceScaleRaw = TaskifyInterfaceScale.system.rawValue
    @AppStorage(TaskifyAppearanceSettings.backgroundBlurKey)
    private var backgroundIsBlurred = false
    @AppStorage(TaskifyAppearanceSettings.revisionKey)
    private var appearanceRevision = ""
    @AppStorage(WalletPhaseOut.walletEnabledKey)
    private var walletEnabled = false

    init(
        watchSetupRequestID: Binding<UUID?> = .constant(nil),
        requestLocalReset: @escaping () throws -> Void,
        reviewExpiringAttachments: @escaping () -> Void
    ) {
        _watchSetupRequestID = watchSetupRequestID
        self.requestLocalReset = requestLocalReset
        self.reviewExpiringAttachments = reviewExpiringAttachments
        _dmPushSelection = State(initialValue: TaskifyDMPushSettings.selection)
        _dmPushRelayURL = State(initialValue: TaskifyDMPushSettings.relayURL)
        _dmPushServerURL = State(initialValue: TaskifyDMPushSettings.serverURL)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Settings")
                .taskifyScreenTitle()
                .padding(.horizontal, 18)
                .padding(.top, 14)

            ScrollViewReader { settingsProxy in
                ScrollView {
                    VStack(spacing: 14) {
                        // Ordered and grouped to track the PWA's Settings page (Boards, View,
                        // Wallet, Chat, Bible, Push, Nostr, ...) instead of an alphabet-soup of
                        // individually titled cards, so the two apps read as the same page.
                        settingsGroup("Boards", systemImage: "square.grid.2x2.fill") {
                            boardsCard
                        }

                        settingsGroup("View", systemImage: "eye.fill") {
                            taskPresentationCard
                            taskOrderingCard
                            startupTabCard
                            streaksCard
                            appearanceCard
                        }

                        settingsGroup("Chat", systemImage: "bubble.left.and.text.bubble.right.fill") {
                            chatHistoryCard
                        }

                        settingsGroup("Bible", systemImage: "book.closed.fill") {
                            bibleTrackerCard
                            fastingRemindersCard
                            scriptureMemoryCard
                        }

                        settingsGroup("Notifications", systemImage: "bell.badge.fill") {
                            notificationsCard
                        }

                        settingsGroup(Self.nostrGroupTitle, systemImage: "network") {
                            identityCard
                            relaysCard
                            storageCard
                            watchCard
                                .id(Self.watchCardID)
                            settingsGroup(Self.developerGroupTitle, systemImage: "wrench.and.screwdriver") {
                                accountSyncCard
                                syncCard
                                advancedIdentityCard
                            }
                        }

                        settingsGroup("Backup", systemImage: "arrow.down.doc.fill") {
                            localBackupCard
                        }

                        settingsGroup("Account & Data", systemImage: "person.crop.circle") {
                            Button("Delete Local Account and Data", role: .destructive) {
                                confirmingLocalReset = true
                            }
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(18)
                            .taskifyGlass(cornerRadius: 24)
                        }
                    }
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 18)
                }
                .scrollIndicators(.hidden)
                .task(id: watchSetupRequestID) {
                    guard let requestID = watchSetupRequestID else { return }
                    expandedSettingsGroups.insert(Self.nostrGroupTitle)
                    await Task.yield()
                    try? await Task.sleep(for: .milliseconds(80))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        settingsProxy.scrollTo(Self.watchCardID, anchor: .center)
                    }
                    watchBridge.consumeSetupNavigationRequest(requestID)
                    watchSetupRequestID = nil
                }
            }
        }
        .onChange(of: backgroundPhotoItem) { _, item in
            guard let item else { return }
            Task { await loadBackgroundPhoto(item) }
        }
        .sheet(isPresented: $showingSyncQueue) {
            SyncQueueInspector().environment(model)
        }
        .sheet(isPresented: $showingICloudBackup) {
            ICloudKeyRecoveryView(mode: .backup, offersRestore: true)
        }
        .onChange(of: model.identityNpub) { _, _ in
            revealedNsec = nil
            npubCopied = false
            if let nsecCopyChangeCount, nsecCopyChangeCount == UIPasteboard.general.changeCount {
                UIPasteboard.general.items = []
            }
            nsecCopyChangeCount = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { revealedNsec = nil }
        }
        .onChange(of: expandedSettingsGroups.contains(Self.nostrGroupTitle)) { _, expanded in
            if !expanded { expandedSettingsGroups.remove(Self.developerGroupTitle) }
        }
        .sheet(isPresented: $showingBoardScanner) {
            BoardQRJoinFlow()
                .environment(model)
        }
        .sheet(item: $managingBoard) { board in
            BoardManagerSheet(boardID: board.id)
                .environment(model)
        }
        .sheet(item: $managingCompoundBoard) { board in
            CompoundBoardManagerSheet(boardID: board.id)
                .environment(model)
        }
        .alert(
            "Private key",
            isPresented: Binding(
                get: { nsecAuthError != nil },
                set: { if !$0 { nsecAuthError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { nsecAuthError = nil }
        } message: {
            Text(nsecAuthError ?? "")
        }
        .alert(
            "Clear all message history?",
            isPresented: $showingClearChatHistoryConfirmation
        ) {
            Button("Clear history", role: .destructive) {
                model.clearDirectMessageHistory()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the chat messages stored on this device. It does not delete another participant's copy.")
        }
        .fileExporter(
            isPresented: $showingLocalBackupExporter,
            document: localBackupExportDocument,
            contentType: .json,
            defaultFilename: "taskify-backup"
        ) { result in
            switch result {
            case .success:
                localBackupMessage = "Backup saved."
            case .failure(let error):
                localBackupMessage = error.localizedDescription
            }
            localBackupExportDocument = nil
        }
        .alert("Delete local account and data?", isPresented: $confirmingLocalReset) {
            Button("Delete local data", role: .destructive) {
                do { try requestLocalReset() }
                catch { showingLocalResetError = true }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("On the next launch, Taskify permanently removes the Nostr key, boards, tasks, messages, settings and any local wallet data from this iPhone or iPad. Any iCloud Keychain recovery copy is kept. Back up your keys, wallet funds and anything you need before continuing.")
        }
        .alert("Couldn’t schedule deletion", isPresented: $showingLocalResetError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Try again while this device is unlocked and has free storage.")
        }
        .fileImporter(
            isPresented: $showingLocalBackupImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            handleLocalBackupImport(result)
        }
        .confirmationDialog(
            "Replace all local data with this backup?",
            isPresented: $confirmingLocalBackupRestore,
            titleVisibility: .visible
        ) {
            Button("Restore backup", role: .destructive) {
                if let pendingLocalBackupRestore {
                    let restored = pendingLocalBackupRestore
                    Task { await model.restoreLocalBackup(restored) }
                    localBackupMessage = "Local backup restored."
                }
                pendingLocalBackupRestore = nil
            }
            Button("Cancel", role: .cancel) {
                pendingLocalBackupRestore = nil
            }
        } message: {
            Text("This replaces every board, task, and related setting on this device with the contents of the backup file. It does not change your Nostr identity or wallet. This can't be undone.")
        }
        .confirmationDialog(
            "Enable independent Watch sync?",
            isPresented: $confirmingWatchProvisioning,
            titleVisibility: .visible
        ) {
            Button("Send Nostr identity to Watch") {
                watchBridge.provision(using: model)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your Nostr private key will be sent through the encrypted paired-device connection and stored only in the Watch's passcode-protected, device-only Keychain. Wallet keys and ecash are never sent.")
        }
        .confirmationDialog(
            "Remove recipient key?",
            isPresented: Binding(
                get: { p2pkKeyToRemove != nil },
                set: { if !$0 { p2pkKeyToRemove = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove key", role: .destructive) {
                guard let key = p2pkKeyToRemove else { return }
                Task {
                    do { try await wallet.removeP2PKKey(id: key.id) }
                    catch { p2pkMessage = WalletViewModel.message(for: error) }
                }
                p2pkKeyToRemove = nil
            }
            Button("Cancel", role: .cancel) { p2pkKeyToRemove = nil }
        } message: {
            Text("Ecash locked to this key can no longer be redeemed on this device. Only remove it after you are certain no locked tokens remain.")
        }
        .task {
#if DEBUG
            switch ProcessInfo.processInfo.environment["TASKIFY_SETTINGS_SHEET"] {
            case "boardManager":
                managingBoard = model.visibleBoards.first
            case "compoundBoardManager":
                managingCompoundBoard = model.visibleBoards.first(where: { $0.kind == .compound })
                    ?? model.visibleBoards.first
            default:
                break
            }
#endif
        }
    }

    /// A tappable category header above a cluster of related cards, matching the PWA's Settings
    /// page grouping (Boards, View, Wallet, Chat, Bible, ...) and its collapsed-by-default
    /// Show/Hide accordions — native keeps each sub-topic as its own glass card rather than
    /// merging them into one PWA-style section (safer, since each card owns its own
    /// bindings/state), but collapsing the whole cluster behind one header still gets the same
    /// "scan categories, expand only what you need" navigation speedup. Styled as its own glass
    /// card (icon + title + chevron) rather than bare text, so a collapsed group still looks like
    /// a card in the list instead of a stray label floating on the background.
    private func settingsGroup<Content: View>(
        _ title: String,
        systemImage: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isExpanded = expandedSettingsGroups.contains(title)
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    if isExpanded {
                        expandedSettingsGroups.remove(title)
                    } else {
                        expandedSettingsGroups.insert(title)
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: systemImage)
                        .font(.title2)
                        .foregroundStyle(TaskifyTheme.accent)
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(TaskifyTheme.primaryText)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(TaskifyTheme.tertiaryText)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
                .taskifyGlass(cornerRadius: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint("Double-tap to \(isExpanded ? "collapse" : "expand")")

            if isExpanded {
                VStack(spacing: 18) {
                    content()
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var identityCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            settingsCardHeading("Account & backup", systemImage: "person.badge.key")
            Text("Your private key lets you recover your Taskify account. Keep it private.")
                .font(.subheadline)
                .foregroundStyle(TaskifyTheme.secondaryText)

            if KeyBackupSettings.decode(keyBackupRaw).isUnsaved && !model.hasICloudKeyRecoveryCopy {
                Label("Private key backup needed", systemImage: "exclamationmark.triangle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
            }

            Button {
                showingICloudBackup = true
            } label: {
                Label(
                    model.hasICloudKeyRecoveryCopy ? "Manage iCloud backup" : "Back up to iCloud",
                    systemImage: "icloud.and.arrow.up"
                )
            }
            .buttonStyle(.bordered)
            .disabled(model.identityNpub.isEmpty)
            .accessibilityIdentifier("taskify-icloud-key-backup")

            Button {
                authenticatePrivateKey(reveal: false)
            } label: {
                Label(
                    nsecCopyChangeCount == nil ? "Copy private key (nsec)" : "Copy private key again",
                    systemImage: nsecCopyChangeCount == nil ? "doc.on.doc" : "checkmark"
                )
            }
            .buttonStyle(.bordered)
            .disabled(isAuthenticatingNsec || model.identityNpub.isEmpty)
            .accessibilityHint("Requires device authentication. Paste into a secure place within one minute.")

            if nsecCopyChangeCount != nil {
                Text("Private key copied to this device for one minute.")
                    .font(.caption)
                    .foregroundStyle(TaskifyTheme.secondaryText)
            }

            Divider()

            Text(model.identityNpub.isEmpty ? "Creating your account…" : model.identityNpub)
                .font(.caption.monospaced())
                .foregroundStyle(TaskifyTheme.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("taskify-current-npub")

            Button {
                UIPasteboard.general.string = model.identityNpub
                npubCopied = true
                nsecCopyChangeCount = nil
            } label: {
                Label("Copy public key (npub)", systemImage: npubCopied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .disabled(model.identityNpub.isEmpty)
            .accessibilityValue(npubCopied ? "Copied" : "")
            .accessibilityHint("Share this key so others can find your Nostr profile.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .taskifyGlass(cornerRadius: 24)
    }

    private func settingsCardHeading(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(TaskifyTheme.accent)
                .accessibilityHidden(true)
            Text(title)
                .foregroundStyle(TaskifyTheme.primaryText)
        }
        .font(.headline)
        .accessibilityAddTraits(.isHeader)
    }

    private var advancedIdentityCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            settingsCardHeading("Account recovery tools", systemImage: "key")

            SecureField("Import nsec or 64-character secret", text: $identityInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 16)
                .frame(height: 50)
                .background(TaskifyTheme.raisedFill, in: RoundedRectangle(cornerRadius: 18))

            Button("Import identity") {
                guard model.importIdentity(identityInput) else { return }
                identityInput = ""
            }
            .buttonStyle(.bordered)
            .disabled(identityInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if let revealedNsec {
                Text(revealedNsec)
                    .font(.caption.monospaced())
                    .foregroundStyle(TaskifyTheme.secondaryText)
                    .textSelection(.enabled)
                    .privacySensitive()
            }

            Button(revealedNsec == nil ? "Show private key (nsec)" : "Hide private key") {
                if revealedNsec == nil {
                    authenticatePrivateKey(reveal: true)
                } else {
                    revealedNsec = nil
                }
            }
            .buttonStyle(.bordered)
            .disabled(isAuthenticatingNsec || model.identityNpub.isEmpty)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .taskifyGlass(cornerRadius: 24)
        .onDisappear {
            revealedNsec = nil
            identityInput = ""
        }
    }

    private var accountSyncCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath.icloud")
                    .font(.title2)
                    .foregroundStyle(TaskifyTheme.accent)
                Text("Account Sync")
                    .font(.headline)
            }

            Button {
                model.checkAccountSyncNow()
            } label: {
                if model.isCheckingAccountBackup {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Syncing…")
                    }
                } else {
                    Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .buttonStyle(.bordered)
            .disabled(model.identityNpub.isEmpty || model.isCheckingAccountBackup)

            if let message = model.accountBackupMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(TaskifyTheme.secondaryText)
            }

            Text("Boards and settings stay synced in the background with any other Taskify client using the same account. Wallet data and device-only settings are never included.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)
        }
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private var syncCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: model.syncIsOnline ? "checkmark.icloud.fill" : "arrow.triangle.2.circlepath.icloud")
                    .font(.title2)
                    .foregroundStyle(model.syncIsOnline ? Color.green : TaskifyTheme.accent)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Nostr sync")
                        .font(.headline)
                    Text(model.syncStatus)
                        .font(.subheadline.weight(.semibold))
                }

                Spacer()

                Circle()
                    .fill(model.syncIsOnline ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                    .accessibilityHidden(true)
            }

            Text(model.syncDetail)
                .font(.caption)
                .foregroundStyle(TaskifyTheme.secondaryText)

            if model.relayStatuses.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Preparing relays…")
                        .font(.subheadline)
                        .foregroundStyle(TaskifyTheme.secondaryText)
                }
            } else {
                VStack(spacing: 8) {
                    ForEach(model.relayStatuses) { relay in
                        RelayStatusRow(relay: relay) {
                            removeSyncRelay(relay.relayURL)
                        }
                    }
                }
            }

            if model.pendingSyncChangeCount > 0 {
                Label(
                    "\(model.pendingSyncChangeCount) change\(model.pendingSyncChangeCount == 1 ? "" : "s") safely queued",
                    systemImage: "tray.full.fill"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(TaskifyTheme.secondaryText)
            }

            Button {
                showingSyncQueue = true
            } label: {
                Label("Inspect sync queue", systemImage: "list.bullet.rectangle")
            }
            .buttonStyle(.bordered)

            Label(
                "Background sync: \(model.backgroundSyncStatus)",
                systemImage: "arrow.clockwise.icloud"
            )
            .font(.caption)
            .foregroundStyle(TaskifyTheme.secondaryText)

            Button {
                model.retrySync()
            } label: {
                Label("Retry sync", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)

            Text("Taskify stays synced when at least one relay is available. Individual relay issues are shown above without incorrectly marking the whole app offline.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)

            if !model.excludedSyncRelayURLs.isEmpty {
                Divider()

                Divider()

                removedSyncRelaysSection
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private var nip17InboxRelaysSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.nip17InboxRelayURLs.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Resolving your inbox relay list…")
                        .font(.subheadline)
                        .foregroundStyle(TaskifyTheme.secondaryText)
                }
            } else {
                ForEach(model.nip17InboxRelayURLs, id: \.self) { relayURL in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(URL(string: relayURL)?.host ?? relayURL)
                                    .font(.subheadline)
                                    .foregroundStyle(TaskifyTheme.primaryText)
                                    .lineLimit(1)

                                if isDMPushRelay(relayURL) {
                                    Text("Push")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(TaskifyTheme.accent)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            TaskifyTheme.accent.opacity(0.12),
                                            in: Capsule()
                                        )
                                }
                            }

                            Text(relayURL)
                                .font(.caption2)
                                .foregroundStyle(TaskifyTheme.tertiaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        Spacer(minLength: 8)

                        Button {
                            removeInboxRelay(relayURL)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .disabled(model.nip17InboxRelayURLs.count <= 1 || isDMPushRelay(relayURL))
                        .accessibilityIdentifier("remove-inbox-relay-\(URL(string: relayURL)?.host ?? relayURL)")
                        .accessibilityLabel("Remove \(URL(string: relayURL)?.host ?? relayURL)")
                    }
                }
            }

            HStack(spacing: 10) {
                TextField("wss://relay.example", text: $newInboxRelayURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .background(
                        TaskifyTheme.raisedFill,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                    .accessibilityIdentifier("inbox-relay-input")
                    .onSubmit { addInboxRelay() }

                Button("Add") { addInboxRelay() }
                    .buttonStyle(.bordered)
                    .disabled(newInboxRelayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            settingsRelayMessage(inboxRelayMessage)

            Text("This is the relay list your account publishes for direct messages (NIP-17). Other Taskify and Nostr clients read it to know where to reach you. Your DM push relay appears here automatically while push is on.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)
        }
        .task { await model.resolveNIP17InboxRelayPreferenceIfNeeded() }
    }

    private var removedSyncRelaysSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Removed relays")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(TaskifyTheme.primaryText)

            ForEach(model.excludedSyncRelayURLs.sorted(), id: \.self) { relayURL in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(URL(string: relayURL)?.host ?? relayURL)
                            .font(.subheadline)
                            .foregroundStyle(TaskifyTheme.tertiaryText)
                            .lineLimit(1)
                        Text(relayURL)
                            .font(.caption2)
                            .foregroundStyle(TaskifyTheme.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 8)

                    Button {
                        model.restoreSyncRelay(relayURL)
                        syncRelayMessage = "Relay restored. Sync will reconnect to it."
                    } label: {
                        Image(systemName: "plus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("restore-sync-relay-\(URL(string: relayURL)?.host ?? relayURL)")
                    .accessibilityLabel("Restore \(URL(string: relayURL)?.host ?? relayURL)")
                }
            }

            settingsRelayMessage(syncRelayMessage)

            Text("The app will not try these relays, and no longer waits for them to accept queued changes. Board relay lists are unchanged — other devices still use them.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)
        }
    }

    private func settingsRelayMessage(_ message: String?) -> some View {
        Group {
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(
                        message.hasPrefix("Enter") || message.hasPrefix("That")
                            || message.hasPrefix("Keep")
                            ? Color.orange
                            : TaskifyTheme.secondaryText
                    )
            }
        }
    }

    private var watchCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "applewatch")
                    .font(.title2)
                    .foregroundStyle(TaskifyTheme.accent)
                Text("Apple Watch")
                    .font(.headline)
            }

            Text(watchBridge.state.message)
                .font(.caption)
                .foregroundStyle(TaskifyTheme.secondaryText)

            Button {
                confirmingWatchProvisioning = true
            } label: {
                Label(
                    watchBridge.state == .provisioned ? "Sync Watch now" : "Enable Watch sync",
                    systemImage: "lock.shield.fill"
                )
            }
            .buttonStyle(.bordered)
            .disabled(watchBridge.state == .activating || watchBridge.state == .provisioning)
            .accessibilityHint("Open Taskify on your unlocked, passcode-protected Watch first.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private var relaysCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            settingsCardHeading("Relays", systemImage: "network")
            Text("Choose where Taskify sends account data and how other Nostr apps can reach your inbox.")
                .font(.caption)
                .foregroundStyle(TaskifyTheme.secondaryText)

            relayDisclosure(
                title: "App relays",
                detail: model.appRelaysAreDefault
                    ? "Using Taskify’s default relay set"
                    : "\(model.appRelayURLs.count) configured",
                isExpanded: $showingAppRelays,
                identifier: "taskify-app-relays"
            ) {
                appRelaysSection
            }

            Divider()

            relayDisclosure(
                title: "Inbox relays",
                detail: model.nip17InboxRelayURLs.isEmpty
                    ? "Loading your published inbox list…"
                    : "\(model.nip17InboxRelayURLs.count) published",
                isExpanded: $showingInboxRelays,
                identifier: "taskify-inbox-relays"
            ) {
                nip17InboxRelaysSection
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .taskifyGlass(cornerRadius: 24)
    }

    private func relayDisclosure<Content: View>(
        title: String,
        detail: String,
        isExpanded: Binding<Bool>,
        identifier: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { isExpanded.wrappedValue.toggle() }
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(TaskifyTheme.primaryText)
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(TaskifyTheme.secondaryText)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(TaskifyTheme.tertiaryText)
                        .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(identifier)
            .accessibilityLabel(title)
            .accessibilityValue(isExpanded.wrappedValue ? "Expanded" : "Collapsed")

            if isExpanded.wrappedValue {
                content()
                    .padding(.top, 10)
            }
        }
    }

    private var appRelaysSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Relays carry messages, shared tasks, and encrypted backups. Existing boards keep their own relays.")
                .font(.caption)
                .foregroundStyle(TaskifyTheme.secondaryText)

            ForEach(model.appRelayURLs, id: \.self) { relayURL in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(URL(string: relayURL)?.host ?? relayURL)
                            .font(.subheadline)
                            .foregroundStyle(TaskifyTheme.primaryText)
                            .lineLimit(1)
                        Text(relayURL)
                            .font(.caption2)
                            .foregroundStyle(TaskifyTheme.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 8)

                    Button {
                        applyAppRelayChange(model.removeAppRelay(relayURL))
                    } label: {
                        Image(systemName: "minus.circle")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.appRelayURLs.count <= 1)
                    .accessibilityIdentifier("remove-app-relay-\(URL(string: relayURL)?.host ?? relayURL)")
                    .accessibilityLabel("Remove \(URL(string: relayURL)?.host ?? relayURL)")
                }
            }

            HStack(spacing: 10) {
                TextField("wss://relay.example", text: $newAppRelayURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .background(
                        TaskifyTheme.raisedFill,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                    .accessibilityLabel("Relay address")
                    .accessibilityIdentifier("app-relay-input")
                    .keyboardType(.URL)
                    .submitLabel(.done)
                    .focused($editingAppRelay)
                    .onSubmit { addAppRelay() }

                Button("Add") { addAppRelay() }
                    .buttonStyle(.bordered)
                    .disabled(newAppRelayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !model.appRelaysAreDefault {
                Button("Restore default relays") {
                    model.restoreDefaultAppRelays()
                    appRelayMessage = "Default app relays restored."
                }
                .buttonStyle(.bordered)
            }

            settingsRelayMessage(appRelayMessage)

        }
    }

    private func addAppRelay() {
        applyAppRelayChange(model.addAppRelay(newAppRelayURL))
    }

    private func applyAppRelayChange(_ result: AppModel.AppRelayChangeResult) {
        switch result {
        case .changed:
            newAppRelayURL = ""
            editingAppRelay = false
            appRelayMessage = "App relays updated. Sync is reconnecting."
        case .invalidURL:
            appRelayMessage = "Enter a valid ws:// or wss:// relay address."
        case .duplicate:
            appRelayMessage = "That relay is already in the list."
        case .lastRelay:
            appRelayMessage = "Keep at least one app relay."
        }
    }

    /// The status rows show every relay the sync engine is configured with. App relays are
    /// edited through their published list; every other source (boards, contacts, backups) is
    /// excluded device-locally.
    private func removeSyncRelay(_ relayURL: String) {
        if model.appRelayURLs.contains(relayURL) {
            applyAppRelayChange(model.removeAppRelay(relayURL))
            return
        }
        switch model.excludeSyncRelay(relayURL) {
        case .changed:
            syncRelayMessage = "Relay removed. The app will no longer connect to it, and queued changes no longer wait for it."
        case .invalidURL:
            syncRelayMessage = "Enter a valid ws:// or wss:// relay address."
        case .pushRelayLocked:
            syncRelayMessage = "That relay delivers your DM push notifications. Turn off DM push in Notifications settings to remove it."
        }
    }

    private func addInboxRelay() {
        let entry = newInboxRelayURL
        Task {
            switch await model.addNIP17InboxRelay(entry) {
            case .changed:
                newInboxRelayURL = ""
                inboxRelayMessage = "Inbox relays updated. Other clients will see your new list."
            case .invalidURL:
                inboxRelayMessage = "Enter a valid ws:// or wss:// relay address."
            case .duplicate:
                inboxRelayMessage = "That relay is already in your inbox list."
            case .lastRelay:
                inboxRelayMessage = "Keep at least one inbox relay."
            case .pushRelayLocked:
                inboxRelayMessage = "That relay delivers your DM push notifications. Turn off DM push in Notifications settings to remove it."
            case .failed(let message):
                inboxRelayMessage = message
            }
        }
    }

    private func removeInboxRelay(_ relayURL: String) {
        Task {
            switch await model.removeNIP17InboxRelay(relayURL) {
            case .changed:
                inboxRelayMessage = "Inbox relays updated. Other clients will see your new list."
            case .invalidURL:
                inboxRelayMessage = "Enter a valid ws:// or wss:// relay address."
            case .duplicate:
                inboxRelayMessage = "That relay is not in your inbox list."
            case .lastRelay:
                inboxRelayMessage = "Keep at least one inbox relay."
            case .pushRelayLocked:
                inboxRelayMessage = "That relay delivers your DM push notifications. Turn off DM push in Notifications settings to remove it."
            case .failed(let message):
                inboxRelayMessage = message
            }
        }
    }

    private func isDMPushRelay(_ relayURL: String) -> Bool {
        guard model.dmPushEnabled else { return false }
        let pushRelayURL = TaskifyRelayURL.normalize(model.dmPushRelayURL) ?? model.dmPushRelayURL
        return relayURL == pushRelayURL
    }

    private var storageCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            settingsCardHeading("Media storage", systemImage: "externaldrive.badge.icloud")
            Text("Photos, files, and chat attachments are encrypted before upload.")
                .font(.caption)
                .foregroundStyle(TaskifyTheme.secondaryText)

            if !blossomRenewals.eligibleFiles.isEmpty || blossomRenewals.checkFailed {
                Button(action: reviewExpiringAttachments) {
                    Label("Review expiring attachments", systemImage: "lock.shield")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(TaskifyTheme.accent)
            }

            Button {
                showingBlossomStorage = true
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Manage Blossom storage")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(TaskifyTheme.primaryText)
                        Text("View Solife storage usage and plans")
                            .font(.caption)
                            .foregroundStyle(TaskifyTheme.secondaryText)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(TaskifyTheme.tertiaryText)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.identityPublicKey.isEmpty)
            .accessibilityLabel("Manage Blossom storage")
            .accessibilityHint("View Solife storage usage and plans.")
            .sheet(isPresented: $showingBlossomStorage) {
                BlossomStoragePurchaseView(account: model.identityPublicKey)
                    .id(model.identityPublicKey)
            }

            Button {
                showingMediaServers.toggle()
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Change media server")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(TaskifyTheme.primaryText)
                        Text(model.encryptedFileServers.first { $0.url == model.encryptedMediaServerURL }?.displayLabel
                             ?? model.encryptedMediaServerURL)
                            .font(.caption)
                            .foregroundStyle(TaskifyTheme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: showingMediaServers ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(TaskifyTheme.tertiaryText)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("taskify-media-servers")

            if showingMediaServers {
                mediaServerControls
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .taskifyGlass(cornerRadius: 24)
    }

    private var mediaServerControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose where Taskify uploads new attachments.")
                .font(.caption)
                .foregroundStyle(TaskifyTheme.secondaryText)

            ForEach(model.encryptedFileServers) { entry in
                fileServerRow(entry)
            }

            if showingAddFileServer {
                addFileServerForm
            } else {
                Button {
                    newFileServerType = .originless
                    newFileServerURL = ""
                    fileServerMessage = nil
                    showingAddFileServer = true
                } label: {
                    Label("Add server", systemImage: "plus")
                }
                .buttonStyle(.bordered)
            }

            Button("Restore Taskify defaults") {
                model.resetEncryptedFileServers()
                fileServerMessage = "Restored the default server list."
            }
            .buttonStyle(.bordered)

            settingsRelayMessage(fileServerMessage)
        }
    }

    private func fileServerRow(_ entry: TaskifyFileServerEntry) -> some View {
        let isSelected = entry.url == model.encryptedMediaServerURL
        return HStack(spacing: 10) {
            Button {
                model.selectEncryptedFileServer(entry.url)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(isSelected ? TaskifyTheme.accent : TaskifyTheme.tertiaryText)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(entry.displayLabel)
                                .font(.subheadline)
                                .foregroundStyle(TaskifyTheme.primaryText)
                                .lineLimit(1)
                            Text(entry.type.displayLabel)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(TaskifyTheme.raisedFill, in: Capsule())
                                .foregroundStyle(TaskifyTheme.secondaryText)
                        }
                        Text(entry.url)
                            .font(.caption2)
                            .foregroundStyle(TaskifyTheme.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            Button {
                model.removeEncryptedFileServer(entry.url)
            } label: {
                Image(systemName: "minus.circle")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(model.encryptedFileServers.count <= 1)
            .accessibilityLabel("Remove \(entry.displayLabel)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            isSelected ? TaskifyTheme.raisedFill : Color.clear,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }

    private var addFileServerForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Server type", selection: $newFileServerType) {
                ForEach(TaskifyFileServerType.allCases, id: \.self) { type in
                    Text(type.displayLabel).tag(type)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            TextField("https://example.com", text: $newFileServerURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.done)
                .accessibilityIdentifier("media-server-input")
                .onSubmit(addFileServer)
                .padding(.horizontal, 16)
                .frame(height: 50)
                .background(
                    TaskifyTheme.raisedFill,
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(TaskifyTheme.border, lineWidth: 1)
                )

            HStack(spacing: 10) {
                Button("Add server", action: addFileServer)
                    .buttonStyle(.borderedProminent)
                    .disabled(newFileServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("media-server-submit")

                Button("Cancel", role: .cancel) {
                    showingAddFileServer = false
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func addFileServer() {
        switch model.addEncryptedFileServer(url: newFileServerURL, type: newFileServerType) {
        case .added:
            newFileServerURL = ""
            showingAddFileServer = false
            fileServerMessage = "Server added and selected."
        case .invalidURL:
            fileServerMessage = "Enter a valid server address."
        case .notHTTPS:
            fileServerMessage = "Enter an HTTPS server address."
        case .duplicate:
            fileServerMessage = "That server is already in the list."
        }
    }

    private var chatHistoryCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "bubble.left.and.text.bubble.right.fill")
                    .font(.title2)
                    .foregroundStyle(TaskifyTheme.accent)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Chat history")
                        .font(.headline)
                    Text("\(model.storedDirectMessageCount) message\(model.storedDirectMessageCount == 1 ? "" : "s") stored")
                        .font(.subheadline)
                        .foregroundStyle(TaskifyTheme.secondaryText)
                }
            }

            HStack {
                Text("Keep message history")
                Spacer()
                Picker(
                    "Keep message history",
                    selection: Binding(
                        get: { model.chatMessageRetention },
                        set: { model.setChatMessageRetention($0) }
                    )
                ) {
                    ForEach(ChatMessageRetention.allCases, id: \.rawValue) { retention in
                        Text(retention.label).tag(retention)
                    }
                }
                .pickerStyle(.menu)
            }

            if model.chatMessageRetention != .forever {
                Text("Messages older than this are removed locally when Taskify loads or when this setting changes.")
                    .font(.caption)
                    .foregroundStyle(TaskifyTheme.secondaryText)
            }

            Button("Clear all message history", role: .destructive) {
                showingClearChatHistoryConfirmation = true
            }
            .buttonStyle(.bordered)
            .disabled(model.storedDirectMessageCount == 0)

            Text("Retention and clearing are local privacy controls. They do not publish deletion events or erase messages from other participants' devices.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)

            HStack {
                Text("Keep message attachments")
                Spacer()
                Picker(
                    "Keep message attachments",
                    selection: Binding(
                        get: { model.chatAttachmentRetention },
                        set: { model.setChatAttachmentRetention($0) }
                    )
                ) {
                    ForEach(ChatAttachmentRetention.allCases, id: \.self) { retention in
                        Text(retention.label).tag(retention)
                    }
                }
                .pickerStyle(.menu)
            }

            Text("For new Blossom uploads, Temporary uses the server’s standard retention. Forever requires protected storage.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private var availableCompoundChildren: [Board] {
        model.visibleBoards.filter { $0.kind == .list }
    }

    private var createBoardButtonTitle: String {
        switch newBoardKind {
        case .week: "Create weekly board"
        case .list: "Create list board"
        case .compound: "Create compound board"
        case .bible: "Create board"
        }
    }

    private func boardSummary(_ board: Board) -> String {
        switch board.kind {
        case .week:
            "Weekly board"
        case .list:
            "List board • \(board.columns.count) lists"
        case .compound:
            "Compound board • \(model.compoundChildBoards(for: board.id).count) linked boards"
        case .bible:
            "Bible board"
        }
    }

    private var boardsCard: some View {
        let reorderableBoards = model.visibleBoards.filter { $0.kind != .bible }
        let archivedBoards = model.boardsForManagement.filter(\.archived)

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.title2)
                    .foregroundStyle(TaskifyTheme.accent)
                Text("Boards & Lists")
                    .font(.headline)
            }

            if reorderableBoards.count > 1 {
                Text("Drag the handles to change the board switcher order on this device.")
                    .font(.caption)
                    .foregroundStyle(TaskifyTheme.secondaryText)
            }

            ForEach(Array(reorderableBoards.enumerated()), id: \.element.id) { index, board in
                VStack(spacing: 7) {
                    HStack(spacing: 8) {
                        if reorderableBoards.count > 1 {
                            BoardReorderHandle(
                                board: board,
                                position: index + 1,
                                boardCount: reorderableBoards.count
                            )
                        }

                        Button {
                            model.selectBoard(board.id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(board.name)
                                    Text(boardSummary(board))
                                        .font(.caption)
                                        .foregroundStyle(TaskifyTheme.secondaryText)
                                    HStack(spacing: 6) {
                                        Text(board.effectiveNostrBoardID)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(TaskifyTheme.secondaryText)
                                            .lineLimit(1)

                                        Image(systemName: "doc.on.doc")
                                            .font(.caption2)
                                            .foregroundStyle(TaskifyTheme.secondaryText)
                                    }
                                }
                                Spacer()
                                if board.id == model.selectedBoardID {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(TaskifyTheme.accent)
                                }
                            }
                            .foregroundStyle(TaskifyTheme.primaryText)
                            .padding(.horizontal, 16)
                            .frame(maxWidth: .infinity, minHeight: 58)
                            .background(TaskifyTheme.raisedFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .stroke(TaskifyTheme.border, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                UIPasteboard.general.setItems(
                                    // A board ID grants full access to the board; don't leave it on
                                    // the clipboard (or other devices' clipboards) indefinitely.
                                    [[UTType.plainText.identifier: board.effectiveNostrBoardID]],
                                    options: [.expirationDate: Date().addingTimeInterval(600)]
                                )
                            } label: {
                                Label("Copy board ID", systemImage: "doc.on.doc")
                            }
                        }

                        Button {
                            managingBoard = board
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.headline)
                                .frame(width: 46, height: 58)
                                .background(TaskifyTheme.raisedFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .stroke(TaskifyTheme.border, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(TaskifyTheme.primaryText)
                        .accessibilityLabel("Manage \(board.name)")
                    }

                    if board.kind == .compound {
                        Button {
                            managingCompoundBoard = board
                        } label: {
                            Label("Manage linked boards", systemImage: "slider.horizontal.3")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .frame(height: 38)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .modifier(BoardReorderDropTarget(boardID: board.id))
            }

            if !archivedBoards.isEmpty {
                Divider()

                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(archivedBoards) { board in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(board.name)
                                        .foregroundStyle(TaskifyTheme.primaryText)
                                    Text(boardSummary(board))
                                        .font(.caption)
                                        .foregroundStyle(TaskifyTheme.secondaryText)
                                }

                                Spacer()

                                Button("Restore") {
                                    _ = model.unarchiveBoard(boardID: board.id)
                                }
                                .buttonStyle(.bordered)

                                Button {
                                    managingBoard = board
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                        .font(.title3)
                                        .frame(width: 38, height: 38)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(TaskifyTheme.secondaryText)
                                .accessibilityLabel("Manage \(board.name)")
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(TaskifyTheme.raisedFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(TaskifyTheme.border, lineWidth: 1)
                            )
                        }

                        Text("Archived boards stay on this device and can be restored at any time.")
                            .font(.caption2)
                            .foregroundStyle(TaskifyTheme.tertiaryText)
                    }
                    .padding(.top, 8)
                } label: {
                    Text("Archived")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(TaskifyTheme.secondaryText)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
            }

            TextField("Board name", text: $newBoardName)
                .padding(.horizontal, 16)
                .frame(height: 50)
                .background(TaskifyTheme.raisedFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(TaskifyTheme.border, lineWidth: 1))

            Picker("Board type", selection: $newBoardKind) {
                Text("Weekly").tag(BoardKind.week)
                Text("Lists").tag(BoardKind.list)
                Text("Compound").tag(BoardKind.compound)
            }
            .pickerStyle(.segmented)

            if newBoardKind == .compound {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Linked list boards")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(TaskifyTheme.secondaryText)

                    if availableCompoundChildren.isEmpty {
                        Text("Create a list board before creating a compound board.")
                            .font(.caption)
                            .foregroundStyle(TaskifyTheme.tertiaryText)
                    } else {
                        ForEach(availableCompoundChildren) { child in
                            Button {
                                if selectedCompoundChildIDs.contains(child.id) {
                                    selectedCompoundChildIDs.remove(child.id)
                                } else {
                                    selectedCompoundChildIDs.insert(child.id)
                                }
                            } label: {
                                HStack {
                                    Image(systemName: selectedCompoundChildIDs.contains(child.id) ? "checkmark.square.fill" : "square")
                                        .foregroundStyle(selectedCompoundChildIDs.contains(child.id) ? TaskifyTheme.accent : TaskifyTheme.secondaryText)
                                    Text(child.name)
                                    Spacer()
                                    Text("\(child.columns.count) lists")
                                        .font(.caption)
                                        .foregroundStyle(TaskifyTheme.tertiaryText)
                                }
                                .foregroundStyle(TaskifyTheme.primaryText)
                                .padding(.horizontal, 12)
                                .frame(height: 42)
                                .background(TaskifyTheme.raisedFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Button {
                let created: Bool
                switch newBoardKind {
                case .week:
                    created = model.createWeekBoard(name: newBoardName)
                case .list:
                    created = model.createListBoard(name: newBoardName)
                case .compound:
                    let orderedChildIDs = availableCompoundChildren
                        .filter { selectedCompoundChildIDs.contains($0.id) }
                        .map(\.id)
                    created = model.createCompoundBoard(
                        name: newBoardName,
                        childBoardIDs: orderedChildIDs
                    )
                case .bible:
                    created = false
                }
                guard created else { return }
                newBoardName = ""
                selectedCompoundChildIDs.removeAll()
            } label: {
                Text(createBoardButtonTitle)
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(TaskifyTheme.accent, in: Capsule())
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(
                newBoardName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    (newBoardKind == .compound && selectedCompoundChildIDs.isEmpty)
            )

            Divider()

            Text("Join a shared board")
                .font(.headline)

            TextField("Board ID or Taskify share", text: $sharedBoardID, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .lineLimit(2...5)
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .frame(minHeight: 50)
                .background(TaskifyTheme.raisedFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            Text("Paste either a board ID or the full share text from Taskify. The board name and relays are imported automatically when available.")
                .font(.caption)
                .foregroundStyle(TaskifyTheme.secondaryText)

            Button {
                showingBoardScanner = true
            } label: {
                Label("Scan board QR code", systemImage: "qrcode.viewfinder")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
            }
            .buttonStyle(.bordered)

            TextField("Board name (optional)", text: $sharedBoardName)
                .padding(.horizontal, 16)
                .frame(height: 50)
                .background(TaskifyTheme.raisedFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

            Button("Join shared board") {
                guard model.joinSharedBoard(shareText: sharedBoardID, name: sharedBoardName) else { return }
                sharedBoardID = ""
                sharedBoardName = ""
            }
            .buttonStyle(.borderedProminent)
            .disabled(sharedBoardID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private var bibleTrackerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(
                "Bible Reading Tracker",
                isOn: Binding(
                    get: { model.bibleTrackerEnabled },
                    set: { _ = model.setBibleTrackerEnabled($0) }
                )
            )
            .font(.headline)
            Text("Adds a Bible board for tracking chapters read, book by book. Progress stays on this device only.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private var fastingRemindersCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(
                "Fasting Reminders",
                isOn: Binding(
                    get: { model.fastingRemindersEnabled },
                    set: { newValue in
                        model.updateFastingReminders(
                            enabled: newValue,
                            mode: model.fastingRemindersMode,
                            perMonth: model.fastingRemindersPerMonth,
                            weekday: model.fastingRemindersWeekday
                        )
                    }
                )
            )
            .font(.headline)

            if model.fastingRemindersEnabled {
                Picker(
                    "Schedule",
                    selection: Binding(
                        get: { model.fastingRemindersMode },
                        set: { newMode in
                            let maxPerMonth = newMode == .random ? 31 : 5
                            model.updateFastingReminders(
                                enabled: true,
                                mode: newMode,
                                perMonth: min(model.fastingRemindersPerMonth, maxPerMonth),
                                weekday: model.fastingRemindersWeekday
                            )
                        }
                    )
                ) {
                    Text("Weekly").tag(FastingRemindersMode.weekday)
                    Text("Random days").tag(FastingRemindersMode.random)
                }
                .pickerStyle(.segmented)

                if model.fastingRemindersMode == .weekday {
                    Picker(
                        "Day of week",
                        selection: Binding(
                            get: { model.fastingRemindersWeekday },
                            set: { newWeekday in
                                model.updateFastingReminders(
                                    enabled: true,
                                    mode: model.fastingRemindersMode,
                                    perMonth: model.fastingRemindersPerMonth,
                                    weekday: newWeekday
                                )
                            }
                        )
                    ) {
                        ForEach(0..<7, id: \.self) { index in
                            Text(weekdayName(index)).tag(index)
                        }
                    }
                    .pickerStyle(.menu)
                }

                Stepper(
                    "\(model.fastingRemindersPerMonth) time\(model.fastingRemindersPerMonth == 1 ? "" : "s") per month",
                    value: Binding(
                        get: { model.fastingRemindersPerMonth },
                        set: { newValue in
                            model.updateFastingReminders(
                                enabled: true,
                                mode: model.fastingRemindersMode,
                                perMonth: newValue,
                                weekday: model.fastingRemindersWeekday
                            )
                        }
                    ),
                    in: 1...(model.fastingRemindersMode == .random ? 31 : 5)
                )

                Text(model.fastingRemindersMode == .weekday
                    ? "Adds a \"Fasting\" task to your Week board on the chosen weekday."
                    : "Adds a \"Fasting\" task to your Week board on this many random days each month.")
                    .font(.caption2)
                    .foregroundStyle(TaskifyTheme.tertiaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private func weekdayName(_ index: Int) -> String {
        let symbols = Calendar.current.weekdaySymbols
        guard index >= 0, index < symbols.count else { return "" }
        return symbols[index]
    }

    private var scriptureMemoryCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(
                "Scripture Memory",
                isOn: Binding(
                    get: { model.scriptureMemoryEnabled },
                    set: { newValue in
                        model.updateScriptureMemorySettings(
                            enabled: newValue,
                            boardID: model.scriptureMemoryBoardID ?? model.scriptureMemoryEligibleBoards.first?.id,
                            frequency: model.scriptureMemoryFrequency
                        )
                    }
                )
            )
            .font(.headline)

            if model.scriptureMemoryEnabled {
                if model.scriptureMemoryEligibleBoards.isEmpty {
                    Text("Create a week or list board first to choose where review tasks appear.")
                        .font(.caption)
                        .foregroundStyle(TaskifyTheme.tertiaryText)
                } else {
                    Picker(
                        "Board",
                        selection: Binding(
                            get: { model.scriptureMemoryBoardID ?? model.scriptureMemoryEligibleBoards.first?.id ?? "" },
                            set: { newBoardID in
                                model.updateScriptureMemorySettings(
                                    enabled: true,
                                    boardID: newBoardID,
                                    frequency: model.scriptureMemoryFrequency
                                )
                            }
                        )
                    ) {
                        ForEach(model.scriptureMemoryEligibleBoards) { board in
                            Text(board.name).tag(board.id)
                        }
                    }
                    .pickerStyle(.menu)
                }

                Picker(
                    "Frequency",
                    selection: Binding(
                        get: { model.scriptureMemoryFrequency },
                        set: { newFrequency in
                            model.updateScriptureMemorySettings(
                                enabled: true,
                                boardID: model.scriptureMemoryBoardID,
                                frequency: newFrequency
                            )
                        }
                    )
                ) {
                    ForEach(ScriptureMemoryFrequency.allCases, id: \.rawValue) { frequency in
                        Text(frequency.label).tag(frequency)
                    }
                }
                .pickerStyle(.segmented)

                Picker(
                    "Review list order",
                    selection: Binding(
                        get: { model.scriptureMemorySort },
                        set: { model.setScriptureMemorySort($0) }
                    )
                ) {
                    ForEach(ScriptureMemorySort.allCases, id: \.rawValue) { sort in
                        Text(sort.label).tag(sort)
                    }
                }
                .pickerStyle(.menu)

                Text("Add passages from the Bible board. Taskify creates one review task at the selected frequency and prioritizes passages that most need review.")
                    .font(.caption2)
                    .foregroundStyle(TaskifyTheme.tertiaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private var streaksCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(
                "Task Streaks",
                isOn: Binding(
                    get: { model.streaksEnabled },
                    set: { model.setStreaksEnabled($0) }
                )
            )
            .font(.headline)
            Text("Shows a \u{1F525} count on daily and weekly recurring tasks each time you complete them in a row.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private var taskPresentationCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "checklist")
                    .font(.title2)
                    .foregroundStyle(TaskifyTheme.accent)
                Text("Task cards & completed items")
                    .font(.headline)
            }

            Toggle("Completed view", isOn: $completedTabEnabled)

            Text(
                completedTabEnabled
                    ? "Completed tasks leave their lists and collect behind the checkmark button."
                    : "Completed tasks stay at the bottom of their lists and the checkmark button becomes Clear completed."
            )
            .font(.caption2)
            .foregroundStyle(TaskifyTheme.tertiaryText)

            Divider()

            Toggle("Hide completed subtasks", isOn: $hideCompletedSubtasks)

            Text("Finished checklist items stay available in Edit but are hidden from task cards.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private var taskOrderingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.title2)
                    .foregroundStyle(TaskifyTheme.accent)
                Text("New task position")
                    .font(.headline)
            }

            Picker(
                "New task position",
                selection: Binding(
                    get: { model.newTaskPosition },
                    set: { model.setNewTaskPosition($0) }
                )
            ) {
                Text("Top").tag(NewTaskPosition.top)
                Text("Bottom").tag(NewTaskPosition.bottom)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text("Where a quick-added task lands within its list or day.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)

            Divider()

            Text("Week starts on")
                .font(.headline)

            Picker(
                "Week starts on",
                selection: Binding(
                    get: { model.weekStart },
                    set: { model.setWeekStart($0) }
                )
            ) {
                ForEach(WeekdayColumn.supportedWeekStarts) { weekday in
                    Text(weekday.fullName).tag(weekday)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text("Orders week boards and controls when weekly recurring tasks reappear.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)

            Divider()

            Toggle(
                "Show full week for recurring tasks",
                isOn: Binding(
                    get: { model.showFullWeekRecurring },
                    set: { model.setShowFullWeekRecurring($0) }
                )
            )

            Text("Displays every occurrence in the current week at once. When off, frequent recurring tasks reveal on their due day.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private var startupTabCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.up.forward.app.fill")
                    .font(.title2)
                    .foregroundStyle(TaskifyTheme.accent)
                Text("Launch tab")
                    .font(.headline)
            }

            Picker(
                "Launch tab",
                selection: Binding(
                    get: { model.startupTab },
                    set: { model.setStartupTab($0) }
                )
            ) {
                ForEach(StartupTab.allCases.filter { $0 != .wallet || walletEnabled }, id: \.self) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text("Which tab Taskify opens to next time you launch it.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)

            Divider()

            Text("Board on app start")
                .font(.subheadline.weight(.semibold))

            Text("Choose a board for each day. First visible follows the order shown in the board switcher.")
                .font(.caption2)
                .foregroundStyle(TaskifyTheme.tertiaryText)

            VStack(spacing: 4) {
                ForEach(WeekdayColumn.allCases) { weekday in
                    HStack(spacing: 12) {
                        Text(weekday.fullName)
                            .font(.subheadline)
                            .foregroundStyle(TaskifyTheme.secondaryText)

                        Spacer(minLength: 12)

                        Picker(
                            weekday.fullName,
                            selection: Binding(
                                get: { model.startupBoardID(for: weekday) ?? "" },
                                set: {
                                    model.setStartupBoardID(
                                        $0.isEmpty ? nil : $0,
                                        for: weekday
                                    )
                                }
                            )
                        ) {
                            Text("First visible").tag("")
                            ForEach(model.visibleBoards) { board in
                                Text(board.name).tag(board.id)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                    .frame(minHeight: 38)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private var localBackupCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.title2)
                    .foregroundStyle(TaskifyTheme.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Local backup")
                        .font(.headline)
                    Text("An offline copy, independent of Nostr sync")
                        .font(.subheadline)
                        .foregroundStyle(TaskifyTheme.secondaryText)
                }
            }

            Text("Downloads every board, task, contact, and Bible/scripture-memory setting to one file on this device. It does not include your Nostr identity or wallet seed — those already have their own backup flows above and in the Wallet tab.")
                .font(.caption)
                .foregroundStyle(TaskifyTheme.secondaryText)

            HStack(spacing: 10) {
                Button {
                    exportLocalBackup()
                } label: {
                    Label("Download backup", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    localBackupMessage = nil
                    showingLocalBackupImporter = true
                } label: {
                    Label("Restore", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
            }

            if let localBackupMessage {
                Text(localBackupMessage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(TaskifyTheme.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private func exportLocalBackup() {
        do {
            localBackupExportDocument = LocalBackupDocument(json: try model.localBackupJSON())
            showingLocalBackupExporter = true
        } catch {
            localBackupMessage = "Could not prepare the backup file."
        }
    }

    private func handleLocalBackupImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                pendingLocalBackupRestore = try JSONDecoder().decode(TaskifySnapshot.self, from: data)
                confirmingLocalBackupRestore = true
            } catch {
                localBackupMessage = "That file isn't a valid Taskify backup."
            }
        case .failure(let error):
            localBackupMessage = error.localizedDescription
        }
    }

    private var notificationsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "bell.badge.fill")
                    .font(.title2)
                    .foregroundStyle(TaskifyTheme.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Task reminders")
                        .font(.headline)
                    Text(model.notificationStatus)
                        .font(.subheadline)
                        .foregroundStyle(TaskifyTheme.secondaryText)
                }
            }

            Text("Reminders are scheduled locally by iOS. Task titles and dates stay on this device.")
                .font(.caption)
                .foregroundStyle(TaskifyTheme.secondaryText)

            if model.notificationStatus == "Disabled in iOS Settings" {
                Button("Open iOS Settings") {
                    if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                        openURL(settingsURL)
                    }
                }
                .buttonStyle(.borderedProminent)
            } else if model.notificationStatus != "Enabled" && model.notificationStatus != "Delivered quietly" {
                Button("Enable notifications") {
                    model.requestNotificationPermission()
                }
                .buttonStyle(.borderedProminent)
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Direct message push")
                            .font(.headline)
                        Text(model.dmPushStatus)
                            .font(.caption)
                            .foregroundStyle(TaskifyTheme.secondaryText)
                    }
                    Spacer()
                    Text(model.dmPushEnabled ? "On" : "Off")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(model.dmPushEnabled ? TaskifyTheme.accent : TaskifyTheme.tertiaryText)
                }

                Picker(
                    "Notify me about",
                    selection: Binding(
                        get: { model.dmPushEnabled ? model.dmPushSelection : dmPushSelection },
                        set: { selection in
                            dmPushSelection = selection
                            if model.dmPushEnabled { model.setDMPushSelection(selection) }
                        }
                    )
                ) {
                    ForEach(DMPushNotificationSelection.allCases, id: \.self) { selection in
                        Text(selection.title).tag(selection)
                    }
                }
                .pickerStyle(.menu)

                if model.dmPushEnabled {
                    Text(model.dmPushRelayURL)
                        .font(.caption.monospaced())
                        .foregroundStyle(TaskifyTheme.secondaryText)
                        .textSelection(.enabled)
                    Button("Disable DM push", role: .destructive) {
                        Task { await model.disableDMPushNotifications() }
                    }
                    .buttonStyle(.bordered)
                } else {
                    TextField("wss://push.solife.me", text: $dmPushRelayURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textFieldStyle(.roundedBorder)
                    TextField("https://push.solife.me", text: $dmPushServerURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textFieldStyle(.roundedBorder)
                    Button("Enable DM push") {
                        Task {
                            await model.enableDMPushNotifications(
                                selection: dmPushSelection,
                                relayURL: dmPushRelayURL,
                                serverURL: dmPushServerURL
                            )
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }

                Text("The push server sends the same generic New Message alert to iPhone and Apple Watch, then Taskify fetches and decrypts the NIP-17 gift wrap on-device. The category choice controls decrypted follow-up handling; the generic arrival alert cannot be categorized until the notification extension ships. Payment amounts appear only after the wallet successfully redeems them. Apple and the relay do not receive the category, sender, amount, or message text.")
                    .font(.caption)
                    .foregroundStyle(TaskifyTheme.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
    }

    private var appearanceCard: some View {
        let photoAccents = TaskifyAppearanceSettings.backgroundAccents
        let selectedPhotoAccentIndex = TaskifyAppearanceSettings.selectedBackgroundAccentIndex
        let _ = appearanceRevision

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "paintpalette.fill")
                    .font(.title2)
                    .foregroundStyle(TaskifyTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Appearance")
                        .font(.headline)
                    Text("Personalize Taskify while keeping native materials and accessibility.")
                        .font(.caption)
                        .foregroundStyle(TaskifyTheme.secondaryText)
                }
            }

            Divider()

            Text("Accent color")
                .font(.subheadline.weight(.semibold))

            HStack(spacing: 10) {
                ForEach(TaskifyAccentChoice.presetChoices, id: \.self) { choice in
                    AppearanceAccentSwatch(
                        label: "\(choice.label) accent",
                        color: appearanceAccentColor(for: choice),
                        foregroundColor: TaskifyTheme.accentOn,
                        isSelected: accentChoiceRaw == choice.rawValue
                    ) {
                        accentChoiceRaw = choice.rawValue
                        TaskifyAppearanceSettings.selectAccent(choice)
                    }
                }

                if !photoAccents.isEmpty {
                    Divider()
                        .frame(height: 34)
                        .padding(.horizontal, 1)

                    ForEach(Array(photoAccents.enumerated()), id: \.offset) { index, accent in
                        AppearanceAccentSwatch(
                            label: "Photo accent \(index + 1), \(accent.hex)",
                            color: accent.taskifyColor,
                            foregroundColor: accent.prefersDarkForeground
                                ? TaskifyTheme.accentOn
                                : Color.white,
                            isSelected: accentChoiceRaw == TaskifyAccentChoice.background.rawValue
                                && selectedPhotoAccentIndex == index
                        ) {
                            accentChoiceRaw = TaskifyAccentChoice.background.rawValue
                            TaskifyAppearanceSettings.selectBackgroundAccent(at: index)
                        }
                    }
                }
            }

            if !photoAccents.isEmpty {
                Text("The last \(photoAccents.count == 1 ? "swatch is" : "\(photoAccents.count) swatches are") sampled from your background.")
                    .font(.caption2)
                    .foregroundStyle(TaskifyTheme.tertiaryText)
            }

            Text("Interface size")
                .font(.subheadline.weight(.semibold))
            Picker("Interface size", selection: Binding(
                get: { TaskifyInterfaceScale(rawValue: interfaceScaleRaw) ?? .system },
                set: { interfaceScaleRaw = $0.rawValue }
            )) {
                ForEach(TaskifyInterfaceScale.allCases, id: \.self) { scale in
                    Text(scale.label).tag(scale)
                }
            }
            .pickerStyle(.menu)

            Divider()

            if let image = TaskifyAppearanceSettings.backgroundImage {
                GeometryReader { proxy in
                    ZStack {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipped()
                            .blur(radius: backgroundIsBlurred ? 7 : 0)
                            .scaleEffect(backgroundIsBlurred ? 1.08 : 1.02)

                        Color.black.opacity(backgroundIsBlurred ? 0.10 : 0.04)
                    }
                }
                .frame(height: 118)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                Picker("Background clarity", selection: $backgroundIsBlurred) {
                    Text("Sharp").tag(false)
                    Text("Blurred").tag(true)
                }
                .pickerStyle(.segmented)
                .onChange(of: backgroundIsBlurred) { _, _ in
                    TaskifyAppearanceSettings.bumpRevision()
                }
            }

            HStack {
                PhotosPicker(selection: $backgroundPhotoItem, matching: .images) {
                    Label(
                        TaskifyAppearanceSettings.hasBackgroundImage ? "Change photo" : "Choose background",
                        systemImage: "photo"
                    )
                }
                .buttonStyle(.bordered)
                .disabled(backgroundPhotoIsLoading)

                if TaskifyAppearanceSettings.hasBackgroundImage {
                    Button("Remove", role: .destructive) {
                        TaskifyAppearanceSettings.removeBackgroundImage()
                        accentChoiceRaw = TaskifyAccentChoice.blue.rawValue
                        appearanceMessage = nil
                    }
                    .buttonStyle(.bordered)
                    .disabled(backgroundPhotoIsLoading)
                }

                if backgroundPhotoIsLoading {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if let appearanceMessage {
                Text(appearanceMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .taskifyGlass(cornerRadius: 24)
        .task {
            _ = TaskifyAppearanceSettings.ensureBackgroundAccents()
        }
    }

    private func loadBackgroundPhoto(_ item: PhotosPickerItem) async {
        backgroundPhotoIsLoading = true
        defer {
            backgroundPhotoItem = nil
            backgroundPhotoIsLoading = false
        }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                appearanceMessage = "That photo couldn't be loaded."
                return
            }
            try TaskifyAppearanceSettings.saveBackgroundImage(data: data)
            accentChoiceRaw = TaskifyAccentChoice.background.rawValue
            appearanceMessage = nil
        } catch {
            appearanceMessage = error.localizedDescription
        }
    }

    private func appearanceAccentColor(for choice: TaskifyAccentChoice) -> Color {
        TaskifyTheme.color(for: choice)
    }

    private func authenticatePrivateKey(reveal: Bool) {
        let account = model.identityNpub
        isAuthenticatingNsec = true
        Task {
            defer { isAuthenticatingNsec = false }
            do {
                try await authenticateForIdentity(
                    reason: reveal ? "Show your Taskify private key" : "Copy your Taskify private key"
                )
                guard account == model.identityNpub else { return }
                if reveal {
                    guard scenePhase != .background, expandedSettingsGroups.contains(Self.developerGroupTitle) else { return }
                    revealedNsec = try model.exportIdentityNsec()
                } else {
                    let key = try model.exportIdentityNsec()
                    let pasteboard = UIPasteboard.general
                    pasteboard.setItems(
                        [[UTType.plainText.identifier: key]],
                        options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)]
                    )
                    nsecCopyChangeCount = pasteboard.changeCount
                    npubCopied = false
                    KeyBackupSettings.markSaved()
                }
            } catch let error as LAError where error.code == .userCancel || error.code == .systemCancel {
                return
            } catch {
                nsecAuthError = error.localizedDescription
            }
        }
    }

    private func authenticateForIdentity(reason: String) async throws {
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        var authenticationError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authenticationError) else {
            if let authenticationError { throw authenticationError }
            throw IdentityAuthenticationError.unavailable
        }
        guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
            throw IdentityAuthenticationError.failed
        }
    }
}
