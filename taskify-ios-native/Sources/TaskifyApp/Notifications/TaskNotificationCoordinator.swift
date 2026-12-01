import Foundation
import Observation
import TaskifyCore
#if os(iOS)
// The Mac app has no wallet: TaskifyWallet is linked only by the iPhone app.
import TaskifyWallet
#endif
import UserNotifications
#if canImport(AlarmKit)
import AlarmKit
import CryptoKit
import SwiftUI
#endif

enum TaskUrgentAlarmPreferences {
    private static let enabledKeysDefaultsKey = "taskify.notifications.urgentAlarmKeys"
    private static let lock = NSLock()

    static func isEnabled(for task: TaskItem, defaults: UserDefaults = .standard) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return Set(defaults.stringArray(forKey: enabledKeysDefaultsKey) ?? [])
            .contains(TaskifyUrgentAlarmContract.preferenceKey(for: task))
    }

    /// Reads the enabled-preference set once so batch callers (notification reschedules run per
    /// task over the whole snapshot) don't rebuild it — and relock — for every task.
    static func enabledPreferenceKeys(defaults: UserDefaults = .standard) -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(defaults.stringArray(forKey: enabledKeysDefaultsKey) ?? [])
    }

    static func setEnabled(
        _ enabled: Bool,
        for task: TaskItem,
        defaults: UserDefaults = .standard
    ) {
        lock.lock()
        defer { lock.unlock() }
        var keys = Set(defaults.stringArray(forKey: enabledKeysDefaultsKey) ?? [])
        let preferenceKey = TaskifyUrgentAlarmContract.preferenceKey(for: task)
        if enabled {
            keys.insert(preferenceKey)
            if preferenceKey.hasPrefix("series:") {
                keys.remove("task:" + task.id)
            }
        } else {
            keys.remove(preferenceKey)
            keys.remove("task:" + task.id)
        }
        defaults.set(keys.sorted(), forKey: enabledKeysDefaultsKey)
    }
}

actor TaskNotificationCoordinator {
    private static let taskIdentifierPrefix = TaskifyTaskReminderNotification.identifierPrefix
    private static let snoozeIdentifierPrefix = TaskifySnoozedTaskNotification.identifierPrefix
    private static let eventIdentifierPrefix = "taskify.event."
    private static let managedAlarmIDsDefaultsKey = "taskify.notifications.managedAlarmIDs"
    private let center: UNUserNotificationCenter
    private let defaults: UserDefaults
    private let presentationDelegate = NotificationPresentationDelegate()
    /// Set once when this AppModel is retired during an account switch. Actor reentrancy means a
    /// reschedule can already be suspended in a system call, so every post-await path must check
    /// this before touching the shared notification center again.
    private var isClosed = false

    init(
        center: UNUserNotificationCenter = .current(),
        defaults: UserDefaults = .standard
    ) {
        self.center = center
        self.defaults = defaults
        center.delegate = presentationDelegate
        Task { await TaskifyNotificationCategories.registerIfNeeded(center: center) }
    }

    /// Account switches must not leave old reminders or alarms actionable against the new model.
    func cancelAllScheduledNotifications() async {
        isClosed = true
        let pending = await center.pendingNotificationRequests()
        let identifiers = pending.map(\.identifier).filter {
            $0.hasPrefix(Self.taskIdentifierPrefix)
                || $0.hasPrefix(Self.snoozeIdentifierPrefix)
                || $0.hasPrefix(Self.eventIdentifierPrefix)
        }
        if !identifiers.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: identifiers)
        }
#if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            let manager = AlarmManager.shared
            let tracked = (defaults.stringArray(forKey: Self.managedAlarmIDsDefaultsKey) ?? [])
                .compactMap(UUID.init(uuidString:))
            for id in tracked { try? manager.cancel(id: id) }
        }
