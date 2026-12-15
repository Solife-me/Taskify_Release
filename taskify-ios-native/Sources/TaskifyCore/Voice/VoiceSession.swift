import Foundation
import TaskifyWatchShared

/// Maps the shared recurrence wire type onto the native `TaskRecurrence` used by
/// snapshot writes. Invalid payloads (empty weekday lists, out-of-range counts)
/// collapse to `nil` so the task saves without a repeat rule rather than failing.
public extension VoiceRecurrence {
    var taskRecurrence: TaskRecurrence? {
        switch self {
        case .none:
            return nil
        case .daily:
            return .daily()
        case .weekly(let days):
            let validDays = days.filter { (0...6).contains($0) }
            guard !validDays.isEmpty else { return nil }
            return .weekly(days: validDays)
        case .every(let count, let unit):
            guard count >= 1, count <= 999 else { return nil }
            return .every(count, TaskRecurrenceUnit(rawValue: unit) ?? .day)
        case .monthlyDay(let day, let interval):
            guard (1...31).contains(day) else { return nil }
            return .monthlyDay(day: day, interval: interval.flatMap { $0 > 1 ? $0 : nil })
        }
    }
}

/// A task the extraction model pulled out of the spoken transcript, pending the user's review.
///
/// Ported from the PWA's `TaskCandidate` in `nostr/useVoiceSession.ts`. The field names are wire
/// format -- they are encoded straight back to `/api/voice/extract` on each follow-up call so the
/// model can revise its earlier guesses -- so they deliberately keep the PWA's JSON spelling.
public struct VoiceTaskCandidate: Identifiable, Codable, Hashable, Sendable {
    public enum Status: String, Codable, Sendable {
        case draft
        case confirmed
        case dismissed
    }

    public var id: String
    public var title: String
    public var dueText: String?
    public var reminderText: String?
    public var notes: String?
    public var recurrenceText: String?
    public var boardId: String?
    public var subtasks: [String]?
    public var status: Status

    public init(
        id: String = UUID().uuidString,
        title: String,
        dueText: String? = nil,
        reminderText: String? = nil,
        notes: String? = nil,
        recurrenceText: String? = nil,
        boardId: String? = nil,
        subtasks: [String]? = nil,
        status: Status = .confirmed
    ) {
        self.id = id
        self.title = title
        self.dueText = dueText
        self.reminderText = reminderText
        self.notes = notes
        self.recurrenceText = recurrenceText
        self.boardId = boardId
        self.subtasks = subtasks
        self.status = status
    }
}

/// An edit the model wants applied to the candidate list. The model re-reads the whole transcript
/// on each pass, so it can revise or retract tasks it proposed earlier ("actually, make that
/// Thursday", "no, scrap that one") rather than only appending.
public struct VoiceTaskOperation: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case createTask = "create_task"
        case updateTask = "update_task"
        case deleteTask = "delete_task"
        case markUncertain = "mark_uncertain"
    }

    /// Field-level edits for `update_task`. The model may send changes either nested here or as
    /// top-level fields on the operation; both are honored, matching the PWA reducer.
    public struct Changes: Codable, Hashable, Sendable {
        public var title: String?
        public var dueText: String?
        public var reminderText: String?
        public var notes: String?
        public var recurrenceText: String?
        public var boardId: String?
        public var subtasks: [String]?
    }

    public var type: Kind
    public var title: String?
    public var dueText: String?
    public var reminderText: String?
    public var notes: String?
    public var recurrenceText: String?
    public var subtasks: [String]?
    public var targetRef: String?
    public var changes: Changes?

    public init(
        type: Kind,
        title: String? = nil,
        dueText: String? = nil,
        reminderText: String? = nil,
        notes: String? = nil,
        recurrenceText: String? = nil,
        subtasks: [String]? = nil,
        targetRef: String? = nil,
        changes: Changes? = nil
    ) {
        self.type = type
        self.title = title
        self.dueText = dueText
        self.reminderText = reminderText
        self.notes = notes
        self.recurrenceText = recurrenceText
        self.subtasks = subtasks
        self.targetRef = targetRef
        self.changes = changes
    }
}

