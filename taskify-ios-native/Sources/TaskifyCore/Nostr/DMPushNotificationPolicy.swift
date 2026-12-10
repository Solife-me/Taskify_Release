import Foundation
import TaskifyWatchShared

public enum DMPushNotificationCategory: String, Codable, CaseIterable, Sendable {
    case message
    case paymentReceived
}

public enum DMPushNotificationSelection: String, Codable, CaseIterable, Sendable {
    case messages
    case payments
    case both

    public var title: String {
        switch self {
        case .messages: "New messages"
        case .payments: "Ecash payments"
        case .both: "Messages & payments"
        }
    }

    public func allows(_ category: DMPushNotificationCategory) -> Bool {
        switch (self, category) {
        case (.messages, .message), (.payments, .paymentReceived), (.both, _): true
        default: false
        }
    }
}

public enum DMPushNotificationSharedSettings {
    public static let selectionKey = "taskify.dmPush.selection"

    public static func selection(
        accountID: String,
        defaults: UserDefaults?
    ) -> DMPushNotificationSelection {
        let scopedKey = scopedSelectionKey(accountID: accountID)
        if let rawValue = defaults?.string(forKey: scopedKey) {
            return DMPushNotificationSelection(rawValue: rawValue) ?? .both
        }
        // Preserve the old single-account value for the first scoped read.
        if let rawValue = defaults?.string(forKey: selectionKey) {
            return DMPushNotificationSelection(rawValue: rawValue) ?? .both
        }
        return .both
    }

    public static func saveSelection(
        _ selection: DMPushNotificationSelection,
        accountID: String,
        defaults: UserDefaults? = UserDefaults(suiteName: TaskifySharedContainer.appGroupID)
    ) {
        defaults?.set(selection.rawValue, forKey: scopedSelectionKey(accountID: accountID))
    }

    private static func scopedSelectionKey(accountID: String) -> String {
        "\(selectionKey).\(accountID.lowercased())"
    }
}

/// Classification intentionally runs only after NIP-17 decryption on the recipient device. The
/// push relay and APNs receive the same generic alert marker for every gift wrap, so neither learns
/// whether the event is a conversation or an ecash payment.
public enum DMPushNotificationPolicy {
    public static func category(forIncomingContent content: String) -> DMPushNotificationCategory {
        if CashuTokenText.isStructuredPaymentPayload(content) {
            return .paymentReceived
        }
        return .message
    }
}

public enum DMPushNotificationPresentation: Equatable, Sendable {
    case activity(title: String, subtitle: String?, body: String)

    public var title: String {
        guard case .activity(let title, _, _) = self else { return "" }
        return title
    }

    public var subtitle: String? {
        guard case .activity(_, let subtitle, _) = self else { return nil }
        return subtitle
    }

    public var body: String {
        guard case .activity(_, _, let body) = self else { return "" }
        return body
    }
}