#endif
        defaults.removeObject(forKey: Self.managedAlarmIDsDefaultsKey)
    }

    func reschedule(
        accountID: String,
        tasks: [TaskItem],
        events: [TaskifyEvent] = [],
        requestPermission: Bool,
        now: Date = Date()
    ) async -> String {
        guard !isClosed else { return "Unavailable" }
        var settings = await center.notificationSettings()
        guard !isClosed else { return "Unavailable" }
        if requestPermission, settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .badge, .sound])
            settings = await center.notificationSettings()
        }

        let alarmedTaskIDs = await rescheduleUrgentAlarms(
            accountID: accountID,
            tasks: tasks,
            requestPermission: requestPermission,
            now: now
        )
        guard !isClosed else { return "Unavailable" }

        let pending = await center.pendingNotificationRequests()
        guard !isClosed else { return "Unavailable" }
        let openTaskIDs = Set(tasks.lazy.filter { !$0.isDeleted && !$0.completed }.map(\.id))
        let pendingSnoozes = pending.filter {
            $0.identifier.hasPrefix(Self.snoozeIdentifierPrefix)
        }
        let validSnoozes = pendingSnoozes.filter { request in
            let userInfo = request.content.userInfo
            guard userInfo[TaskifyNotificationContract.accountIDKey] as? String == accountID,
                  let taskID = userInfo[TaskifyNotificationContract.taskIDKey] as? String else {
                return false
            }
            return openTaskIDs.contains(taskID)
        }
        let invalidSnoozeIDs = Set(pendingSnoozes.map(\.identifier))
            .subtracting(validSnoozes.map(\.identifier))
        let existingIDs = pending
            .map(\.identifier)
            .filter {
                $0.hasPrefix(Self.taskIdentifierPrefix)
                    || $0.hasPrefix(Self.eventIdentifierPrefix)
            }
        let identifiersToRemove = existingIDs + Array(invalidSnoozeIDs)
        if !identifiersToRemove.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: Array(identifiersToRemove))
        }

        guard Self.canSchedule(settings.authorizationStatus) else {
            return Self.label(for: settings.authorizationStatus)
        }

        let taskReminders = tasks
            .flatMap { task in
                TaskifyTaskReminderNotification.notifications(for: task, accountID: accountID, after: now)
                    // A successfully scheduled urgent alarm replaces only the ordinary
                    // notification at the exact due time. Earlier reminder notifications remain.
                    .filter { !(alarmedTaskIDs.contains(task.id) && $0.reminder.minutesBefore == 0) }
                    .map(ScheduledReminder.init(task:))
            }
        let urgentEnabledKeys = TaskUrgentAlarmPreferences.enabledPreferenceKeys(defaults: defaults)
        let urgentFallbacks = tasks.compactMap { task -> ScheduledReminder? in
            guard urgentEnabledKeys.contains(TaskifyUrgentAlarmContract.preferenceKey(for: task)),
                  TaskifyUrgentAlarmContract.isEligible(task, now: now),
                  !alarmedTaskIDs.contains(task.id),
                  !(task.reminders ?? []).contains(where: { $0.minutesBefore == 0 }),
                  let dueDate = task.dueDate else { return nil }
            return ScheduledReminder(
                identifier: Self.taskIdentifierPrefix + task.id + ".urgent-fallback",
                title: task.title,
                body: "Urgent task due now",
                userInfo: [
                    TaskifyNotificationContract.accountIDKey: accountID,
                    TaskifyNotificationContract.taskIDKey: task.id,
                    TaskifyNotificationContract.boardIDKey: task.boardID,
                ],
                categoryIdentifier: TaskifyNotificationContract.taskCategoryIdentifier,
                fireDate: dueDate
            )
        }
        let eventReminders = events
            .filter { !$0.isDeleted }
            .flatMap { event in
                event.reminderFireDates().compactMap { reminder, fireDate -> ScheduledReminder? in
                    guard fireDate > now.addingTimeInterval(1) else { return nil }
                    var userInfo = [
                        TaskifyNotificationContract.accountIDKey: accountID,
                        "eventID": event.id,
                    ]
                    if let boardID = event.boardID { userInfo["boardID"] = boardID }
                    return ScheduledReminder(
                        identifier: Self.eventIdentifierPrefix + event.id + "." + reminder.rawValue,
                        title: event.title,
                        body: reminder.eventLabel,
                        userInfo: userInfo,
                        categoryIdentifier: nil,
                        fireDate: fireDate
                    )
                }
            }
        let upcoming = (taskReminders + urgentFallbacks + eventReminders)
            .sorted { $0.fireDate < $1.fireDate }
            // Preserve the headroom this scheduler already leaves below the system limit while
            // making active snoozes part of the same request budget.
            .prefix(max(0, 60 - validSnoozes.count))

        for scheduled in upcoming {
            guard !Task.isCancelled, !isClosed else { break }
            let request = scheduled.request
            try? await center.add(request)
            if isClosed {
                center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
                return "Unavailable"
            }
        }
        return Self.label(for: settings.authorizationStatus)
    }

    /// Schedules one task's reminders now, for a process that added the task without the app
    /// rescheduling (Siri and Shortcuts). Without this a reminder set by voice would wait for
    /// the next time the app was opened. The app's next full reschedule replaces these, since
    /// the identifiers are the same. Returns false when Taskify may not notify; it never asks.
    @discardableResult
    static func scheduleReminders(
        for task: TaskItem,
        accountID: String,
        center: UNUserNotificationCenter = .current(),
        now: Date = Date()
    ) async -> Bool {
        let settings = await center.notificationSettings()
        guard canSchedule(settings.authorizationStatus) else { return false }
        await TaskifyNotificationCategories.registerIfNeeded(center: center)
        for notification in TaskifyTaskReminderNotification.notifications(
            for: task,
            accountID: accountID,
            after: now
        ) {
            try? await center.add(ScheduledReminder(task: notification).request)
        }
        return true
    }

    /// Schedules a single device-local follow-up without changing the task's saved reminder
    /// offsets. Its stable request identifier makes repeated snoozes replace one another.
    @discardableResult
    func snooze(
        task: TaskItem,
        accountID: String,
        now: Date = Date()
    ) async -> Bool {
        guard !isClosed,
              let notification = TaskifySnoozedTaskNotification.notification(
                for: task,
                accountID: accountID,
                after: now
              ) else { return false }
        let settings = await center.notificationSettings()
        guard !isClosed, Self.canSchedule(settings.authorizationStatus) else { return false }
        await TaskifyNotificationCategories.registerIfNeeded(center: center)
        guard !isClosed else { return false }

        let request = ScheduledReminder(snoozedTask: notification).request
        center.removeDeliveredNotifications(withIdentifiers: [request.identifier])
        do {
            try await center.add(request)
            if isClosed {
                center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
                return false
            }
            return true
        } catch {
            return false
        }
    }

    /// Whether Taskify may post notifications, without asking.
    static func canNotify(center: UNUserNotificationCenter = .current()) async -> Bool {
        canSchedule(await center.notificationSettings().authorizationStatus)
    }

    func requestUrgentAlarmAuthorization() async -> Bool {
#if canImport(AlarmKit)
        guard #available(iOS 26.0, *) else { return false }
        let manager = AlarmManager.shared
        if manager.authorizationState == .authorized { return true }
        guard manager.authorizationState == .notDetermined else { return false }
        do {
            return try await manager.requestAuthorization() == .authorized
        } catch {
            return false
        }
#else
        return false
#endif
    }

    private func rescheduleUrgentAlarms(
        accountID: String,
        tasks: [TaskItem],
        requestPermission: Bool,
        now: Date
    ) async -> Set<String> {
#if canImport(AlarmKit)
        guard #available(iOS 26.0, *) else { return [] }
        guard !isClosed else { return [] }

        let manager = AlarmManager.shared
        let trackedIDs = (defaults.stringArray(forKey: Self.managedAlarmIDsDefaultsKey) ?? [])
            .compactMap(UUID.init(uuidString:))
        for id in trackedIDs {
            try? manager.cancel(id: id)
        }
        defaults.removeObject(forKey: Self.managedAlarmIDsDefaultsKey)

        let urgentEnabledKeys = TaskUrgentAlarmPreferences.enabledPreferenceKeys(defaults: defaults)
        let urgentTasks = tasks
            .filter { task in
                urgentEnabledKeys.contains(TaskifyUrgentAlarmContract.preferenceKey(for: task))
                    && TaskifyUrgentAlarmContract.isEligible(task, now: now)
            }
            .sorted { ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture) }
        guard !urgentTasks.isEmpty else { return [] }

        var authorization = manager.authorizationState
        if requestPermission, authorization == .notDetermined {
            authorization = (try? await manager.requestAuthorization()) ?? .notDetermined
        }
        guard authorization == .authorized, !isClosed else { return [] }

        var scheduledAlarmIDs: [UUID] = []
        var scheduledTaskIDs = Set<String>()
        for task in urgentTasks {
            guard !Task.isCancelled, !isClosed, let dueDate = task.dueDate else { break }
            let id = Self.urgentAlarmID(accountID: accountID, taskID: task.id)
            do {
                let presentation = AlarmPresentation(
                    alert: Self.urgentAlarmAlert(title: task.title)
                )
                let attributes = AlarmAttributes(
                    presentation: presentation,
                    metadata: TaskifyUrgentAlarmMetadata(
                        accountID: accountID,
                        taskID: task.id,
                        boardID: task.boardID
                    ),
                    tintColor: Color(red: 0.12, green: 0.57, blue: 1)
                )
                let configuration = AlarmManager.AlarmConfiguration.alarm(
                    schedule: .fixed(dueDate),
                    attributes: attributes
                )
                _ = try await manager.schedule(id: id, configuration: configuration)
                if isClosed {
                    try? manager.cancel(id: id)
                    return []
                }
                scheduledAlarmIDs.append(id)
                scheduledTaskIDs.insert(task.id)
            } catch {
                // Keep scheduling later alarms if one request hits a transient system limit.
                continue
            }
        }
        guard !isClosed else { return [] }
        defaults.set(
            scheduledAlarmIDs.map(\.uuidString),
            forKey: Self.managedAlarmIDsDefaultsKey
        )
        return scheduledTaskIDs
