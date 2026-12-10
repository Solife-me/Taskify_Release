import CryptoKit
import Foundation
import TaskifyWatchShared

public struct NostrDirectMessageAttachment: Codable, Equatable, Sendable {
    public static let rumorKind = 15
    public static let algorithm = "aes-gcm"
    /// One file rides per kind 15 rumor, so a multi-file send is a batch of
    /// at most this many rumors (plus the caption's kind 14).
    public static let maximumBatchCount = 10

    public var url: String
    public var mimeType: String
    public var filename: String?
    public var size: Int?
    public var width: Int?
    public var height: Int?
    public var algorithm: String
    public var keyHex: String
    public var nonceHex: String
    public var sha256: String?

    public init?(
        url: String,
        mimeType: String,
        filename: String? = nil,
        size: Int? = nil,
        width: Int? = nil,
        height: Int? = nil,
        algorithm: String = Self.algorithm,
        keyHex: String,
        nonceHex: String,
        sha256: String? = nil
    ) {
        let normalizedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedAlgorithm = algorithm.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedKey = keyHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedNonce = nonceHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let parsedURL = URL(string: normalizedURL),
              let scheme = parsedURL.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              normalizedAlgorithm == Self.algorithm || normalizedAlgorithm == "aes-256-gcm",
              normalizedKey.count == 64,
              normalizedNonce.count == 32,
              (try? Data(hex: normalizedKey))?.count == 32,
              (try? Data(hex: normalizedNonce))?.count == 16 else {
            return nil
        }

        self.url = parsedURL.absoluteString
        self.mimeType = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? "application/octet-stream"
        self.filename = filename?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
            .map { String($0.prefix(255)) }
        self.size = size.flatMap { $0 > 0 ? $0 : nil }
        self.width = width.flatMap { $0 > 0 ? $0 : nil }
        self.height = height.flatMap { $0 > 0 ? $0 : nil }
        self.algorithm = normalizedAlgorithm
        self.keyHex = normalizedKey
        self.nonceHex = normalizedNonce
        let normalizedHash = sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.sha256 = normalizedHash.flatMap {
            $0.count == 64 && (try? Data(hex: $0))?.count == 32 ? $0 : nil
        }
    }

    public init?(rumor: NIP17Rumor) {
        guard rumor.kind == Self.rumorKind else { return nil }
        var values: [String: String] = [:]
        for tag in rumor.tags where tag.count >= 2 && values[tag[0]] == nil {
            values[tag[0]] = tag[1]
        }
        var width: Int?
        var height: Int?
        if let dimensions = values["dim"]?.split(separator: "x", maxSplits: 1),
           dimensions.count == 2 {
            width = Int(dimensions[0])
            height = Int(dimensions[1])
        }
        self.init(
            url: rumor.content,
            mimeType: values["file-type"] ?? "application/octet-stream",
            filename: values["filename"],
            size: values["size"].flatMap(Int.init),
            width: width,
            height: height,
            algorithm: values["encryption-algorithm"] ?? "",
            keyHex: values["decryption-key"] ?? "",
            nonceHex: values["decryption-nonce"] ?? "",
            sha256: values["x"]
        )
    }

    public var rumorTags: [[String]] {
        var tags = [
            ["file-type", mimeType],
            ["encryption-algorithm", algorithm],
            ["decryption-key", keyHex],
            ["decryption-nonce", nonceHex],
        ]
        if let sha256 { tags.append(["x", sha256]) }
        if let size { tags.append(["size", String(size)]) }
        if let width, let height { tags.append(["dim", "\(width)x\(height)"]) }
        if let filename { tags.append(["filename", filename]) }
        return tags
    }

    public var isImage: Bool { mimeType.lowercased().hasPrefix("image/") }
    public var isVideo: Bool { mimeType.lowercased().hasPrefix("video/") }
    public var isAudio: Bool { mimeType.lowercased().hasPrefix("audio/") }

    public var displayName: String {
        if let filename { return filename }
        if isImage { return "Photo" }
        if isVideo { return "Video" }
        if isAudio { return "Audio" }
        return "Attachment"
    }

    public var messagePreview: String {
        if isImage { return "📷 \(displayName)" }
        if isVideo { return "🎬 \(displayName)" }
        if isAudio { return "🎵 \(displayName)" }
        return "📎 \(displayName)"
    }
}

/// Classifies the URLs a direct message contributes to a conversation's shared Photos and Links
/// collections. Attachment URLs point at encrypted payloads rather than web pages, so they must
/// never leak into the Links collection. Plain image URLs are treated as photos as well.
public enum NostrDirectMessageSharedContent {
    private static let photoPathExtensions: Set<String> = [
        "avif", "bmp", "gif", "heic", "heif", "jpeg", "jpg", "png", "tif", "tiff", "webp",
    ]

    public static func photoURLs(in message: NostrDirectMessage) -> [URL] {
        var URLs: [URL] = []
        if let attachment = message.attachment,
           attachment.isImage,
           let attachmentURL = URL(string: attachment.url) {
            URLs.append(attachmentURL)
        }
        URLs += TaskContentLinks.allURLs(in: message.content).filter(isPhotoURL)
        return unique(URLs)
    }

    public static func linkURLs(in message: NostrDirectMessage) -> [URL] {
        let attachmentURL = message.attachment.flatMap { URL(string: $0.url)?.absoluteString }
        return unique(TaskContentLinks.allURLs(in: message.content)).filter { url in
            url.absoluteString != attachmentURL && !isPhotoURL(url)
        }
    }

    public static func isPhotoURL(_ url: URL) -> Bool {
        photoPathExtensions.contains(url.pathExtension.lowercased())
    }

    private static func unique(_ URLs: [URL]) -> [URL] {
        var seen = Set<String>()
        return URLs.filter { seen.insert($0.absoluteString).inserted }
    }
}

public struct NostrDirectMessageEncryptedAttachment: Equatable, Sendable {
    public var ciphertext: Data
    public var keyHex: String
    public var nonceHex: String
    public var sha256: String

    public init(ciphertext: Data, keyHex: String, nonceHex: String, sha256: String) {
        self.ciphertext = ciphertext
        self.keyHex = keyHex
        self.nonceHex = nonceHex
        self.sha256 = sha256
    }
}

public enum NostrDirectMessageAttachmentCrypto {
    public static func encrypt(_ plaintext: Data) throws -> NostrDirectMessageEncryptedAttachment {
        let keyData = randomData(count: 32)
        let nonceData = randomData(count: 16)
        let key = SymmetricKey(data: keyData)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce)
        let ciphertext = box.ciphertext + box.tag
        return NostrDirectMessageEncryptedAttachment(
            ciphertext: ciphertext,
            keyHex: keyData.hexString,
            nonceHex: nonceData.hexString,
            sha256: Data(SHA256.hash(data: ciphertext)).hexString
        )
    }

    public static func decrypt(
        _ ciphertext: Data,
        attachment: NostrDirectMessageAttachment
    ) throws -> Data {
        guard ciphertext.count >= 16,
              let keyData = try? Data(hex: attachment.keyHex),
              let nonceData = try? Data(hex: attachment.nonceHex),
              keyData.count == 32,
              nonceData.count == 16 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if let expectedHash = attachment.sha256,
           Data(SHA256.hash(data: ciphertext)).hexString != expectedHash {
            throw CocoaError(.fileReadCorruptFile)
        }
        let tagStart = ciphertext.index(ciphertext.endIndex, offsetBy: -16)
        let box = try AES.GCM.SealedBox(
            nonce: AES.GCM.Nonce(data: nonceData),
            ciphertext: ciphertext[..<tagStart],
            tag: ciphertext[tagStart...]
        )
        return try AES.GCM.open(box, using: SymmetricKey(data: keyData))
    }

    private static func randomData(count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}

