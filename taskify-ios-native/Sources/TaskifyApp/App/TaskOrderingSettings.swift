import Foundation
import TaskifyCore

/// Local device setting for where a quick-added task lands within its column, matching the
/// PWA's `newTaskPosition` setting.
enum TaskOrderingSettings {
    private static let positionKey = "taskify.newTaskPosition"

    /// Defaults to top, matching the PWA.
    static var position: NewTaskPosition { position(defaults: .standard) }

    static func position(defaults: UserDefaults) -> NewTaskPosition {
        defaults.string(forKey: positionKey).flatMap(NewTaskPosition.init(rawValue:)) ?? .top
    }

    static func setPosition(_ position: NewTaskPosition, defaults: UserDefaults = .standard) {
        defaults.set(position.rawValue, forKey: positionKey)
    }
}

/// Local PWA-compatible week-boundary preference. The PWA deliberately offers these three
/// common starts rather than inheriting a locale value that may differ across collaborators.
enum WeekLayoutSettings {
    private static let startKey = "taskify.weekStart"

    static var start: WeekdayColumn { start(defaults: .standard) }

    static func start(defaults: UserDefaults) -> WeekdayColumn {
        guard let stored = defaults.string(forKey: startKey),
              let weekday = WeekdayColumn(rawValue: stored),
              WeekdayColumn.supportedWeekStarts.contains(weekday) else {
            return .sunday
        }
        return weekday
    }

    static func setStart(_ weekday: WeekdayColumn, defaults: UserDefaults = .standard) {
        guard WeekdayColumn.supportedWeekStarts.contains(weekday) else { return }
        defaults.set(weekday.rawValue, forKey: startKey)
    }
}

/// Local presentation preferences shared by Settings and the native board/task cards. These
/// mirror the PWA's `completedTab` and `hideCompletedSubtasks` settings while remaining
/// device-specific appearance choices rather than synced board/task data.
enum TaskPresentationSettings {
    static let completedTabKey = "taskify.view.completedTab"
    static let hideCompletedSubtasksKey = "taskify.view.hideCompletedSubtasks"
    static let showFullWeekRecurringKey = "taskify.view.showFullWeekRecurring"

    static let completedTabDefault = true
    static let hideCompletedSubtasksDefault = false
    static let showFullWeekRecurringDefault = false
}

/// Device-local Chat retention, using the same identifiers and default as the PWA. The selected
/// value is also mirrored into the encrypted account backup when one is connected.
enum ChatHistorySettings {
    static let pwaSettingsKey = "chatMessageRetention"
    private static let retentionKey = "taskify.chat.messageRetention"

    static var retention: ChatMessageRetention { retention(defaults: .standard) }

    static func retention(defaults: UserDefaults) -> ChatMessageRetention {
        defaults.string(forKey: retentionKey)
            .flatMap(ChatMessageRetention.init(rawValue:)) ?? .forever
    }

    static func setRetention(_ retention: ChatMessageRetention, defaults: UserDefaults = .standard) {
        defaults.set(retention.rawValue, forKey: retentionKey)
    }
}

enum ChatAttachmentSettings {
    private static let retentionKey = "taskify.chat.attachmentRetention"

    static func retention(defaults: UserDefaults) -> ChatAttachmentRetention {
        defaults.string(forKey: retentionKey)
            .flatMap(ChatAttachmentRetention.init(rawValue:)) ?? .forever
    }

    static func setRetention(_ retention: ChatAttachmentRetention, defaults: UserDefaults) {
        defaults.set(retention.rawValue, forKey: retentionKey)
    }
}