#else
        return []
#endif
    }

#if canImport(AlarmKit)
    @available(iOS 26.0, *)
    private static func urgentAlarmAlert(title: String) -> AlarmPresentation.Alert {
        let localizedTitle = LocalizedStringResource(stringLiteral: title)
        if #available(iOS 26.1, *) {
            return AlarmPresentation.Alert(title: localizedTitle)
        }
        return AlarmPresentation.Alert(
            title: localizedTitle,
            stopButton: AlarmButton(
                text: "Stop",
                textColor: .white,
                systemImageName: "stop.fill"
            )
        )
    }

    private static func urgentAlarmID(accountID: String, taskID: String) -> UUID {
        let digest = SHA256.hash(data: Data(("taskify.urgent.\(accountID)." + taskID).utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
#endif

    private static func canSchedule(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral: true
        case .notDetermined, .denied: false
        @unknown default: false
        }
    }

    private static func label(for status: UNAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: "Not requested"
        case .denied: "Disabled in iOS Settings"
        case .authorized: "Enabled"
        case .provisional: "Delivered quietly"
        case .ephemeral: "Temporarily enabled"
        @unknown default: "Unavailable"
        }
    }
}

#if canImport(AlarmKit)
@available(iOS 26.0, *)
private struct TaskifyUrgentAlarmMetadata: AlarmMetadata {
    var accountID: String
    var taskID: String
    var boardID: String
}
#endif