public struct NostrGroupConversation: Identifiable, Codable, Equatable, Sendable {
    public static let maximumMemberCount = 17

    public var id: String { groupID }
    public var groupID: String
    public var name: String
    public var memberPublicKeys: [String]
    public var createdAt: Int
    public var nameUpdatedAt: Int?

    public init?(
        name: String,
        memberPublicKeys: [String],
        createdAt: Int,
        nameUpdatedAt: Int? = nil
    ) {
        guard let members = Self.normalizedMembers(memberPublicKeys),
              (2...Self.maximumMemberCount).contains(members.count) else { return nil }
        self.groupID = Self.groupID(for: members)
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.memberPublicKeys = members
        self.createdAt = createdAt
        self.nameUpdatedAt = nameUpdatedAt
    }

    public init?(rumor: NIP17Rumor, identityPublicKey: String) {
        let recipients = Array(Set(rumor.recipientPublicKeys)).sorted()
        guard recipients.count >= 2,
              let members = Self.normalizedMembers(recipients + [rumor.publicKey]),
              members.contains(identityPublicKey.lowercased()),
              members.count <= Self.maximumMemberCount else { return nil }
        self.init(
            name: rumor.tags.first(where: { $0.count >= 2 && $0[0] == "subject" })?[1] ?? "",
            memberPublicKeys: members,
            createdAt: rumor.createdAt,
            nameUpdatedAt: rumor.tags.contains(where: { $0.count >= 2 && $0[0] == "subject" })
                ? rumor.createdAt
                : nil
        )
    }

    public static func groupID(for memberPublicKeys: [String]) -> String {
        let values = normalizedMembers(memberPublicKeys) ?? memberPublicKeys.map { $0.lowercased() }.sorted()
        return Data(SHA256.hash(data: Data(values.joined(separator: ",").utf8))).hexString
    }

    public var displayName: String { name.isEmpty ? "Group" : name }

    private static func normalizedMembers(_ values: [String]) -> [String]? {
        let parsed = Set(values.compactMap { NostrPublicKey.parse($0)?.hexString })
        guard parsed.count == Set(values.map { $0.lowercased() }).count else { return nil }
        return parsed.sorted()
    }
}

public enum ChatMessageRetention: String, Codable, CaseIterable, Sendable {
    case forever
    case oneYear = "1year"
    case sixMonths = "6months"
    case threeMonths = "3months"
    case thirtyDays = "30days"

    public var label: String {
        switch self {
        case .forever: "Forever"
        case .oneYear: "1 year"
        case .sixMonths: "6 months"
        case .threeMonths: "3 months"
        case .thirtyDays: "30 days"
        }
    }

    public func cutoffTimestamp(now: Int = Int(Date().timeIntervalSince1970)) -> Int? {
        let day = 24 * 60 * 60
        switch self {
        case .forever: return nil
        case .oneYear: return now - (365 * day)
        case .sixMonths: return now - (182 * day)
        case .threeMonths: return now - (91 * day)
        case .thirtyDays: return now - (30 * day)
        }
    }
}

public struct DirectMessageHistoryPruneResult: Equatable, Sendable {
    public var removedMessageCount: Int
    public var removedReactionCount: Int

    public init(removedMessageCount: Int = 0, removedReactionCount: Int = 0) {
        self.removedMessageCount = removedMessageCount
        self.removedReactionCount = removedReactionCount
    }

    public var changed: Bool {
        removedMessageCount > 0 || removedReactionCount > 0
    }
}

public enum NostrDirectMessageDeliveryState: String, Codable, Equatable, Sendable {
    case queued
    case sent
    case failed
}

public struct NostrDirectMessage: Identifiable, Codable, Equatable, Sendable {
    public var id: String { rumorEventID }
    public var rumorEventID: String
    public var wrapEventID: String
    public var peerPublicKey: String
    public var senderPublicKey: String
    public var content: String
    public var createdAt: Int
    public var isIncoming: Bool
    public var relayURLs: [String]?
    public var replyToEventID: String?
    public var attachment: NostrDirectMessageAttachment?
    public var groupID: String?
    public var groupMemberPublicKeys: [String]?
    /// Encrypted Taskify metadata for a generated Hermes menu command. Internal commands are
    /// hidden from the visible timeline, but retained so every device can reconstruct the menu.
    public var botUiAction: TaskifyBotUiAction?
    public var botMenuKind: TaskifyBotMenuKind?
    /// Inner rumor tags retained only for authenticated bot-control messages.
    public var botControlTags: [[String]]?
    /// Local delivery state for messages authored by this account. Older snapshots omit this
    /// field and incoming messages leave it nil.
    public var deliveryState: NostrDirectMessageDeliveryState?

    public init(
        rumorEventID: String,
        wrapEventID: String,
        peerPublicKey: String,
        senderPublicKey: String,
        content: String,
        createdAt: Int,
        isIncoming: Bool,
        relayURLs: [String]? = nil,
        replyToEventID: String? = nil,
        attachment: NostrDirectMessageAttachment? = nil,
        groupID: String? = nil,
        groupMemberPublicKeys: [String]? = nil,
        botUiAction: TaskifyBotUiAction? = nil,
        botMenuKind: TaskifyBotMenuKind? = nil,
        botControlTags: [[String]]? = nil,
        deliveryState: NostrDirectMessageDeliveryState? = nil
    ) {
        self.rumorEventID = rumorEventID.lowercased()
        self.wrapEventID = wrapEventID.lowercased()
        self.peerPublicKey = peerPublicKey.lowercased()
        self.senderPublicKey = senderPublicKey.lowercased()
        self.content = content
        self.createdAt = createdAt
        self.isIncoming = isIncoming
        self.relayURLs = TaskifyRelayURL.normalizedList(relayURLs ?? []).nilIfEmpty
        self.replyToEventID = replyToEventID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty
        self.attachment = attachment
        self.groupID = groupID?.lowercased()
        self.groupMemberPublicKeys = groupMemberPublicKeys?.map { $0.lowercased() }.sorted().nilIfEmpty
        self.botUiAction = botUiAction
        self.botMenuKind = botMenuKind
        self.botControlTags = botControlTags
        self.deliveryState = isIncoming ? nil : deliveryState
    }