/// A candidate resolved into something concrete enough to create: the loose `dueText` ("tomorrow
/// morning") has become a real `dueISO` timestamp, and the model has assigned a priority.
public struct VoiceFinalTask: Codable, Hashable, Sendable {
    public var title: String
    public var dueISO: String?
    public var boardId: String?
    public var columnId: String?
    public var notes: String?
    public var subtasks: [String]?
    public var priority: Int?
    public var reminderMinutesBeforeDue: [Int]?
    public var reminderTime: String?
    public var recurrence: VoiceRecurrence?

    public init(
        title: String,
        dueISO: String? = nil,
        boardId: String? = nil,
        columnId: String? = nil,
        notes: String? = nil,
        subtasks: [String]? = nil,
        priority: Int? = nil,
        reminderMinutesBeforeDue: [Int]? = nil,
        reminderTime: String? = nil,
        recurrence: VoiceRecurrence? = nil
    ) {
        self.title = title
        self.dueISO = dueISO
        self.boardId = boardId
        self.columnId = columnId
        self.notes = notes
        self.subtasks = subtasks
        self.priority = priority
        self.reminderMinutesBeforeDue = reminderMinutesBeforeDue
        self.reminderTime = reminderTime
        self.recurrence = recurrence
    }
}

/// The whole state of one dictation session. Kept as a plain value type with a pure `apply` so the
/// interesting behavior -- how spoken revisions fold into the candidate list -- is unit testable
/// without a microphone, a network, or a view. Mirrors the PWA's `voiceSessionReducer`.
public struct VoiceSessionState: Equatable, Sendable {
    public var transcript: String = ""
    public var interimTranscript: String = ""
    public var candidates: [VoiceTaskCandidate] = []
    public var isListening: Bool = false
    public var isProcessing: Bool = false
    public var quotaExhausted: Bool = false

    public init() {}

    public var visibleCandidates: [VoiceTaskCandidate] {
        candidates.filter { $0.status != .dismissed }
    }

    public var confirmedCandidates: [VoiceTaskCandidate] {
        candidates.filter { $0.status == .confirmed }
    }

