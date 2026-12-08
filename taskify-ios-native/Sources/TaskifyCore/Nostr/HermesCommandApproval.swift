import Foundation

public struct HermesCommandApproval: Equatable, Sendable {
    public enum Decision: String, Sendable {
        case approve = "/approve"
        case deny = "/deny"
    }

    public let messageID: String
    public let expiresAt: Date

    /// Messages come from one known bot conversation, ordered oldest first.
    public static func latest(in messages: [NostrDirectMessage], botPublicKey: String) -> Self? {
        var respondedTo = Set<String>()
        var hasUnthreadedDecision = false
        for message in messages.reversed() where message.groupID == nil && message.attachment == nil {
            if !message.isIncoming {
                let command = message.content.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard message.deliveryState != .failed, Decision(rawValue: command) != nil else { continue }
                if let parent = message.replyToEventID {
                    respondedTo.insert(parent)
                } else {
                    hasUnthreadedDecision = true
                }
                continue
            }

            guard message.senderPublicKey == botPublicKey,
                  isCommandApprovalPrompt(message.content) else { continue }
            guard !hasUnthreadedDecision, !respondedTo.contains(message.rumorEventID),
                  message.rumorEventID.utf8.count == 64,
                  message.rumorEventID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { return nil }
            return Self(
                messageID: message.rumorEventID,
                expiresAt: Date(timeIntervalSince1970: TimeInterval(message.createdAt) + 600)
            )
        }
        return nil
    }

    public func actionTag(for decision: Decision) -> [String] {
        // Using the existing action tag makes older gateways reject this before parsing the slash command.
        [TaskifyBotUiContract.tagName, TaskifyBotUiContract.version, "command-approval", messageID,
         String(decision.rawValue.dropFirst())]
    }

    private static func isCommandApprovalPrompt(_ text: String) -> Bool {
        let heading = "⚠️ **Hermes wants to run a command that needs your OK**"
        guard text.hasPrefix(heading) else { return false }
        let lines = text.split(maxSplits: 3, whereSeparator: \.isNewline)
        return lines.count >= 3
            && lines[0] == heading
            && lines[1] == "Reply `/approve` to run it once, or `/deny` to cancel."
            && lines[2] == "If you don't answer within 10 minutes it will NOT run."
    }
}