    public init?(
        decrypted: NIP17DecryptedRumor,
        identityPublicKey: String,
        relayURLs: [String] = []
    ) {
        let rumor = decrypted.rumor
        let identity = identityPublicKey.lowercased()
        let recipients = Array(Set(rumor.recipientPublicKeys)).sorted()
        guard rumor.kind == NIP17GiftWrap.rumorKind || rumor.kind == NostrDirectMessageAttachment.rumorKind,
              rumor.verifyID(),
              !rumor.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !recipients.isEmpty else { return nil }

        let incoming = rumor.publicKey != identity
        let peer: String
        let group: NostrGroupConversation?
        if recipients.count >= 2 {
            guard let parsedGroup = NostrGroupConversation(
                rumor: rumor,
                identityPublicKey: identity
            ) else { return nil }
            group = parsedGroup
            peer = parsedGroup.groupID
        } else {
            guard let onlyRecipient = recipients.first else { return nil }
            group = nil
            if incoming {
                guard onlyRecipient == identity else { return nil }
                peer = rumor.publicKey
            } else {
                peer = onlyRecipient
            }
            guard NostrPublicKey.parse(peer) != nil else { return nil }
        }

        let attachment: NostrDirectMessageAttachment?
        if rumor.kind == NostrDirectMessageAttachment.rumorKind {
            guard let parsedAttachment = NostrDirectMessageAttachment(rumor: rumor) else { return nil }
            attachment = parsedAttachment
        } else {
            attachment = nil
        }

        self.init(
            rumorEventID: rumor.id,
            wrapEventID: decrypted.wrapEventID,
            peerPublicKey: peer,
            senderPublicKey: rumor.publicKey,
            content: rumor.content,
            createdAt: rumor.createdAt,
            isIncoming: incoming,
            relayURLs: relayURLs,
            replyToEventID: rumor.tags.first(where: { $0.count >= 2 && $0[0] == "e" })?[1],
            attachment: attachment,
            groupID: group?.groupID,
            groupMemberPublicKeys: group?.memberPublicKeys,
            botUiAction: group == nil ? TaskifyBotUiContract.action(from: rumor.tags) : nil,
            botMenuKind: incoming && group == nil && attachment == nil
                ? TaskifyBotMenuKind.from(tags: rumor.tags) : nil,
            botControlTags: group == nil && attachment == nil &&
                rumor.tags.contains(where: { $0.first == "taskify-bot-command-permissions" })
                ? rumor.tags : nil,
            deliveryState: incoming ? nil : .sent
        )
    }

    public var sharedBoard: SharedBoardDelivery? {
        guard attachment == nil,
              case .board(let board) = TaskifyShareEnvelope.decode(content: content)?.item else { return nil }
        return board
    }

    public var sharedItemPreview: String? {
        guard let envelope = TaskifyShareEnvelope.decode(content: content) else { return nil }
        switch envelope.item {
        case .task(let task): return "Shared task: \(task.title)"
        case .calendarEvent(let event): return "Shared event: \(event.displayTitle)"
        case .board(let board): return board.boardName.map { "Shared board: \($0)" } ?? board.displayName
        default: return nil
        }
    }

    private var previewContent: String { attachment?.messagePreview ?? sharedItemPreview ?? content }

    public var isFilteredByChatSafety: Bool {
        TaskifyChatSafety.isObjectionable(previewContent)
            || (attachment != nil && TaskifyChatSafety.isObjectionable(attachment?.filename ?? ""))
    }

    public var displayContent: String {
        isFilteredByChatSafety ? TaskifyChatSafety.hiddenMessage : previewContent
    }

    /// Matches the fields surfaced by Taskify's conversation search without
    /// requiring the UI to understand attachment payload details.
    public func matchesSearch(_ query: String, senderName: String? = nil) -> Bool {
        let needle = Self.normalizedSearchText(query)
        guard !needle.isEmpty else { return false }
        if isFilteredByChatSafety {
            return [displayContent, senderName].compactMap { $0 }.contains {
                Self.normalizedSearchText($0).contains(needle)
            }
        }
        let values = [
            content,
            displayContent,
            attachment?.filename,
            attachment?.mimeType,
            senderName,
        ]
        return values.compactMap { $0 }.contains {
            Self.normalizedSearchText($0).contains(needle)
        }
    }