private struct ScheduledReminder: Sendable {
    var identifier: String
    var title: String
    var body: String
    var userInfo: [String: String]
    var categoryIdentifier: String?
    var fireDate: Date

    init(
        identifier: String,
        title: String,
        body: String,
        userInfo: [String: String],
        categoryIdentifier: String?,
        fireDate: Date
    ) {
        self.identifier = identifier
        self.title = title
        self.body = body
        self.userInfo = userInfo
        self.categoryIdentifier = categoryIdentifier
        self.fireDate = fireDate
    }

    init(task notification: TaskifyTaskReminderNotification) {
        self.init(
            identifier: notification.identifier,
            title: notification.title,
            body: notification.body,
            userInfo: notification.userInfo,
            categoryIdentifier: TaskifyNotificationContract.taskCategoryIdentifier,
            fireDate: notification.fireDate
        )
    }

    init(snoozedTask notification: TaskifySnoozedTaskNotification) {
        self.init(
            identifier: notification.identifier,
            title: notification.title,
            body: notification.body,
            userInfo: notification.userInfo,
            categoryIdentifier: TaskifyNotificationContract.taskCategoryIdentifier,
            fireDate: notification.fireDate
        )
    }

    var request: UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = userInfo
        if let categoryIdentifier {
            content.categoryIdentifier = categoryIdentifier
        }
        var components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: fireDate
        )
        components.timeZone = Calendar.current.timeZone
        return UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        )
    }
}