    /// The full text to send for extraction: everything committed so far plus whatever the
    /// recognizer is still refining, so a session that ends mid-sentence doesn't drop its tail.
    public func combinedTranscript() -> String {
        [transcript, interimTranscript]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public mutating func commitTranscript(_ text: String) {
        let separator = transcript.isEmpty ? "" : " "
        transcript += separator + text
        interimTranscript = ""
    }

    public mutating func apply(_ operations: [VoiceTaskOperation], idProvider: () -> String = { UUID().uuidString }) {
        for operation in operations {
            apply(operation, idProvider: idProvider)
        }
    }

    private mutating func apply(_ operation: VoiceTaskOperation, idProvider: () -> String) {
        switch operation.type {
        case .createTask:
            candidates.append(
                VoiceTaskCandidate(
                    id: idProvider(),
                    title: operation.title ?? "",
                    dueText: operation.dueText,
                    reminderText: operation.reminderText,
                    notes: operation.notes ?? operation.changes?.notes,
                    recurrenceText: operation.recurrenceText ?? operation.changes?.recurrenceText,
                    boardId: operation.changes?.boardId,
                    subtasks: operation.subtasks,
                    status: .confirmed
                )
            )

        case .updateTask:
            guard let index = resolveTarget(operation.targetRef) else { return }
            var candidate = candidates[index]
            if let value = operation.changes?.title { candidate.title = value }
            if let value = operation.changes?.dueText { candidate.dueText = value }
            if let value = operation.changes?.reminderText { candidate.reminderText = value }
            if let value = operation.changes?.notes { candidate.notes = value }
            if let value = operation.changes?.recurrenceText { candidate.recurrenceText = value }
            if let value = operation.changes?.boardId { candidate.boardId = value }
            if let value = operation.changes?.subtasks { candidate.subtasks = value }
            // Top-level fields win over `changes`, matching the PWA's spread ordering.
            if let value = operation.title { candidate.title = value }
            if let value = operation.dueText { candidate.dueText = value }
            if let value = operation.reminderText { candidate.reminderText = value }
            if let value = operation.notes { candidate.notes = value }
            if let value = operation.recurrenceText { candidate.recurrenceText = value }
            if let value = operation.subtasks { candidate.subtasks = value }
            candidates[index] = candidate

        case .deleteTask:
            if operation.targetRef == "all" {
                for index in candidates.indices { candidates[index].status = .dismissed }
                return
            }
            guard let index = resolveTarget(operation.targetRef) else { return }
            candidates[index].status = .dismissed

        case .markUncertain:
            guard let index = resolveTarget(operation.targetRef) else { return }
            candidates[index].status = .draft
        }
    }

    /// Resolves which candidate an operation points at: the most recent live one by default (or
    /// for the explicit "last_task"), an exact `task:<id>` reference, else the last candidate whose
    /// title contains the reference text.
    func resolveTarget(_ targetRef: String?) -> Int? {
        guard !candidates.isEmpty else { return nil }

        guard let targetRef, targetRef != "last_task" else {
            if let live = candidates.lastIndex(where: { $0.status != .dismissed }) { return live }
            return candidates.indices.last
        }

        if targetRef.hasPrefix("task:") {
            let id = String(targetRef.dropFirst("task:".count))
            return candidates.firstIndex { $0.id == id }
        }

        let needle = targetRef.lowercased()
        return candidates.lastIndex { $0.title.lowercased().contains(needle) }
    }
}

/// Conservative recovery for the phone's approval screen when AI cannot extract tasks.
/// Keep spoken timing in the title. Only the model resolves dates, reminders and routing.
public extension VoiceSessionState {
    func localTaskSuggestions() -> [VoiceFinalTask] {
        let text = combinedTranscript()
        // Avoid undoing a spoken cancellation when we cannot interpret its target.
        guard text.range(of: #"\b(scratch that|never mind|nevermind|cancel that|forget (it|that))\b"#,
                         options: [.regularExpression, .caseInsensitive]) == nil else { return [] }

        // Dictation often has no sentence punctuation. Mark explicit requests and the
        // end of common passive chores so adjacent subjects stay with their own verbs.
        let request = #"(?i)\b(?:and\s+)?(?:then\s+)?(?:(?:i|we)\s+(?:also\s+)?(?:need|have)\s+to|remind me to)\s+"#
        let passive = #"(?i)\b((?:needs?\s+)?to\s+be\s+[\p{L}']+(?:\s+(?:up|away|out|off|down|inside|outside|in place))?)\b"#
        let lines = text
            .replacingOccurrences(of: request, with: "\n>", options: .regularExpression)
            .replacingOccurrences(of: passive, with: "$1\n", options: .regularExpression)
            .components(separatedBy: .newlines)

        var seen: Set<String> = []
        var tasks: [VoiceFinalTask] = []
        for line in lines {
            var title = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if title.hasPrefix(">") {
                title.removeFirst()
            } else if title.range(of: passive, options: .regularExpression) != nil {
                title = title.replacingOccurrences(
                    of: #"(?i)^.*\bstart (?:talking|recording)\s+|^(?:and |then )+"#,
                    with: "", options: .regularExpression
                )
            } else {
                continue
            }
            title = title.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?:;"))
            guard !title.isEmpty, title.count <= 300, seen.insert(title.lowercased()).inserted else { continue }
            tasks.append(VoiceFinalTask(title: title))
        }
        return tasks
    }
}