    private static func normalizedSearchText(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

public struct NostrDirectMessageReaction: Identifiable, Codable, Equatable, Sendable {
    public var id: String { rumorEventID }
    public var rumorEventID: String
    public var wrapEventID: String
    public var targetEventID: String
    public var senderPublicKey: String
    public var peerPublicKey: String
    public var emoji: String
    public var createdAt: Int
    public var groupID: String?
    public var groupMemberPublicKeys: [String]?

    public init(
        rumorEventID: String,
        wrapEventID: String,
        targetEventID: String,
        senderPublicKey: String,
        peerPublicKey: String,
        emoji: String,
        createdAt: Int,
        groupID: String? = nil,
        groupMemberPublicKeys: [String]? = nil
    ) {
        self.rumorEventID = rumorEventID.lowercased()
        self.wrapEventID = wrapEventID.lowercased()
        self.targetEventID = targetEventID.lowercased()
        self.senderPublicKey = senderPublicKey.lowercased()
        self.peerPublicKey = peerPublicKey.lowercased()
        self.emoji = emoji
        self.createdAt = createdAt
        self.groupID = groupID?.lowercased()
        self.groupMemberPublicKeys = groupMemberPublicKeys?.map { $0.lowercased() }.sorted().nilIfEmpty
    }

    public init?(
        decrypted: NIP17DecryptedRumor,
        identityPublicKey: String
    ) {
        let rumor = decrypted.rumor
        let identity = identityPublicKey.lowercased()
        guard rumor.kind == 7,
              rumor.verifyID(),
              let target = rumor.tags.first(where: { $0.count >= 2 && $0[0] == "e" })?[1]
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty else {
            return nil
        }
        let recipients = Array(Set(rumor.recipientPublicKeys)).sorted()
        let incoming = rumor.publicKey != identity
        let peer: String
        let group: NostrGroupConversation?
        if recipients.count >= 2 {
            guard let parsedGroup = NostrGroupConversation(
                rumor: rumor,
                identityPublicKey: identity
            ) else { return nil }
            group = parsedGroup
            peer = parsedGroup.groupID
        } else {
            group = nil
            if incoming {
                guard recipients.contains(identity) else { return nil }
                peer = rumor.publicKey
            } else {
                guard let recipient = recipients.first else { return nil }
                peer = recipient
            }
            guard NostrPublicKey.parse(peer) != nil else { return nil }
        }
        let value = rumor.content.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(
            rumorEventID: rumor.id,
            wrapEventID: decrypted.wrapEventID,
            targetEventID: target,
            senderPublicKey: rumor.publicKey,
            peerPublicKey: peer,
            emoji: value.isEmpty ? "❤️" : value,
            createdAt: rumor.createdAt,
            groupID: group?.groupID,
            groupMemberPublicKeys: group?.memberPublicKeys
        )
    }

    public var isRemoval: Bool { emoji == "-" }
}

public struct NostrDirectMessageThread: Identifiable, Equatable, Sendable {
    public var id: String { peerPublicKey }
    public var peerPublicKey: String
    /// Set at construction; `hiddenMessageIDs` and `latestVisibleMessage` are derived from it then.
    public var messages: [NostrDirectMessage]
    public var sharedTasks: [SharedInboxItem]
    public var sharedContacts: [SharedContactInboxItem]
    public var calendarInvites: [SharedCalendarInviteInboxItem]
    public var sharedBoards: [SharedBoardInboxItem]
    public var unreadCount: Int
    public var actionRequiredCount: Int
    /// Internal Hermes menu/command traffic, resolved once when the thread is built. Reading
    /// `latestMessage` from a chat row used to re-project the whole thread each time.
    public private(set) var hiddenMessageIDs: Set<String>
    public private(set) var latestVisibleMessage: NostrDirectMessage?

    public init(
        peerPublicKey: String,
        messages: [NostrDirectMessage],
        sharedTasks: [SharedInboxItem] = [],
        sharedContacts: [SharedContactInboxItem] = [],
        calendarInvites: [SharedCalendarInviteInboxItem] = [],
        sharedBoards: [SharedBoardInboxItem] = [],
        unreadCount: Int,
        actionRequiredCount: Int = 0,
        hermesProjection: HermesBotUiProjection? = nil
    ) {
        self.peerPublicKey = peerPublicKey
        self.messages = messages
        self.sharedTasks = sharedTasks
        self.sharedContacts = sharedContacts
        self.calendarInvites = calendarInvites
        self.sharedBoards = sharedBoards
        self.unreadCount = unreadCount
        self.actionRequiredCount = actionRequiredCount
        let projection = hermesProjection
            ?? HermesModelPickerProjection.project(messages: messages, enabled: true)
        self.hiddenMessageIDs = projection.hiddenMessageIDs
        self.latestVisibleMessage = messages.last {
            !projection.hiddenMessageIDs.contains($0.rumorEventID)
        }
    }

    /// Internal Hermes catalog traffic is absent, while the listing response remains available
    /// for the native picker to render.
    public var visibleMessages: [NostrDirectMessage] {
        messages.filter { !hiddenMessageIDs.contains($0.rumorEventID) }
    }
    public var latestMessage: NostrDirectMessage? { latestVisibleMessage }
    public var latestSharedTask: SharedInboxItem? { sharedTasks.last }
    public var latestSharedContact: SharedContactInboxItem? { sharedContacts.last }
    public var latestCalendarInvite: SharedCalendarInviteInboxItem? { calendarInvites.last }
    public var latestSharedBoard: SharedBoardInboxItem? { sharedBoards.last }
    public var latestActivityTimestamp: Int {
        [
            latestMessage?.createdAt ?? 0,
            Int(latestSharedTask?.receivedAt.timeIntervalSince1970 ?? 0),
            Int(latestSharedContact?.receivedAt.timeIntervalSince1970 ?? 0),
            Int(latestCalendarInvite?.receivedAt.timeIntervalSince1970 ?? 0),
            Int(latestSharedBoard?.receivedAt.timeIntervalSince1970 ?? 0),
        ].max() ?? 0
    }
}

public extension TaskifySnapshot {
    var groupConversations: [NostrGroupConversation] {
        (nostrGroupConversations ?? []).sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.groupID < $1.groupID
        }
    }

    func groupConversation(id: String) -> NostrGroupConversation? {
        let normalized = id.lowercased()
        return (nostrGroupConversations ?? []).first { $0.groupID == normalized }
    }

    @discardableResult
    mutating func upsertGroupConversation(_ group: NostrGroupConversation) -> Bool {
        var values = nostrGroupConversations ?? []
        if let index = values.firstIndex(where: { $0.groupID == group.groupID }) {
            var current = values[index]
            current.createdAt = min(current.createdAt, group.createdAt)
            guard (group.nameUpdatedAt ?? 0) > (current.nameUpdatedAt ?? 0) else {
                if current != values[index] {
                    values[index] = current
                    nostrGroupConversations = values
                    return true
                }
                return false
            }
            current.name = group.name
            current.nameUpdatedAt = group.nameUpdatedAt
            current.memberPublicKeys = group.memberPublicKeys
            values[index] = current
        } else {
            values.append(group)
        }
        nostrGroupConversations = values
        return true
    }

    var directMessageHistory: [NostrDirectMessage] {
        Self.sortedDirectMessages(directMessages ?? [])
    }

    /// Applies the same local cache-retention contract as the PWA. This deliberately does not
    /// publish Nostr deletion events: retention is a device privacy/storage preference, not a
    /// request to erase another participant's copy of a conversation.
    @discardableResult
    mutating func pruneDirectMessageHistory(olderThan cutoff: Int) -> DirectMessageHistoryPruneResult {
        let messages = directMessages ?? []
        // A received token is never redeemed in-app while the wallet is phased out, so the chat
        // is the user's only copy of it: retention never prunes those messages.
        let keptMessages = messages.filter { $0.createdAt >= cutoff || $0.holdsReceivedCashuToken }
        let removedMessages = messages.filter { $0.createdAt < cutoff && !$0.holdsReceivedCashuToken }
        let removedEventIDs = Set(
            removedMessages.flatMap { [$0.rumorEventID, $0.wrapEventID] }
        )

        let reactions = directMessageReactions ?? []
        let keptReactions = reactions.filter {
            $0.createdAt >= cutoff && !removedEventIDs.contains($0.targetEventID)
        }

        directMessages = keptMessages.nilIfEmpty
        directMessageReactions = keptReactions.nilIfEmpty
        return DirectMessageHistoryPruneResult(
            removedMessageCount: messages.count - keptMessages.count,
            removedReactionCount: reactions.count - keptReactions.count
        )
    }

    /// Clears locally cached chat history while suppressing the recent relay replay window. The
    /// inbox subscription intentionally looks back 30 days for NIP-17 timestamp jitter and missed
    /// deliveries; without these temporary IDs, a user's cleared messages would return on launch.
    @discardableResult
    mutating func clearDirectMessageHistory(
        now: Int = Int(Date().timeIntervalSince1970),
        replayLookback: Int = 30 * 24 * 60 * 60,
        suppressionDuration: Int = 31 * 24 * 60 * 60,
        maximumSuppressedEventCount: Int = 1_600
    ) -> DirectMessageHistoryPruneResult {
        let messages = directMessages ?? []
        let reactions = directMessageReactions ?? []
        let replayCutoff = now - max(0, replayLookback)
        let expiry = now + max(0, suppressionDuration)
        var suppressed = (directMessageDeletedEventIDs ?? [:]).filter { $0.value > now }

        for message in messages where message.createdAt >= replayCutoff {
            suppressed[message.rumorEventID] = expiry
            suppressed[message.wrapEventID] = expiry
        }
        if suppressed.count > maximumSuppressedEventCount {
            let newest = suppressed
                .sorted {
                    if $0.value != $1.value { return $0.value > $1.value }
                    return $0.key > $1.key
                }
                .prefix(maximumSuppressedEventCount)
            suppressed = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }

        directMessages = nil
        directMessageReactions = nil
        directMessageDeletedEventIDs = suppressed.nilIfEmpty
        return DirectMessageHistoryPruneResult(
            removedMessageCount: messages.count,
            removedReactionCount: reactions.count
        )
    }

    func directMessages(with peerPublicKey: String) -> [NostrDirectMessage] {
        guard let peer = Self.normalizedConversationID(peerPublicKey) else { return [] }
        return Self.sortedDirectMessages(
            (directMessages ?? []).filter { $0.peerPublicKey == peer }
        )
    }

    func directMessageThreads() -> [NostrDirectMessageThread] {
        directMessageThreads(projectionFor: nil)
    }

    /// `projectionFor` lets an owner that persists across snapshot writes (the lookup cache)
    /// reuse a thread's unchanged projection instead of re-parsing its whole history. Passed the
    /// peer and its messages, already in relay order.
    func directMessageThreads(
        projectionFor hermesProjection: ((String, [NostrDirectMessage]) -> HermesBotUiProjection)?
    ) -> [NostrDirectMessageThread] {
        let conversations = nostrGroupConversations ?? []
        let conversationByID = Dictionary(
            conversations.map { ($0.groupID, $0) },
            uniquingKeysWith: { current, candidate in
                (candidate.nameUpdatedAt ?? candidate.createdAt)
                    > (current.nameUpdatedAt ?? current.createdAt)
                    ? candidate
                    : current
            }
        )
        let groupedMessages = Dictionary(
            grouping: directMessages ?? [],
            by: \NostrDirectMessage.peerPublicKey
        )
        let groupedShares = Dictionary(
            grouping: (sharedInboxItems ?? []).filter { $0.status != .deleted },
            by: { $0.conversationPublicKey }
        )
        let groupedContacts = Dictionary(
            grouping: (sharedContactInboxItems ?? []).filter { $0.status != .deleted },
            by: \.conversationPublicKey
        )
        let groupedCalendarInvites = Dictionary(
            grouping: (sharedCalendarInviteItems ?? []).filter { $0.status != .deleted },
            by: { $0.conversationPublicKey }
        )
        let boardShares = sharedBoardInboxItems ?? []
        let groupedBoards = Dictionary(grouping: boardShares, by: \.conversationPublicKey)
        let groupIDs = Set(conversationByID.keys)
        let peerIDs = Set(groupedMessages.keys)
            .union(groupedShares.keys)
            .union(groupedContacts.keys)
            .union(groupedCalendarInvites.keys)
            .union(boardShares.filter { $0.status != .deleted }.map(\.conversationPublicKey))
            .union(groupIDs)
        let threads = peerIDs.map { peer -> NostrDirectMessageThread in
            let sorted = Self.sortedDirectMessages(groupedMessages[peer] ?? [])
            let sharedTasks = (groupedShares[peer] ?? []).sorted {
                if $0.receivedAt != $1.receivedAt { return $0.receivedAt < $1.receivedAt }
                return $0.id < $1.id
            }
            let sharedContacts = (groupedContacts[peer] ?? []).sorted {
                if $0.receivedAt != $1.receivedAt { return $0.receivedAt < $1.receivedAt }
                return $0.id < $1.id
            }
            let calendarInvites = (groupedCalendarInvites[peer] ?? []).sorted {
                if $0.receivedAt != $1.receivedAt { return $0.receivedAt < $1.receivedAt }
                return $0.id < $1.id
            }
            let boardShares = groupedBoards[peer] ?? []
            let boardRumorIDs = Set(boardShares.map(\.rumorEventID))
            let sharedBoards = boardShares.filter { $0.status != .deleted }.sorted {
                if $0.receivedAt != $1.receivedAt { return $0.receivedAt < $1.receivedAt }
                return $0.id < $1.id
            }
            let readAt = directMessageReadAt?[peer] ?? 0
            let mutedAt = directMessageMutedGroups?[peer]
            // `sorted` is already in relay order, so the projection need not sort again.
            let projection = hermesProjection?(peer, sorted)
                ?? HermesModelPickerProjection.project(orderedMessages: sorted, enabled: true)
            let hiddenHermesIDs = projection.hiddenMessageIDs
            return NostrDirectMessageThread(
                peerPublicKey: peer,
                messages: sorted.filter { !boardRumorIDs.contains($0.rumorEventID) },
                sharedTasks: sharedTasks,
                sharedContacts: sharedContacts,
                calendarInvites: calendarInvites,
                sharedBoards: sharedBoards,
                unreadCount: sorted.filter {
                    $0.isIncoming &&
                        !hiddenHermesIDs.contains($0.rumorEventID) &&
                        $0.createdAt > readAt &&
                        $0.createdAt < (mutedAt ?? .max)
                }.count,
                actionRequiredCount: sharedTasks.filter { $0.status == .pending }.count
                    + sharedContacts.filter { $0.isIncoming && $0.status == .pending }.count
                    + calendarInvites.filter { $0.status == .pending }.count
                    + sharedBoards.filter { $0.status == .pending }.count,
                hermesProjection: projection
            )
        }
        return threads.sorted {
            let lhs = $0.latestActivityTimestamp
            let rhs = $1.latestActivityTimestamp
            if lhs != rhs { return lhs > rhs }
            let lhsGroupCreated = conversationByID[$0.peerPublicKey]?.createdAt ?? 0
            let rhsGroupCreated = conversationByID[$1.peerPublicKey]?.createdAt ?? 0
            if lhsGroupCreated != rhsGroupCreated { return lhsGroupCreated > rhsGroupCreated }
            return $0.peerPublicKey < $1.peerPublicKey
        }
    }

    /// Builds the inbox without rescanning every model-wide message/share collection once for
    /// each thread. Archive state can be decided from the already-computed latest activity.
    func activeDirectMessageThreads() -> [NostrDirectMessageThread] {
        activeDirectMessageThreads(projectionFor: nil)
    }

    func activeDirectMessageThreads(
        projectionFor hermesProjection: ((String, [NostrDirectMessage]) -> HermesBotUiProjection)?
    ) -> [NostrDirectMessageThread] {
        let archivedAt = directMessageArchivedAt ?? [:]
        guard !archivedAt.isEmpty else {
            return directMessageThreads(projectionFor: hermesProjection)
        }
        let groupCreatedAt = Dictionary(
            (nostrGroupConversations ?? []).map {
                ($0.groupID, $0.createdAt)
            },
            uniquingKeysWith: min
        )
        return directMessageThreads(projectionFor: hermesProjection).filter { thread in
            guard let archivedTimestamp = archivedAt[thread.peerPublicKey] else { return true }
            return max(
                thread.latestActivityTimestamp,
                groupCreatedAt[thread.peerPublicKey] ?? 0
            ) > archivedTimestamp
        }
    }

    /// The app-wide unread total. Blocked peers are left out for the same reason they never
    /// notify: their messages should not ask for attention.
    func directMessageUnreadCount(in threads: [NostrDirectMessageThread]) -> Int {
        let blocked = Set(directMessageBlockedPeers ?? [])
        return threads.reduce(0) { total, thread in
            blocked.contains(thread.peerPublicKey) ? total : total + thread.unreadCount
        }
    }

    func isDirectMessageThreadArchived(_ peerPublicKey: String) -> Bool {
        guard let peer = Self.normalizedConversationID(peerPublicKey),
              let archivedAt = directMessageArchivedAt?[peer] else { return false }
        let latestMessage = (directMessages ?? [])
            .filter { $0.peerPublicKey == peer }
            .map(\.createdAt)
            .max() ?? 0
        let latestSharedTask = (sharedInboxItems ?? [])
            .filter { $0.status != .deleted && $0.conversationPublicKey == peer }
            .map { Int($0.receivedAt.timeIntervalSince1970) }
            .max() ?? 0
        let latestSharedContact = (sharedContactInboxItems ?? [])
            .filter { $0.status != .deleted && $0.conversationPublicKey == peer }
            .map { Int($0.receivedAt.timeIntervalSince1970) }
            .max() ?? 0
        let latestCalendarInvite = (sharedCalendarInviteItems ?? [])
            .filter { $0.status != .deleted && $0.conversationPublicKey == peer }
            .map { Int($0.receivedAt.timeIntervalSince1970) }
            .max() ?? 0
        let latestSharedBoard = (sharedBoardInboxItems ?? [])
            .filter { $0.status != .deleted && $0.conversationPublicKey == peer }
            .map { Int($0.receivedAt.timeIntervalSince1970) }
            .max() ?? 0
        let groupCreatedAt = groupConversation(id: peer)?.createdAt ?? 0
        return ([
            latestMessage, latestSharedTask, latestSharedContact, latestCalendarInvite,
            latestSharedBoard, groupCreatedAt,
        ].max() ?? 0) <= archivedAt
    }

    @discardableResult
    mutating func archiveDirectMessageThread(
        peerPublicKey: String,
        at timestamp: Int = Int(Date().timeIntervalSince1970)
    ) -> Bool {
        guard let peer = Self.normalizedConversationID(peerPublicKey) else { return false }
        let latestMessage = (directMessages ?? [])
            .filter { $0.peerPublicKey == peer }
            .map(\.createdAt)
            .max() ?? 0
        let latestSharedTask = (sharedInboxItems ?? [])
            .filter { $0.status != .deleted && $0.conversationPublicKey == peer }
            .map { Int($0.receivedAt.timeIntervalSince1970) }
            .max() ?? 0
        let latestSharedContact = (sharedContactInboxItems ?? [])
            .filter { $0.status != .deleted && $0.conversationPublicKey == peer }
            .map { Int($0.receivedAt.timeIntervalSince1970) }
            .max() ?? 0
        let latestCalendarInvite = (sharedCalendarInviteItems ?? [])
            .filter { $0.status != .deleted && $0.conversationPublicKey == peer }
            .map { Int($0.receivedAt.timeIntervalSince1970) }
            .max() ?? 0
        let latestSharedBoard = (sharedBoardInboxItems ?? [])
            .filter { $0.status != .deleted && $0.conversationPublicKey == peer }
            .map { Int($0.receivedAt.timeIntervalSince1970) }
            .max() ?? 0
        let latestActivity = [
            timestamp,
            latestMessage,
            latestSharedTask,
            latestSharedContact,
            latestCalendarInvite,
            latestSharedBoard,
            groupConversation(id: peer)?.createdAt ?? 0,
        ].max() ?? timestamp
        let archivedAt = max(
            timestamp,
            latestActivity
        )
        var states = directMessageArchivedAt ?? [:]
        guard states[peer] != archivedAt else { return false }
        states[peer] = archivedAt
        directMessageArchivedAt = states
        _ = markDirectMessageThreadRead(peerPublicKey: peer, through: archivedAt)
        return true
    }

    @discardableResult
    mutating func unarchiveDirectMessageThread(peerPublicKey: String) -> Bool {
        guard let peer = Self.normalizedConversationID(peerPublicKey),
              directMessageArchivedAt?[peer] != nil else { return false }
        var states = directMessageArchivedAt ?? [:]
        states.removeValue(forKey: peer)
        directMessageArchivedAt = states.nilIfEmpty
        return true
    }

    @discardableResult
    mutating func deleteDirectMessageThread(
        peerPublicKey: String,
        at timestamp: Int = Int(Date().timeIntervalSince1970),
        suppressionDuration: Int = 3 * 24 * 60 * 60
    ) -> Bool {
        guard let peer = Self.normalizedConversationID(peerPublicKey) else { return false }
        let removedMessages = (directMessages ?? []).filter { $0.peerPublicKey == peer }
        let removedSharedTasks = (sharedInboxItems ?? []).filter {
            $0.status != .deleted && $0.conversationPublicKey == peer
        }
        let removedSharedContacts = (sharedContactInboxItems ?? []).filter {
            $0.status != .deleted && $0.conversationPublicKey == peer
        }
        let removedCalendarInvites = (sharedCalendarInviteItems ?? []).filter {
            $0.status != .deleted && $0.conversationPublicKey == peer
        }
        let removedSharedBoards = (sharedBoardInboxItems ?? []).filter {
            $0.status != .deleted && $0.conversationPublicKey == peer
        }
        let hadGroup = groupConversation(id: peer) != nil
        guard !removedMessages.isEmpty || !removedSharedTasks.isEmpty ||
                !removedSharedContacts.isEmpty || !removedCalendarInvites.isEmpty ||
                !removedSharedBoards.isEmpty || hadGroup else {
            return false
        }

        let expiry = timestamp + max(0, suppressionDuration)
        var suppressed = (directMessageDeletedEventIDs ?? [:]).filter { $0.value > timestamp }
        for message in removedMessages {
            suppressed[message.rumorEventID] = expiry
            suppressed[message.wrapEventID] = expiry
        }
        if suppressed.count > 1_600 {
            let newest = suppressed.sorted { $0.value > $1.value }.prefix(1_600)
            suppressed = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        directMessageDeletedEventIDs = suppressed.nilIfEmpty
        // Durable conversation-level tombstone for the paired Watch cache, bounded like the
        // event-suppression map it complements: entries expire once the relay replay lookback
        // can no longer resurrect the thread, and old deletions make room for newer ones.
        var deletedThreads = (directMessageDeletedThreadAt ?? [:]).filter {
            $0.value + max(0, suppressionDuration) > timestamp
        }
        deletedThreads[peer] = timestamp
        if deletedThreads.count > 200 {
            deletedThreads = Dictionary(
                uniqueKeysWithValues: deletedThreads
                    .sorted { $0.value > $1.value }
                    .prefix(200)
                    .map { ($0.key, $0.value) }
            )
        }
        directMessageDeletedThreadAt = deletedThreads.nilIfEmpty
        directMessages = (directMessages ?? []).filter { $0.peerPublicKey != peer }.nilIfEmpty
        directMessageReactions = (directMessageReactions ?? []).filter { $0.peerPublicKey != peer }.nilIfEmpty
        if !removedSharedTasks.isEmpty {
            var items = sharedInboxItems ?? []
            let respondedAt = Date(timeIntervalSince1970: TimeInterval(timestamp))
            for index in items.indices where
                items[index].status != .deleted &&
                items[index].conversationPublicKey == peer {
                items[index].status = .deleted
                items[index].respondedAt = respondedAt
            }
            sharedInboxItems = items.nilIfEmpty
        }
        if !removedSharedContacts.isEmpty {
            var items = sharedContactInboxItems ?? []
            let respondedAt = Date(timeIntervalSince1970: TimeInterval(timestamp))
            for index in items.indices where
                items[index].status != .deleted &&
                items[index].conversationPublicKey == peer {
                items[index].status = .deleted
                items[index].respondedAt = respondedAt
            }
            sharedContactInboxItems = items.nilIfEmpty
        }
        if !removedCalendarInvites.isEmpty {
            var items = sharedCalendarInviteItems ?? []
            let respondedAt = Date(timeIntervalSince1970: TimeInterval(timestamp))
            for index in items.indices where
                items[index].status != .deleted &&
                items[index].conversationPublicKey == peer {
                items[index].status = .deleted
                items[index].respondedAt = respondedAt
            }
            sharedCalendarInviteItems = items.nilIfEmpty
        }
        if !removedSharedBoards.isEmpty {
            var items = sharedBoardInboxItems ?? []
            let respondedAt = Date(timeIntervalSince1970: TimeInterval(timestamp))
            for index in items.indices where
                items[index].status != .deleted &&
                items[index].conversationPublicKey == peer {
                items[index].status = .deleted
                items[index].respondedAt = respondedAt
            }
            sharedBoardInboxItems = items.nilIfEmpty
        }
        directMessageReadAt?.removeValue(forKey: peer)
        directMessageArchivedAt?.removeValue(forKey: peer)
        if hadGroup {
            nostrGroupConversations = (nostrGroupConversations ?? [])
                .filter { $0.groupID != peer }
                .nilIfEmpty
            directMessageMutedGroups?.removeValue(forKey: peer)
            directMessageLeftGroups = directMessageLeftGroups?.filter { $0 != peer }.nilIfEmpty
        }
        return true
    }

    func isDirectMessagePeerBlocked(_ peerPublicKey: String) -> Bool {
        guard let peer = Self.normalizedConversationID(peerPublicKey) else { return false }
        return directMessageBlockedPeers?.contains(peer) == true
    }

    @discardableResult
    mutating func setDirectMessagePeerBlocked(_ peerPublicKey: String, blocked: Bool) -> Bool {
        guard let peer = NostrPublicKey.parse(peerPublicKey)?.hexString else { return false }
        var values = Set(directMessageBlockedPeers ?? [])
        let changed = blocked ? values.insert(peer).inserted : values.remove(peer) != nil
        guard changed else { return false }
        directMessageBlockedPeers = values.sorted().nilIfEmpty
        return true
    }

    func isDirectMessageGroupMuted(_ groupID: String) -> Bool {
        guard let group = Self.normalizedConversationID(groupID) else { return false }
        return directMessageMutedGroups?[group] != nil
    }

    @discardableResult
    mutating func setDirectMessageGroupMuted(
        _ groupID: String,
        muted: Bool,
        at timestamp: Int = Int(Date().timeIntervalSince1970)
    ) -> Bool {
        guard let group = Self.normalizedConversationID(groupID), groupConversation(id: group) != nil else {
            return false
        }
        var states = directMessageMutedGroups ?? [:]
        let changed: Bool
        if muted {
            changed = states[group] != timestamp
            states[group] = timestamp
        } else {
            changed = states.removeValue(forKey: group) != nil
        }
        guard changed else { return false }
        directMessageMutedGroups = states.nilIfEmpty
        return true
    }

    func hasLeftDirectMessageGroup(_ groupID: String) -> Bool {
        guard let group = Self.normalizedConversationID(groupID) else { return false }
        return directMessageLeftGroups?.contains(group) == true
    }

    @discardableResult
    mutating func setDirectMessageGroupLeft(_ groupID: String, left: Bool) -> Bool {
        guard let group = Self.normalizedConversationID(groupID), groupConversation(id: group) != nil else {
            return false
        }
        var values = Set(directMessageLeftGroups ?? [])
        let changed = left ? values.insert(group).inserted : values.remove(group) != nil
        guard changed else { return false }
        directMessageLeftGroups = values.sorted().nilIfEmpty
        return true
    }

    func directMessageReactions(for message: NostrDirectMessage) -> [NostrDirectMessageReaction] {
        (directMessageReactions ?? [])
            .filter {
                !$0.isRemoval &&
                    $0.peerPublicKey == message.peerPublicKey &&
                    ($0.targetEventID == message.rumorEventID || $0.targetEventID == message.wrapEventID)
            }
            .sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
                return $0.rumorEventID < $1.rumorEventID
            }
    }

    @discardableResult
    mutating func ingestDirectMessage(
        _ message: NostrDirectMessage,
        maximumCount: Int = .max,
        now: Int = Int(Date().timeIntervalSince1970)
    ) -> Bool {
        guard Self.normalizedConversationID(message.peerPublicKey) != nil,
              message.groupID == nil || message.groupID == message.peerPublicKey,
              !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let suppressed = (directMessageDeletedEventIDs ?? [:]).filter { $0.value > now }
        directMessageDeletedEventIDs = suppressed.nilIfEmpty
        guard suppressed[message.rumorEventID] == nil,
              suppressed[message.wrapEventID] == nil else { return false }
        var values = directMessages ?? []
        if let existingIndex = values.firstIndex(where: {
            $0.rumorEventID == message.rumorEventID
        }) {
            let existing = values[existingIndex]
            // A sender-copy echo proves that the sender's inbox stored the wrap. Only the
            // outbox can confirm that a recipient relay accepted the outgoing message.
            guard !existing.isIncoming, !message.isIncoming,
                  existing.wrapEventID == existing.rumorEventID,
                  message.wrapEventID != message.rumorEventID else { return false }
            values[existingIndex].wrapEventID = message.wrapEventID
            values[existingIndex].relayURLs = message.relayURLs
            directMessages = values
            return true
        }
        values.append(message)
        values = Self.sortedDirectMessages(values)
        if values.count > maximumCount {
            values.removeFirst(values.count - maximumCount)
        }
        directMessages = values
        return true
    }

    /// The batch form of `ingestDirectMessage`: one array copy, one sort and one cap for a whole
    /// history replay. Ingesting a backfill one message at a time re-sorted every stored message
    /// per message, which is quadratic in the history size.
    ///
    /// Returns the rumor IDs that were added or changed, so callers can run per-message side
    /// effects for exactly the messages the single-message form would have accepted.
    @discardableResult
    mutating func ingestDirectMessages(
        _ incoming: [NostrDirectMessage],
        maximumCount: Int = .max,
        now: Int = Int(Date().timeIntervalSince1970)
    ) -> Set<String> {
        guard !incoming.isEmpty else { return [] }
        var values = directMessages ?? []
        var indexByRumorID = [String: Int](minimumCapacity: values.count + incoming.count)
        for (index, message) in values.enumerated() {
            indexByRumorID[message.rumorEventID] = index
        }
        var suppressed: [String: Int]?
        var accepted: Set<String> = []
        var appended = false
        for message in incoming {
            guard Self.normalizedConversationID(message.peerPublicKey) != nil,
                  message.groupID == nil || message.groupID == message.peerPublicKey,
                  !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            if suppressed == nil {
                let current = (directMessageDeletedEventIDs ?? [:]).filter { $0.value > now }
                directMessageDeletedEventIDs = current.nilIfEmpty
                suppressed = current
            }
            guard suppressed?[message.rumorEventID] == nil,
                  suppressed?[message.wrapEventID] == nil else { continue }
            if let existingIndex = indexByRumorID[message.rumorEventID] {
                let existing = values[existingIndex]
                // A sender-copy echo proves that the sender's inbox stored the wrap. Only the
                // outbox can confirm that a recipient relay accepted the outgoing message.
                guard !existing.isIncoming, !message.isIncoming,
                      existing.wrapEventID == existing.rumorEventID,
                      message.wrapEventID != message.rumorEventID else { continue }
                values[existingIndex].wrapEventID = message.wrapEventID
                values[existingIndex].relayURLs = message.relayURLs
                accepted.insert(message.rumorEventID)
                continue
            }
            values.append(message)
            indexByRumorID[message.rumorEventID] = values.count - 1
            accepted.insert(message.rumorEventID)
            appended = true
        }
        guard !accepted.isEmpty else { return [] }
        if appended {
            values = Self.sortedDirectMessages(values)
            if values.count > maximumCount {
                values.removeFirst(values.count - maximumCount)
            }
        }
        directMessages = values
        return accepted
    }

    @discardableResult
    mutating func setDirectMessageDeliveryState(
        rumorEventID: String,
        state: NostrDirectMessageDeliveryState
    ) -> Bool {
        let eventID = rumorEventID.lowercased()
        var values = directMessages ?? []
        guard let index = values.firstIndex(where: { $0.rumorEventID == eventID }),
              !values[index].isIncoming,
              values[index].deliveryState != .sent || state == .sent,
              values[index].deliveryState != state else { return false }
        values[index].deliveryState = state
        directMessages = values
        return true
    }

    @discardableResult
    mutating func ingestDirectMessageReaction(
        _ reaction: NostrDirectMessageReaction,
        maximumCount: Int = 800,
        now: Int = Int(Date().timeIntervalSince1970)
    ) -> Bool {
        let suppressed = (directMessageDeletedEventIDs ?? [:]).filter { $0.value > now }
        directMessageDeletedEventIDs = suppressed.nilIfEmpty
        guard suppressed[reaction.rumorEventID] == nil,
              suppressed[reaction.wrapEventID] == nil,
              suppressed[reaction.targetEventID] == nil else { return false }

        let target = (directMessages ?? []).first(where: {
            $0.rumorEventID == reaction.targetEventID || $0.wrapEventID == reaction.targetEventID
        })
        guard target == nil || target?.peerPublicKey == reaction.peerPublicKey else { return false }

        var values = directMessageReactions ?? []
        if let index = values.firstIndex(where: {
            $0.targetEventID == reaction.targetEventID &&
                $0.senderPublicKey == reaction.senderPublicKey
        }) {
            let current = values[index]
            guard reaction.createdAt > current.createdAt ||
                    (reaction.createdAt == current.createdAt && reaction.rumorEventID > current.rumorEventID) else {
                return false
            }
            values[index] = reaction
        } else {
            guard !values.contains(where: { $0.rumorEventID == reaction.rumorEventID }) else {
                return false
            }
            values.append(reaction)
        }
        values.sort {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.rumorEventID < $1.rumorEventID
        }
        if values.count > maximumCount {
            values.removeFirst(values.count - maximumCount)
        }
        directMessageReactions = values
        return true
    }

    @discardableResult
    mutating func markDirectMessageThreadRead(
        peerPublicKey: String,
        through timestamp: Int? = nil
    ) -> Bool {
        guard let peer = Self.normalizedConversationID(peerPublicKey) else { return false }
        let newestIncoming = (directMessages ?? []).lazy
            .filter { $0.peerPublicKey == peer && $0.isIncoming }
            .map(\.createdAt)
            .max() ?? 0
        return advanceDirectMessageRead(peerPublicKey: peer, through: max(timestamp ?? 0, newestIncoming))
    }

    /// Merges a read position observed on the paired Watch without treating messages the Watch
    /// has not displayed as read. A small future-time clamp tolerates normal Nostr clock skew while
    /// preventing a malformed timestamp from suppressing future unread messages indefinitely.
    @discardableResult
    mutating func mergeCompanionDirectMessageRead(
        peerPublicKey: String,
        through timestamp: Int,
        now: Int = Int(Date().timeIntervalSince1970)
    ) -> Bool {
        return advanceDirectMessageRead(peerPublicKey: peerPublicKey, through: min(timestamp, now + 5 * 60))
    }

    /// Advances to a message already found in the local conversation.
    @discardableResult
    mutating func advanceDirectMessageRead(peerPublicKey: String, through timestamp: Int) -> Bool {
        guard let peer = Self.normalizedConversationID(peerPublicKey),
              timestamp > (directMessageReadAt?[peer] ?? 0) else { return false }
        var states = directMessageReadAt ?? [:]
        states[peer] = timestamp
        directMessageReadAt = states
        return true
    }

    /// Nostr timestamps have one-second precision, so event IDs are not a meaningful tiebreaker
    /// for chat chronology. Preserve observed order for ties, except that a reply
    /// must follow its parent even when relay history arrives in reverse order.
    private static func sortedDirectMessages(
        _ messages: [NostrDirectMessage]
    ) -> [NostrDirectMessage] {
        let chronological = messages.enumerated()
            .sorted { lhs, rhs in
                if lhs.element.createdAt != rhs.element.createdAt {
                    return lhs.element.createdAt < rhs.element.createdAt
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
        guard chronological.contains(where: { $0.replyToEventID != nil }) else { return chronological }
        let indices = Dictionary(chronological.enumerated().map { ($0.element.rumorEventID, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        var visiting: Set<Int> = []
        var emitted: Set<Int> = []
        var result: [NostrDirectMessage] = []
        func append(_ index: Int) {
            guard !emitted.contains(index), visiting.insert(index).inserted else { return }
            let message = chronological[index]
            if let parentID = message.replyToEventID, let parent = indices[parentID],
               chronological[parent].createdAt == message.createdAt,
               chronological[parent].peerPublicKey == message.peerPublicKey {
                append(parent)
            }
            visiting.remove(index)
            if emitted.insert(index).inserted { result.append(message) }
        }
        for index in chronological.indices { append(index) }
        return result
    }

    private static func normalizedConversationID(_ value: String) -> String? {
        if let publicKey = NostrPublicKey.parse(value)?.hexString { return publicKey }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.count == 64, (try? Data(hex: normalized))?.count == 32 else { return nil }
        return normalized
    }
}

private extension Array {
    var nilIfEmpty: Self? { isEmpty ? nil : self }
}

private extension Dictionary {
    var nilIfEmpty: Self? { isEmpty ? nil : self }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

public extension NostrDirectMessage {
    /// An incoming message carrying a Cashu token in its text. The app no longer redeems these,
    /// so the message itself is where the user's funds live until they copy the token out.
    var holdsReceivedCashuToken: Bool {
        isIncoming && CashuTokenText.firstTokenSubstring(in: content) != nil
    }
}