#if os(iOS)
struct DMPushRedeemedPaymentReceipt: Sendable {
    let eventID: String
    let amount: UInt64
    let senderPublicKey: String
}

actor WalletPaymentNotificationCoordinator {
    private static let identifierPrefix = "taskify.wallet.lightning."
    private static let ecashIdentifierPrefix = "taskify.wallet.ecash."
    private static let cashuRequestIdentifierPrefix = "taskify.wallet.cashu-request."
    /// The wallet's recovery pipelines can re-surface a payment that was already fully received in
    /// a past session — e.g. a durable delivery queue whose entry didn't get cleared before the app
    /// was interrupted, or the same payment matching more than one recovery pipeline. Those
    /// pipelines still legitimately return a "receipt" for it (the alternative is silently losing
    /// track of genuinely-interrupted payments), so the dedup belongs here, at the point a
    /// notification is about to be shown to the user: each of the three notification-worthy
    /// identifiers below is durably remembered once shown, and never shown again, regardless of how
    /// many more times the underlying recovery logic re-reports the same payment.
    private static let deliveredIdentifiersKey = "taskify.wallet.notifiedPaymentIdentifiers"
    private static let maximumTrackedIdentifiers = 500
    private let center: UNUserNotificationCenter
    private let defaults: UserDefaults

    init(center: UNUserNotificationCenter = .current(), defaults: UserDefaults = .standard) {
        self.center = center
        self.defaults = defaults
    }

    func requestAuthorizationIfNeeded() async {
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    func notifyPayments(_ quotes: [CashuLightningReceiveQuote]) async {
        guard !quotes.isEmpty else { return }
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        case .notDetermined, .denied:
            return
        @unknown default:
            return
        }

        for quote in quotes {
            let identifier = Self.identifierPrefix + quote.id
            guard !hasAlreadyNotified(identifier) else { continue }
            let amount = quote.issuedAmount > 0 ? quote.issuedAmount : quote.amount
            let content = UNMutableNotificationContent()
            content.title = "Lightning payment received"
            content.body = "\(amount.formatted()) sats were added to your Taskify wallet."
            content.sound = .default
            content.userInfo = [
                "lightningQuoteID": quote.id,
                "mintURL": quote.mintURL,
                "amount": amount,
                TaskifyNotificationContract.destinationKey:
                    TaskifyNotificationContract.Destination.wallet.rawValue,
            ]
            let request = UNNotificationRequest(
                identifier: identifier,
                content: content,
                trigger: nil
            )
            try? await center.add(request)
            markNotified(identifier)
        }
    }

    func notifyEcashReceipts(_ receipts: [CashuRecoveredReceive]) async {
        guard !receipts.isEmpty else { return }
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        case .notDetermined, .denied:
            return
        @unknown default:
            return
        }

        for receipt in receipts {
            let identifier = Self.ecashIdentifierPrefix + receipt.pending.id
            guard !hasAlreadyNotified(identifier) else { continue }
            let content = UNMutableNotificationContent()
            content.title = "Payment Received"
            content.sound = .default
            content.userInfo = [
                "pendingReceiveID": receipt.pending.id,
                "mintURL": receipt.pending.mintURL,
                "amount": receipt.receivedAmount,
                TaskifyNotificationContract.destinationKey:
                    TaskifyNotificationContract.Destination.wallet.rawValue,
            ]
            let request = UNNotificationRequest(
                identifier: identifier,
                content: content,
                trigger: nil
            )
            try? await center.add(request)
            markNotified(identifier)
        }
    }

    func notifyCashuRequestReceipts(
        _ receipts: [CashuPaymentRequestReceipt],
        senderNames: [String: String] = [:]
    ) async {
        guard !receipts.isEmpty else { return }
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        case .notDetermined, .denied:
            return
        @unknown default:
            return
        }

        for receipt in receipts {
            let identifier = Self.cashuRequestIdentifierPrefix + receipt.eventID
            guard !hasAlreadyNotified(identifier) else { continue }
            let content = UNMutableNotificationContent()
            content.title = "Payment Received"
            let sender = senderNames[receipt.senderPublicKey.lowercased()]
            content.body = sender.map { "\(receipt.amount.formatted()) sats from \($0)" }
                ?? "\(receipt.amount.formatted()) sats"
            content.sound = .default
            content.userInfo = [
                "cashuPaymentRequestID": receipt.requestID,
                "nostrEventID": receipt.eventID,
                "mintURL": receipt.mintURL,
                "amount": receipt.amount,
                TaskifyNotificationContract.destinationKey:
                    TaskifyNotificationContract.Destination.wallet.rawValue,
            ]
            let request = UNNotificationRequest(
                identifier: identifier,
                content: content,
                trigger: nil
            )
            try? await center.add(request)
            markNotified(identifier)
        }
    }

    func notifyDMPushPaymentReceived(
        _ receipts: [DMPushRedeemedPaymentReceipt],
        senderNames: [String: String]
    ) async {
        guard !receipts.isEmpty else { return }
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        case .notDetermined, .denied:
            return
        @unknown default:
            return
        }
        for receipt in receipts {
            let identifier = Self.ecashIdentifierPrefix + receipt.eventID
            guard !hasAlreadyNotified(identifier) else { continue }
            let content = UNMutableNotificationContent()
            content.title = "Payment Received"
            let sender = senderNames[receipt.senderPublicKey.lowercased()]
            content.body = sender.map { "\(receipt.amount.formatted()) sats from \($0)" }
                ?? "\(receipt.amount.formatted()) sats"
            content.sound = .default
            content.userInfo = [
                "nostrEventID": receipt.eventID,
                "amount": receipt.amount,
                TaskifyNotificationContract.destinationKey:
                    TaskifyNotificationContract.Destination.wallet.rawValue,
            ]
            let request = UNNotificationRequest(
                identifier: identifier,
                content: content,
                trigger: nil
            )
            try? await center.add(request)
            markNotified(identifier)
        }
    }

    private func hasAlreadyNotified(_ identifier: String) -> Bool {
        deliveredIdentifiers().contains(identifier)
    }

    private func markNotified(_ identifier: String) {
        var identifiers = deliveredIdentifiers()
        identifiers.append(identifier)
        if identifiers.count > Self.maximumTrackedIdentifiers {
            identifiers.removeFirst(identifiers.count - Self.maximumTrackedIdentifiers)
        }
        defaults.set(identifiers, forKey: Self.deliveredIdentifiersKey)
    }

    private func deliveredIdentifiers() -> [String] {
        defaults.stringArray(forKey: Self.deliveredIdentifiersKey) ?? []
    }
}
#endif

