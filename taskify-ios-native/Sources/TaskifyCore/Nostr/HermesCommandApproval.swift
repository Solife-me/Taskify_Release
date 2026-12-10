import Foundation

public struct HermesCommandApproval: Equatable, Sendable {
    public enum Decision: String, CaseIterable, Sendable {
        case approve = "/approve"
        case session = "/approve session"
        case deny = "/deny"

        public var title: String {
            switch self {
            case .approve: "Approve Once"
            case .session: "Approve for Session"
            case .deny: "Deny"
            }
        }
    }

    public let messageID: String
    public let expiresAt: Date
    public let familyRequestID: String?
    public let allowsSession: Bool

    public var decisions: [Decision] {
        allowsSession ? [.approve, .session, .deny] : [.approve, .deny]
    }

    public func command(for decision: Decision) -> String {
        familyRequestID.map { "\(decision.rawValue) \($0)" } ?? decision.rawValue
    }

    public func actionTag(for decision: Decision) -> [String] {
        let wireDecision = decision == .session ? "session" : String(decision.rawValue.dropFirst())
        return [TaskifyBotUiContract.tagName, TaskifyBotUiContract.version, "command-approval", messageID,
                wireDecision] + (familyRequestID.map { [$0] } ?? [])
    }

    /// Messages come from one verified bot conversation, ordered oldest first.
    public static func pending(in messages: [NostrDirectMessage], botPublicKey: String) -> [String: Self] {
        var replied = Set<String>()
        var familyDecisions = Set<String>()
        var hasUnthreadedNativeDecision = false
        var seenNativePrompt = false
        var pending: [String: Self] = [:]
        for message in messages.reversed() where message.groupID == nil && message.attachment == nil {
            if !message.isIncoming {
                guard message.deliveryState != .failed else { continue }
                let command = message.content.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let words = command.split(separator: " ").map(String.init)
                let familyID = words.count == 2 && ["/approve", "/deny"].contains(words[0])
                    && isHex(words[1], length: 4...16) ? words[1] : nil
                guard familyID != nil || Decision(rawValue: command) != nil else { continue }
                if let parent = message.replyToEventID {
                    replied.insert(parent)
                } else if let familyID {
                    familyDecisions.insert(familyID)
                } else {
                    hasUnthreadedNativeDecision = true
                }
                continue
            }
            guard message.senderPublicKey == botPublicKey,
                  let card = parse(text: message.content, id: message.rumorEventID, createdAt: message.createdAt)
            else { continue }
            if let requestID = card.familyRequestID {
                if !replied.contains(card.messageID), !familyDecisions.contains(requestID) {
                    pending[card.messageID] = card
                }
            } else if !seenNativePrompt {
                seenNativePrompt = true
                if !hasUnthreadedNativeDecision, !replied.contains(card.messageID) {
                    pending[card.messageID] = card
                }
            }
        }
        return pending
    }

    public static func latest(in messages: [NostrDirectMessage], botPublicKey: String) -> Self? {
        let cards = pending(in: messages, botPublicKey: botPublicKey)
        return messages.reversed().lazy.compactMap { cards[$0.rumorEventID] }.first
    }

    private static func isHex(_ text: String, length: ClosedRange<Int>) -> Bool {
        length.contains(text.utf8.count) &&
            text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func parse(text: String, id: String, createdAt: Int) -> Self? {
        let heading = "⚠️ **Hermes wants to run a command that needs your OK**"
        let familyPrefix = "🔔 **Hermes family approval "
        guard isHex(id, length: 64...64), text.hasPrefix(heading) || text.hasPrefix(familyPrefix) else { return nil }
        let lines = text.split(maxSplits: 4, whereSeparator: \.isNewline)
        guard lines.count >= 3 else { return nil }

        let request: String?
        let timeoutPrefix: String
        let timeoutSuffix: String
        if lines[0] == heading {
            request = nil
            guard lines[1] == "Reply `/approve` to run it once, or `/deny` to cancel." else { return nil }
            timeoutPrefix = "If you don't answer within "
            timeoutSuffix = " it will NOT run."
        } else {
            guard lines[0].hasPrefix(familyPrefix), lines[0].hasSuffix("**") else { return nil }
            let requestID = String(lines[0].dropFirst(familyPrefix.count).dropLast(2))
            guard isHex(requestID, length: 4...16),
                  lines[1] == "Reply `/approve \(requestID)` to run it once, or `/deny \(requestID)` to cancel."
            else { return nil }
            request = requestID
            timeoutPrefix = "Buttons expire after "
            timeoutSuffix = "."
        }
        guard lines[2].hasPrefix(timeoutPrefix), lines[2].hasSuffix(timeoutSuffix) else { return nil }
        let window = lines[2].dropFirst(timeoutPrefix.count).dropLast(timeoutSuffix.count).split(separator: " ")
        guard window.count == 2, let value = Int(window[0]), value > 0 else { return nil }
        let unit: TimeInterval
        switch window[1] {
        case "second", "seconds": unit = 1
        case "minute", "minutes": unit = 60
        case "hour", "hours": unit = 3_600
        default: return nil
        }
        let allowsSession = request == nil && lines.count > 3 &&
            lines[3] == "Session approval is available. Reply `/approve session` to allow it for this session."
        return Self(messageID: id,
                    expiresAt: Date(timeIntervalSince1970: TimeInterval(createdAt) + TimeInterval(value) * unit),
                    familyRequestID: request, allowsSession: allowsSession)
    }
}
