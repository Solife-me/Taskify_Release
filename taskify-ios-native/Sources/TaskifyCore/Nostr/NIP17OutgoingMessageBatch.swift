import Foundation

/// A recipient's independently encrypted copy of a message. A follow-up waits
/// for that recipient's parent wrap to be acknowledged before it is published.
public struct NIP17OutgoingDelivery: Sendable {
    public let rumorEventID: String
    public let recipientPublicKey: String
    public let event: NostrEvent
    public let relayURLs: [String]
    public let dependsOnEventID: String?
    public let encryptedProofOfWorkKey: String?
}

/// Constructs one or more attachments and their optional text reply together,
/// so callers can persist the whole send before publishing either message.
/// Multiple files stay one file per kind 15 rumor (NIP-17 has no multi-file
/// event), wrapped in order so each recipient receives the batch as staged.
public struct NIP17OutgoingMessageBatch: Sendable {
    public let localMessages: [NostrDirectMessage]
    public let deliveries: [NIP17OutgoingDelivery]

    private init(
        localMessages: [NostrDirectMessage],
        deliveries: [NIP17OutgoingDelivery]
    ) {
        self.localMessages = localMessages
        self.deliveries = deliveries
    }

    public init(
        rumors: [NIP17Rumor],
        attachmentComment: String? = nil,
        identity: NostrIdentity,
        relayURLsByRecipient: [String: [String]],
        allowProofOfWorkRetry: Bool = false
    ) throws {
        guard let first = rumors.first else {
            throw NIP17GiftWrapError.invalidRumor
        }
        for rumor in rumors {
            guard rumor.publicKey == identity.publicKeyHex, rumor.verifyID() else {
                throw NIP17GiftWrapError.invalidRumor
            }
        }
        let targets = Set(first.recipientPublicKeys + [identity.publicKeyHex])
        let recipientSet = Set(first.recipientPublicKeys)
        guard !first.recipientPublicKeys.isEmpty,
              targets.count <= NostrGroupConversation.maximumMemberCount,
              targets == Set(relayURLsByRecipient.keys) else {
            throw NIP17GiftWrapError.wrongRecipient
        }
        for rumor in rumors.dropFirst() {
            guard Set(rumor.recipientPublicKeys) == recipientSet else {
                throw NIP17GiftWrapError.wrongRecipient
            }
        }
        let wrappedRumors = try Self.rumorsIncludingAttachmentComment(
            rumors,
            attachmentComment: attachmentComment
        )

        let routes = try targets.sorted().map { target -> (String, Data, [String]) in
            let relays = TaskifyRelayURL.normalizedList(relayURLsByRecipient[target] ?? [])
            guard !relays.isEmpty, let publicKey = NostrPublicKey.parse(target) else {
                throw NIP17GiftWrapError.wrongRecipient
            }
            return (target, publicKey, relays)
        }
        var messages: [NostrDirectMessage] = []
        var deliveries: [NIP17OutgoingDelivery] = []
        var previousWraps: [String: String] = [:]
        let allRelays = TaskifyRelayURL.normalizedList(relayURLsByRecipient.values.flatMap { $0 })
        for item in wrappedRumors {
            var senderWrapID = item.id
            for (target, publicKey, relays) in routes {
                let event: NostrEvent
                let encryptedKey: String?
                if allowProofOfWorkRetry {
                    let wrapped = try NIP17GiftWrap.wrapForOutbox(rumor: item, sender: identity, recipientPublicKey: publicKey)
                    event = wrapped.event
                    encryptedKey = wrapped.encryptedProofOfWorkKey
                } else {
                    event = try NIP17GiftWrap.wrap(rumor: item, sender: identity, recipientPublicKey: publicKey)
                    encryptedKey = nil
                }
                deliveries.append(NIP17OutgoingDelivery(rumorEventID: item.id,
                    recipientPublicKey: target, event: event, relayURLs: relays,
                    dependsOnEventID: previousWraps[target], encryptedProofOfWorkKey: encryptedKey))
                previousWraps[target] = event.id
                if target == identity.publicKeyHex { senderWrapID = event.id }
            }
            guard var message = NostrDirectMessage(
                decrypted: NIP17DecryptedRumor(wrapEventID: senderWrapID, rumor: item),
                identityPublicKey: identity.publicKeyHex, relayURLs: allRelays
            ) else { throw NIP17GiftWrapError.invalidRumor }
            message.deliveryState = .queued
            messages.append(message)
        }
        self.localMessages = messages
        self.deliveries = deliveries
    }