private final class NotificationPresentationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo.reduce(
            into: [String: String]()
        ) { result, pair in
            guard let key = pair.key as? String, let value = pair.value as? String else { return }
            result[key] = value
        }
        let remotePreviewDestination: TaskifyNotificationContract.Destination? = {
            guard let taskify = response.notification.request.content.userInfo["taskify"]
                as? [String: Any],
                  taskify["type"] as? String == "dm-preview" else { return nil }
            return .chat
        }()
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let destination = TaskifyNotificationContract.destination(userInfo: userInfo)
            ?? remotePreviewDestination {
            if destination == .blossomStorage, response.notification.request.trigger is UNPushNotificationTrigger {
                completionHandler()
                return
            }
            Task { @MainActor in
                TaskNotificationNavigationRouter.shared.route(
                    to: destination,
                    accountID: userInfo[TaskifyNotificationContract.accountIDKey]?
                        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                )
                completionHandler()
            }
            return
        }
        guard let action = TaskifyNotificationContract.action(
            for: response.actionIdentifier,
            userInfo: userInfo,
            responseText: (response as? UNTextInputNotificationResponse)?.userText
        ) else {
            completionHandler()
            return
        }
        // Task reminder actions are local-only; a pushed notification cannot mutate or snooze a
        // task even if an untrusted payload names this category and copies the action metadata.
        if action.isTaskAction,
           response.notification.request.trigger is UNPushNotificationTrigger {
            completionHandler()
            return
        }

        Task { @MainActor in
            await TaskNotificationActionRouter.shared.handle(action)
            completionHandler()
        }
    }
}

