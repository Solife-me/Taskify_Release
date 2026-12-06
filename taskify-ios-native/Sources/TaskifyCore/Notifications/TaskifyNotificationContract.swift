import Foundation

/// Stable identifiers shared by Taskify's notification scheduler and response handler.
///
/// Keeping the parsing here makes notification actions deterministic and testable without asking
/// the app target's `UNUserNotificationCenterDelegate` to infer anything from display text.
public enum TaskifyNotificationContract {
    public static let taskCategoryIdentifier = "me.solife.taskify.notification.task"
    public static let completeTaskActionIdentifier = "me.solife.taskify.notification.complete-task"
    public static let snoozeTaskActionIdentifier = "me.solife.taskify.notification.snooze-task"
    public static let accountIDKey = "taskifyAccountID"
    public static let taskIDKey = "taskID"
    public static let boardIDKey = "boardID"
    public static let destinationKey = "taskifyDestination"
    public static let directMessageCategoryIdentifier = "me.solife.taskify.notification.direct-message"
    public static let replyDirectMessageActionIdentifier = "me.solife.taskify.notification.reply-direct-message"
    /// Added by the Notification Service Extension after decryption. Like the destination, these
    /// stay on the device and are never sent through APNs or the push relay.
    public static let conversationIDKey = "taskifyConversationID"
    public static let conversationKindKey = "taskifyConversationKind"

    public enum Destination: String, Equatable, Sendable {
        case chat
        case wallet
        case blossomStorage
    }

    /// Where an inline notification reply is sent. A group ID is a 64-character hash just like a
    /// public key, so the kind travels with the ID instead of being guessed from its value.
    public struct ReplyTarget: Equatable, Sendable {
        public let conversationID: String
        public let isGroup: Bool

        public init(conversationID: String, isGroup: Bool) {
            self.conversationID = conversationID.lowercased()
            self.isGroup = isGroup
        }

        public var userInfo: [String: String] {
            [
                TaskifyNotificationContract.conversationIDKey: conversationID,
                TaskifyNotificationContract.conversationKindKey: isGroup ? "group" : "direct",
            ]
        }
    }

    public enum Action: Equatable, Sendable {
        case completeTask(accountID: String, taskID: String)
        case snoozeTask(accountID: String, taskID: String)
        case reply(accountID: String, to: ReplyTarget, text: String)

        public var accountID: String {
            switch self {
            case .completeTask(let accountID, _),
                 .snoozeTask(let accountID, _),
                 .reply(let accountID, _, _):
                accountID
            }
        }

        public var isTaskAction: Bool {
            switch self {
            case .completeTask, .snoozeTask: true
            case .reply: false
            }
        }
    }