    /// Keeps independently signed copies only for `relayURLs`. This lets chat enqueue a zero-work
    /// copy to ordinary relays immediately, while a separately wrapped copy is mined for relays
    /// with a known NIP-13 requirement. Attachment dependencies remain within their own copy.
    public func restrictingRelayURLs(to relayURLs: Set<String>) -> NIP17OutgoingMessageBatch? {
        let allowed = Set(TaskifyRelayURL.normalizedList(Array(relayURLs)))
        guard !allowed.isEmpty else { return nil }
        let filtered = deliveries.compactMap { delivery -> NIP17OutgoingDelivery? in
            let relays = delivery.relayURLs.filter { allowed.contains($0) }
            guard !relays.isEmpty else { return nil }
            return NIP17OutgoingDelivery(
                rumorEventID: delivery.rumorEventID,
                recipientPublicKey: delivery.recipientPublicKey,
                event: delivery.event,
                relayURLs: relays,
                dependsOnEventID: delivery.dependsOnEventID,
                encryptedProofOfWorkKey: delivery.encryptedProofOfWorkKey
            )
        }
        guard !filtered.isEmpty else { return nil }
        return NIP17OutgoingMessageBatch(localMessages: localMessages, deliveries: filtered)
    }

    /// Builds the same local rows as a fully wrapped batch before relay discovery and gift
    /// wrapping finish. The rumor IDs are final, so ingesting the wrapped copy later reconciles
    /// with these rows instead of showing duplicates. The temporary wrap ID is intentionally the
    /// rumor ID; delivery-state reconciliation is keyed by the canonical rumor ID.
    public static func optimisticLocalMessages(
        rumors: [NIP17Rumor],
        attachmentComment: String? = nil,
        identity: NostrIdentity
    ) throws -> [NostrDirectMessage] {
        let completedRumors = try rumorsIncludingAttachmentComment(
            rumors,
            attachmentComment: attachmentComment
        )
        return try completedRumors.map { rumor in
            guard rumor.publicKey == identity.publicKeyHex,
                  rumor.verifyID(),
                  var message = NostrDirectMessage(
                      decrypted: NIP17DecryptedRumor(wrapEventID: rumor.id, rumor: rumor),
                      identityPublicKey: identity.publicKeyHex
                  ) else {
                throw NIP17GiftWrapError.invalidRumor
            }
            message.deliveryState = .queued
            return message
        }
    }

    private static func rumorsIncludingAttachmentComment(
        _ rumors: [NIP17Rumor],
        attachmentComment: String?
    ) throws -> [NIP17Rumor] {
        guard let first = rumors.first else { throw NIP17GiftWrapError.invalidRumor }
        let comment = attachmentComment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !comment.isEmpty else { return rumors }
        guard rumors.count <= NostrDirectMessageAttachment.maximumBatchCount,
              rumors.allSatisfy({ $0.verifyID() && NostrDirectMessageAttachment(rumor: $0) != nil }),
              let last = rumors.last else {
            throw NIP17GiftWrapError.invalidRumor
        }
        // Keep the file URL and the comment in separate rumors. The encrypted
        // Taskify tag tells the recipient to wait for the comment and identifies
        // every file in the batch even if relays deliver the wraps out of order.
        let batchTag = ["taskify-attachments", "v1"]
        var completedRumors = try rumors.map { rumor in
            try NIP17Rumor(
                publicKey: rumor.publicKey,
                createdAt: rumor.createdAt,
                kind: rumor.kind,
                tags: rumor.tags + [batchTag],
                content: rumor.content
            )
        }
        let fileIDs = completedRumors.map(\.id)
        guard let lastFileID = fileIDs.last else { throw NIP17GiftWrapError.invalidRumor }
        let tags = first.tags.filter { $0.first == "p" || $0.first == "subject" }
            + [["e", lastFileID], batchTag + fileIDs]
        completedRumors.append(try NIP17Rumor(
            publicKey: first.publicKey,
            createdAt: last.createdAt,
            kind: NIP17GiftWrap.rumorKind,
            tags: tags,
            content: comment
        ))
        return completedRumors
    }

    public init(
        rumor: NIP17Rumor,
        attachmentComment: String? = nil,
        identity: NostrIdentity,
        relayURLsByRecipient: [String: [String]]
    ) throws {
        try self.init(rumors: [rumor], attachmentComment: attachmentComment,
            identity: identity, relayURLsByRecipient: relayURLsByRecipient)
    }
}