/// Holds a notification-tap destination until SwiftUI is ready to select the corresponding tab.
/// Keeping the pending value in memory covers both a running app and the cold-launch interval.
@Observable
@MainActor
final class TaskNotificationNavigationRouter {
    static let shared = TaskNotificationNavigationRouter()

    private(set) var pendingDestination: TaskifyNotificationContract.Destination?
    private var pendingAccountID: String?

    private init() {}

    func route(to destination: TaskifyNotificationContract.Destination, accountID: String?) {
        // Wallet notifications are intentionally device-wide because the cashu/NWC wallet is not
        // partitioned by Nostr account. Every account-owned destination must carry its account.
        if destination == .wallet,
           accountID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            pendingDestination = destination
            pendingAccountID = nil
            return
        }
        guard let accountID = accountID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(), !accountID.isEmpty else {
            pendingDestination = nil
            pendingAccountID = nil
            return
        }
        pendingDestination = destination
        pendingAccountID = accountID
    }

    func consumeDestination(for accountID: String) -> TaskifyNotificationContract.Destination? {
        defer {
            pendingDestination = nil
            pendingAccountID = nil
        }
        if pendingDestination == .wallet, pendingAccountID == nil { return pendingDestination }
        guard TaskifyAccountScope.isSame(pendingAccountID, accountID) else { return nil }
        return pendingDestination
    }
}

/// Bridges a notification response delivered by iOS to the already-running model. The fallback
/// queue covers the very short launch interval before SwiftUI has registered the model.
@MainActor
final class TaskNotificationActionRouter {
    static let shared = TaskNotificationActionRouter()

    private weak var model: AppModel?
    private var pendingActions: [TaskifyNotificationContract.Action] = []

    private init() {}

    func register(model: AppModel) {
        self.model = model
        let actions = pendingActions
        pendingActions.removeAll()
        Task {
            for action in actions {
                let deadline = Date().addingTimeInterval(15)
                while model.identityPublicKey.isEmpty, model.isLoading, Date() < deadline,
                      !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                await handle(action)
            }
        }
    }

    func unregister(model: AppModel) {
        if self.model === model { self.model = nil }
    }

    func handle(_ action: TaskifyNotificationContract.Action) async {
        guard let model else {
            if !pendingActions.contains(action) {
                pendingActions.append(action)
            }
            return
        }
        guard model.identityPublicKey == action.accountID else { return }

        switch action {
        case .completeTask(_, let taskID):
            await model.completeTaskFromNotification(taskID)
        case .snoozeTask(_, let taskID):
            await model.snoozeTaskFromNotification(taskID)
        case .reply(_, let target, let text):
            await model.replyToDirectMessageFromNotification(to: target, text: text)
        }
    }
}
