import Foundation
import Observation
import TaskifyCore
import UserNotifications

@MainActor
@Observable
final class BlossomRenewals {
    private typealias Reminder = BlossomRenewalWindow.Reminder
    private static let notificationPrefix = "taskify.blossom.renewal."

    private let purchases: BlossomStoragePurchases
    private let center = UNUserNotificationCenter.current()
    private var account = ""
    private var checkedAt: Date?
    private var inventory: Inventory?
    @ObservationIgnored private var scan: Task<Inventory, Error>?
    @ObservationIgnored private var scanID: UUID?
    @ObservationIgnored private var notificationRefreshID: UUID?
    @ObservationIgnored private var uploadRefresh: Task<Void, Never>?
    @ObservationIgnored private var renewalID: UUID?

    private(set) var eligibleFiles: [BlossomStorageBlob] = []
    private var reminderCoverage: Int64?
    var showsReminder: Bool { reminderCoverage != nil }
    var hasCheckedInventory: Bool { inventory != nil }
    private(set) var checkFailed = false
    private(set) var progress: (completed: Int, total: Int)?

    private struct Inventory {
        let window: BlossomRenewalWindow
        let files: [BlossomStorageBlob]
    }

    struct Result {
        var renewed = 0
        var unchanged = 0
        var failed = 0
    }

    init(purchases: BlossomStoragePurchases) {
        self.purchases = purchases
    }

    func markReminderPresented(for account: String) {
        guard let reminderCoverage, !account.isEmpty, account == self.account else { return }
        let key = Self.notificationPrefix(for: account) + "dismissedThrough"
        UserDefaults.standard.set(NSNumber(value: reminderCoverage), forKey: key)
        updateEligibility()
    }

    func selectAccount(_ account: String) async {
        guard self.account != account else { return }
        scan?.cancel()
        uploadRefresh?.cancel()
        uploadRefresh = nil
        scan = nil
        scanID = nil
        notificationRefreshID = nil
        renewalID = nil
        self.account = account
        checkedAt = nil
        inventory = nil
        checkFailed = false
        progress = nil
        updateEligibility()
        let pending = await center.pendingNotificationRequests()
        guard account == self.account else { return }
        let renewalRequests = pending.filter { $0.identifier.hasPrefix(Self.notificationPrefix) }
        let requestsByAccount = Dictionary(grouping: renewalRequests) {
            $0.content.userInfo[TaskifyNotificationContract.accountIDKey] as? String ?? ""
        }
        for (otherAccount, requests) in requestsByAccount where otherAccount != account {
            let removed = Set(requests.map(\.identifier))
            center.removePendingNotificationRequests(withIdentifiers: Array(removed))
            let prefix = Self.notificationPrefix(for: otherAccount)
            let retained = savedSchedule(prefix: prefix).filter { !removed.contains(prefix + String($0.fireAt)) }
            saveSchedule(retained, prefix: prefix)
        }
    }