    /// `responseText` is the text the user typed into a text-input action, when there is one.
    public static func action(
        for identifier: String,
        userInfo: [String: String],
        responseText: String? = nil
    ) -> Action? {
        guard let accountID = userInfo[accountIDKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              (try? Data(hex: accountID))?.count == 32 else {
            return nil
        }
        switch identifier {
        case completeTaskActionIdentifier:
            guard let taskID = userInfo[taskIDKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !taskID.isEmpty else { return nil }
            return .completeTask(accountID: accountID, taskID: taskID)
        case snoozeTaskActionIdentifier:
            guard let taskID = userInfo[taskIDKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !taskID.isEmpty else { return nil }
            return .snoozeTask(accountID: accountID, taskID: taskID)
        case replyDirectMessageActionIdentifier:
            guard let conversationID = userInfo[conversationIDKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  (try? Data(hex: conversationID))?.count == 32,
                  let kind = userInfo[conversationKindKey], kind == "group" || kind == "direct",
                  let text = responseText?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return .reply(
                accountID: accountID,
                to: ReplyTarget(conversationID: conversationID, isGroup: kind == "group"),
                text: text
            )
        default:
            return nil
        }
    }

    /// Keys that make a notification actionable: a task to complete, a conversation to reply to,
    /// or a tab to open. A push delivered without a decrypted preview must not carry them; only
    /// this app's own processing may set them.
    public static let actionKeys: [String] = [
        accountIDKey, taskIDKey, boardIDKey, destinationKey, conversationIDKey, conversationKindKey,
    ]

    public static func removingActionKeys(from userInfo: [AnyHashable: Any]) -> [AnyHashable: Any] {
        var cleaned = userInfo
        for key in actionKeys { cleaned.removeValue(forKey: key) }
        return cleaned
    }

    public static func destination(userInfo: [String: String]) -> Destination? {
        guard let value = userInfo[destinationKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return Destination(rawValue: value)
    }
}

/// One local notification for one of a task's reminders.
///
/// The app's scheduler and the processes that add a task while the app isn't running (Siri,
/// Shortcuts) build them here, the same way. The identifiers match, so when the app next
/// reschedules everything it replaces what such a process scheduled instead of doubling it.
public struct TaskifyTaskReminderNotification: Equatable, Sendable {
    public static let identifierPrefix = "taskify.task."

    public let identifier: String
    public let title: String
    public let body: String
    public let userInfo: [String: String]
    public let fireDate: Date
    public let reminder: TaskReminder

    /// The task's reminders still to come, soonest first. None for a completed or deleted task.
    public static func notifications(
        for task: TaskItem,
        accountID: String,
        after now: Date,
        calendar: Calendar = .current
    ) -> [TaskifyTaskReminderNotification] {
        guard !task.isDeleted, !task.completed else { return [] }
        return task.reminderFireDates(calendar: calendar)
            .filter { $0.1 > now.addingTimeInterval(1) }
            .map { reminder, fireDate in
                TaskifyTaskReminderNotification(
                    identifier: identifierPrefix + task.id + "." + reminder.rawValue,
                    title: task.title,
                    body: reminder.label,
                    userInfo: [
                        TaskifyNotificationContract.accountIDKey: accountID,
                        TaskifyNotificationContract.taskIDKey: task.id,
                        TaskifyNotificationContract.boardIDKey: task.boardID,
                    ],
                    fireDate: fireDate,
                    reminder: reminder
                )
            }
            .sorted { $0.fireDate < $1.fireDate }
    }
}

/// One temporary, device-local follow-up for a task reminder the user snoozed.
///
/// A snooze deliberately does not change the task's due date or stored reminder offsets. Its
/// account-scoped stable identifier lets another snooze replace the first instead of accumulating
/// duplicate notifications.
public struct TaskifySnoozedTaskNotification: Equatable, Sendable {
    public static let identifierPrefix = "taskify.snooze."
    public static let delay: TimeInterval = 60 * 60

    public let identifier: String
    public let title: String
    public let body: String
    public let userInfo: [String: String]
    public let fireDate: Date

    public static func notification(
        for task: TaskItem,
        accountID: String,
        after now: Date
    ) -> TaskifySnoozedTaskNotification? {
        guard !task.isDeleted, !task.completed else { return nil }
        return TaskifySnoozedTaskNotification(
            identifier: identifierPrefix + accountID + "." + task.id,
            title: task.title,
            body: "Still pending",
            userInfo: [
                TaskifyNotificationContract.accountIDKey: accountID,
                TaskifyNotificationContract.taskIDKey: task.id,
                TaskifyNotificationContract.boardIDKey: task.boardID,
            ],
            fireDate: now.addingTimeInterval(delay)
        )
    }
}

/// Pure, platform-neutral rules for Taskify's device-local urgent alarms.
///
/// Alarm authorization and scheduling live in the iOS app target. Keeping identity and eligibility
/// rules in Core lets the scheduler, editor, and tests agree without publishing an Apple-specific
/// preference in the shared Nostr task payload.
public enum TaskifyUrgentAlarmContract {
    /// Chooses the first useful wall-clock time for a newly enabled urgent alarm.
    ///
    /// A future selected day starts at 9:00 AM in the requested time zone. For today (or a
    /// stale date in the past), 9:00 AM is used while it is still ahead; otherwise the alarm
    /// advances to the next whole hour. Calendar arithmetic keeps midnight and daylight-saving
    /// transitions valid for the selected zone.
    public static func defaultDueDate(
        for selectedDate: Date,
        now: Date = Date(),
        calendar baseCalendar: Calendar = .current,
        timeZone: TimeZone = .current
    ) -> Date {
        var calendar = baseCalendar
        calendar.timeZone = timeZone

        let today = calendar.startOfDay(for: now)
        let requestedDay = calendar.startOfDay(for: selectedDate)
        let effectiveDay = requestedDay < today ? today : requestedDay
        let nineAM = calendar.date(
            bySettingHour: 9,
            minute: 0,
            second: 0,
            of: effectiveDay
        ) ?? effectiveDay

        if effectiveDay > today || now < nineAM {
            return nineAM
        }

        let startOfCurrentHour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
        return calendar.date(byAdding: .hour, value: 1, to: startOfCurrentHour)
            ?? now.addingTimeInterval(3_600)
    }

    public static func preferenceKey(for task: TaskItem) -> String {
        if task.recurrence?.isActive == true,
           let seriesID = task.seriesID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !seriesID.isEmpty {
            return "series:" + seriesID
        }
        return "task:" + task.id
    }

    public static func isEligible(_ task: TaskItem, now: Date = Date()) -> Bool {
        guard !task.isDeleted,
              !task.completed,
              task.dueDateEnabled,
              task.dueTimeEnabled,
              let dueDate = task.dueDate else { return false }
        return dueDate > now.addingTimeInterval(1)
    }
}
