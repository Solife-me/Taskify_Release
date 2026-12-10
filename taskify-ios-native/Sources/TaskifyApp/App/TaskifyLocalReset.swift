import BackgroundTasks
import CoreSpotlight
import Foundation
import Security
import TaskifyCore
import UIKit
import UserNotifications
import WidgetKit
#if canImport(AlarmKit)
import AlarmKit
#endif

/// A pending reset is kept outside the data being erased. Running it before the workspace
/// starts keeps the old sync engine and store from writing data back during deletion.
@MainActor
enum TaskifyLocalReset {
    private static let files = FileManager.default

    private static var marker: URL {
        URL.libraryDirectory
            .appendingPathComponent("TaskifyLocalReset", isDirectory: true)
            .appendingPathComponent("pending")
    }

    static func request() throws {
        var directory = marker.deletingLastPathComponent()
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try Data().write(to: marker, options: [.atomic, .noFileProtection])
    }

    static func finishIfRequested() throws {
        do {
            _ = try files.attributesOfItem(atPath: marker.path)
        } catch let error as CocoaError where isMissing(error) {
            return
        }

        // Match the Nostr identities across current and legacy Keychain access groups.
        // Other items in the native service and iCloud recovery are outside this reset.
        for (service, account) in [
            ("solife.me.Taskify.Native", "nostr-identity-private-key"),
            ("TaskifyShareIdentity", "nostr"),
        ] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
        }

        if TaskifySharedContainer.isAvailable() {
            try removeItem(TaskifySharedContainer.storeDirectory())
        }
        if TaskifySharedContainer.groupDirectory(appGroupID: ShareTransferStore.groupID) != nil {
            let shareDirectory = try ShareTransferStore.root()
            try removeItem(shareDirectory.appendingPathComponent("account.json"))
            for job in ShareTransferStore.all() { TaskifyShareUploadSession.cancel(job) }
            try removeItem(shareDirectory)
        }

        let support = URL.applicationSupportDirectory
        let native = support.appendingPathComponent("TaskifyNative", isDirectory: true)
        // Legacy wallet files may still exist after an upgrade. Keep them opaque to the app.
        try removeContents(of: support, keeping: ["TaskifyNative", "TaskifyWallet"])
        try removeContents(
            of: native,
            keeping: ["Wallet", "nwc-sweep-journal.json"],
            preservingPrefix: "nwc-token-sweep-"
        )
        for directory in [URL.cachesDirectory, .documentsDirectory, files.temporaryDirectory] {
            try removeContents(of: directory)
        }

        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: TaskifyBackgroundSyncCoordinator.refreshIdentifier)
        UIApplication.shared.unregisterForRemoteNotifications()
        let notifications = UNUserNotificationCenter.current()
        notifications.removeAllPendingNotificationRequests()
        notifications.removeAllDeliveredNotifications()
        notifications.setBadgeCount(0, withCompletionHandler: nil)
#if canImport(AlarmKit)
        if #available(iOS 26.0, *), AlarmManager.shared.authorizationState == .authorized {
            let manager = AlarmManager.shared
            for alarm in try manager.alarms { try manager.cancel(id: alarm.id) }
        }
#endif
        TaskifyShareSuggestions.clear()
        CSSearchableIndex.default().deleteAllSearchableItems()
        URLCache.shared.removeAllCachedResponses()

        for suite in [TaskifySharedContainer.appGroupID, ShareTransferStore.groupID] {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        if let appID = Bundle.main.bundleIdentifier {
            let defaults = UserDefaults.standard
            let legacyPrefixes = ["taskify.wallet.", "taskify.lightningAddress.", "taskify.npubCash.", "taskify.solife."]
            let keys = defaults.persistentDomain(forName: appID)?.keys.sorted() ?? []
            for key in keys where !legacyPrefixes.contains(where: { key.hasPrefix($0) }) {
                defaults.removeObject(forKey: key)
            }
        }
        WidgetCenter.shared.reloadAllTimelines()
        // Any failure above keeps the marker so the next launch retries before reading data.
        try files.removeItem(at: marker)
    }

    private static func removeContents(
        of directory: URL,
        keeping preserved: Set<String> = [],
        preservingPrefix: String? = nil
    ) throws {
        let entries: [URL]
        do {
            entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where isMissing(error) {
            return
        }
        for entry in entries {
            let name = entry.lastPathComponent
            guard !preserved.contains(name),
                  preservingPrefix.map({ !name.hasPrefix($0) }) ?? true else { continue }
            try removeItem(entry)
        }
    }

    private static func removeItem(_ url: URL) throws {
        do {
            try files.removeItem(at: url)
        } catch let error as CocoaError where isMissing(error) {
            // Absent on fresh installs, and expected if we are retrying a partial reset.
        }
    }

    private static func isMissing(_ error: CocoaError) -> Bool {
        error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
    }
}