/// Converts an already decrypted NIP-17 rumor into notification text. The relay and APNs never
/// receive this result. The Notification Service Extension uses it to rewrite the generic APNs
/// alert; `nil` means the extension leaves that generic alert unchanged. Blocked senders and muted
/// or left group conversations never get a preview, because the extension cannot hide their alert.
public enum DMPushNotificationPreviewPolicy {
    public static func presentation(
        for decrypted: NIP17DecryptedRumor,
        identityPublicKey: String,
        snapshot: TaskifySnapshot,
        selection: DMPushNotificationSelection
    ) -> DMPushNotificationPresentation? {
        guard selection.allows(.message) else { return nil }
        let rumor = decrypted.rumor
        let identity = identityPublicKey.lowercased()
        guard rumor.publicKey.lowercased() != identity,
              !snapshot.isDirectMessagePeerBlocked(rumor.publicKey) else { return nil }
        if let group = NostrGroupConversation(rumor: rumor, identityPublicKey: identity),
           snapshot.isDirectMessageGroupMuted(group.groupID)
            || snapshot.hasLeftDirectMessageGroup(group.groupID) {
            return nil
        }
        guard !CashuTokenText.isStructuredPaymentPayload(rumor.content) else {
            return nil
        }

        let sender = senderLabel(publicKey: rumor.publicKey, contacts: snapshot.contacts ?? [])
        let body: String
        if let envelope = TaskifyShareEnvelope.decode(content: rumor.content) {
            body = envelope.item.containsObjectionableChatText
                ? TaskifyChatSafety.hiddenMessage : shareDescription(envelope.item)
        } else if let reaction = NostrDirectMessageReaction(
            decrypted: decrypted,
            identityPublicKey: identity
        ) {
            body = reaction.isRemoval ? "Removed a reaction" : "Reacted \(reaction.emoji)"
        } else if let message = NostrDirectMessage(
            decrypted: decrypted,
            identityPublicKey: identity
        ), message.isIncoming {
            body = messagePreview(message.displayContent)
        } else if let group = NostrGroupConversation(
            rumor: rumor,
            identityPublicKey: identity
        ), rumor.tags.contains(where: { $0.count >= 2 && $0[0] == "subject" }) {
            body = group.name.isEmpty ? "Updated a group conversation" : "Updated group: \(group.name)"
        } else {
            return nil
        }
        return .activity(
            title: TaskifyChatSafety.visibleText(sender.title),
            subtitle: sender.subtitle,
            body: TaskifyChatSafety.visibleText(body)
        )
    }

    /// The conversation an inline notification reply goes to: the sender of a one-to-one rumor, or
    /// the deterministic group ID when the rumor addresses several members. `nil` when this
    /// account authored the rumor or is not one of its recipients.
    public static func replyTarget(
        for decrypted: NIP17DecryptedRumor,
        identityPublicKey: String
    ) -> TaskifyNotificationContract.ReplyTarget? {
        let rumor = decrypted.rumor
        let identity = identityPublicKey.lowercased()
        let recipients = Set(rumor.recipientPublicKeys)
        guard rumor.publicKey.lowercased() != identity, recipients.contains(identity) else {
            return nil
        }
        if recipients.count >= 2 {
            return NostrGroupConversation(rumor: rumor, identityPublicKey: identity).map {
                .init(conversationID: $0.groupID, isGroup: true)
            }
        }
        return NostrPublicKey.parse(rumor.publicKey).map {
            .init(conversationID: $0.hexString, isGroup: false)
        }
    }

    public static func messagePreview(_ content: String, maximumLines: Int = 3, maximumCharacters: Int = 240) -> String {
        let lines = TaskifyChatSafety.visibleText(content)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let joined = lines.prefix(max(1, maximumLines)).joined(separator: "\n")
        guard joined.count > maximumCharacters else { return joined }
        return String(joined.prefix(max(1, maximumCharacters - 1))) + "…"
    }

    private static func senderLabel(
        publicKey: String,
        contacts: [NostrContact]
    ) -> (title: String, subtitle: String?) {
        if let contact = contacts.first(where: {
            $0.publicKey.caseInsensitiveCompare(publicKey) == .orderedSame
        }) {
            return (contact.displayName, nil)
        }
        guard let key = NostrPublicKey.parse(publicKey),
              let npub = NostrPublicKey.npub(from: key) else {
            return ("Unknown sender", nil)
        }
        let short = npub.count > 22 ? "\(npub.prefix(12))…\(npub.suffix(6))" : npub
        return ("Unknown sender", short)
    }

    private static func shareDescription(_ item: TaskifyShareItem) -> String {
        switch item {
        case .task(let task):
            return task.isAssignment
                ? "New task assignment: \(task.title)"
                : "Shared a task: \(task.title)"
        case .contact(let contact):
            return "Shared a contact: \(contact.primaryName)"
        case .calendarEvent(let event):
            return "New invitation: \(event.displayTitle)"
        case .assignmentResponse(let response):
            let status = switch response.status {
            case .accepted: "accepted"
            case .declined: "declined"
            case .tentative: "marked maybe"
            case .pending: "updated"
            }
            return "Task assignment \(status)"
        case .board(let board):
            return "New board invitation: \(board.boardName ?? "Board")"
        }
    }
}