    func attachmentUploaded(for account: String, model: AppModel) {
        guard accepts(account, model: model) else { return }
        uploadRefresh?.cancel()
        uploadRefresh = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await refresh(for: account, model: model, force: true)
        }
    }

    func refresh(for account: String, model: AppModel, force: Bool = false) async {
        guard accepts(account, model: model), progress == nil else { return }
        updateEligibility()
        if !force, let checkedAt, Date().timeIntervalSince(checkedAt) < 10 * 60 {
            await scheduleReminders(for: account, model: model)
            return
        }

        let id = UUID()
        if force { scan?.cancel() }
        else if scan != nil { return }
        scanID = id
        let task = Task { try await loadInventory(for: account, model: model) }
        scan = task
        defer {
            if scanID == id {
                scan = nil
                scanID = nil
            }
        }
        do {
            let current = try await task.value
            guard scanID == id, accepts(account, model: model) else { return }
            inventory = current
            checkedAt = Date()
            checkFailed = false
            updateEligibility()
            await scheduleReminders(for: account, model: model)
        } catch {
            guard scanID == id, !task.isCancelled, accepts(account, model: model) else { return }
            checkFailed = true
        }
    }

    func renewAll(for account: String, model: AppModel) async throws -> Result {
        guard accepts(account, model: model), progress == nil else {
            throw CancellationError()
        }
        scan?.cancel()
        scan = nil
        scanID = nil
        notificationRefreshID = nil
        let id = UUID()
        renewalID = id
        progress = (0, 0)
        let result: Result
        do {
            result = try await renewEligibleFiles(for: account, model: model, id: id)
        } catch {
            if renewalID == id {
                renewalID = nil
                progress = nil
            }
            throw error
        }
        guard renewalID == id else { throw CancellationError() }
        renewalID = nil
        progress = nil
        await refresh(for: account, model: model, force: true)
        if checkFailed, accepts(account, model: model) {
            await scheduleReminders(for: account, model: model)
        }
        return result
    }

    private func renewEligibleFiles(for account: String, model: AppModel, id: UUID) async throws -> Result {
        let current = try await loadInventory(for: account, model: model)
        guard renewalID == id, accepts(account, model: model) else { throw CancellationError() }
        let files = current.window.eligibleFiles(in: current.files, now: Self.timestamp)
        progress = (0, files.count)
        var result = Result()
        var extendedExpiries: [String: Int64] = [:]
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            guard renewalID == id, accepts(account, model: model) else { throw CancellationError() }
            do {
                let updated = try await purchases.protectBlob(file, for: account, model: model)
                if updated.tier == .protected, let newExpiry = updated.protectedUntil,
                   let previousExpiry = file.protectedUntil, newExpiry > previousExpiry {
                    result.renewed += 1
                    extendedExpiries[file.sha256] = newExpiry
                } else {
                    result.unchanged += 1
                }
            } catch {
                try Task.checkCancellation()
                result.failed += 1
            }
            guard renewalID == id, accepts(account, model: model) else { throw CancellationError() }
            progress = (index + 1, files.count)
        }
        let updatedFiles = current.files.map { file in
            var updated = file
            if let expiry = extendedExpiries[file.sha256] { updated.protectedUntil = expiry }
            return updated
        }
        inventory = Inventory(window: current.window, files: updatedFiles)
        updateEligibility()
        return result
    }

    private func loadInventory(for account: String, model: AppModel) async throws -> Inventory {
        let summary = try await purchases.summary(for: account, model: model)
        try Task.checkCancellation()
        // Encrypted attachments always occupy space, so an empty protected allowance needs no scan.
        let files = summary.protected.usedBytes == 0
            ? [] : try await purchases.protectedInventory(for: account, model: model)
        return Inventory(window: BlossomRenewalWindow(advertisedSeconds: summary.renewalWindowSeconds), files: files)
    }

    private func updateEligibility() {
        let now = Self.timestamp
        eligibleFiles = inventory.map { $0.window.eligibleFiles(in: $0.files, now: now) } ?? []
        reminderCoverage = nil
        let prefix = Self.notificationPrefix(for: account)
        let dismissal = UserDefaults.standard.object(forKey: prefix + "dismissedThrough") as? NSNumber
        let dismissedThrough = dismissal?.int64Value ?? now
        guard let inventory,
              let expiry = eligibleFiles.compactMap(\.protectedUntil).first(where: { $0 > dismissedThrough }) else { return }
        let lastReminder = savedSchedule(prefix: prefix).last { $0.fireAt <= now }
        if let lastReminder, expiry <= lastReminder.coversThrough {
            reminderCoverage = lastReminder.coversThrough
        } else {
            let next = inventory.window.reminders(expiries: [expiry], now: now, after: lastReminder, limit: 1).first
            if next?.fireAt == now { reminderCoverage = next?.coversThrough }
        }
    }

    private func scheduleReminders(for account: String, model: AppModel) async {
        guard let inventory else { return }
        let id = UUID()
        notificationRefreshID = id
        let settings = await center.notificationSettings()
        let requests = await center.pendingNotificationRequests()
        guard notificationRefreshID == id, accepts(account, model: model) else { return }

        let prefix = Self.notificationPrefix(for: account)
        let pending = Set(requests.map(\.identifier).filter { $0.hasPrefix(prefix) })
        let saved = savedSchedule(prefix: prefix)
        let now = Self.timestamp
        let lastReminder = saved.last { $0.fireAt <= now && !pending.contains(prefix + String($0.fireAt)) }
        var scheduled = lastReminder.map { [$0] } ?? []
        var desired: [Reminder] = []
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            desired = inventory.window.reminders(
                expiries: inventory.files.compactMap(\.protectedUntil), now: now + 5, after: lastReminder
            )
        default: break
        }
        let desiredIDs = Set(desired.map { prefix + String($0.fireAt) })
        center.removePendingNotificationRequests(withIdentifiers: Array(pending.subtracting(desiredIDs)))
        for reminder in desired {
            let identifier = prefix + String(reminder.fireAt)
            if !pending.contains(identifier) {
                let content = UNMutableNotificationContent()
                content.title = "Blossom attachments can be renewed"
                content.body = "Open Taskify to renew your expiring attachments together."
                content.sound = .default
                content.threadIdentifier = "taskify.blossom.renewals"
                content.userInfo = [
                    TaskifyNotificationContract.destinationKey: TaskifyNotificationContract.Destination.blossomStorage.rawValue,
                    TaskifyNotificationContract.accountIDKey: account,
                ]
                let delay = max(1, TimeInterval(reminder.fireAt) - Date().timeIntervalSince1970)
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
                do {
                    try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
                } catch { continue }
                guard notificationRefreshID == id, accepts(account, model: model) else {
                    if !accepts(account, model: model) {
                        center.removePendingNotificationRequests(withIdentifiers: [identifier])
                    }
                    return
                }
            }
            scheduled.append(reminder)
        }
        saveSchedule(scheduled, prefix: prefix)
    }

    private func savedSchedule(prefix: String) -> [Reminder] {
        UserDefaults.standard.data(forKey: prefix + "schedule")
            .flatMap { try? JSONDecoder().decode([Reminder].self, from: $0) } ?? []
    }

    private func saveSchedule(_ reminders: [Reminder], prefix: String) {
        let key = prefix + "schedule"
        if reminders.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(reminders) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private func accepts(_ account: String, model: AppModel) -> Bool {
        !account.isEmpty && self.account == account && model.isAccountActive && model.identityPublicKey == account
    }

    private static func notificationPrefix(for account: String) -> String {
        notificationPrefix + account + "."
    }

    private static var timestamp: Int64 { Int64(Date().timeIntervalSince1970) }
}
