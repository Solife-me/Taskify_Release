import Foundation

public enum BlossomStorageRetention: String, Codable, Sendable {
    case protected
    case standard
}

public struct BlossomStorageBlob: Identifiable, Decodable, Equatable, Sendable {
    public var url: String
    public var sha256: String
    public var size: Int64
    public var type: String?
    public var uploaded: Int64
    public var lastAccessed: Int64
    public var standardInactivitySeconds: Int64?
    public var tier: BlossomStorageRetention
    public var protectedUntil: Int64?

    public var id: String { sha256 }
}

public struct BlossomStorageInventoryPage: Decodable, Equatable, Sendable {
    public var blobs: [BlossomStorageBlob]
    public var nextCursor: String?
}

public struct BlossomRenewalWindow: Sendable {
    private static let day: Int64 = 86_400

    public struct Reminder: Codable, Equatable, Sendable {
        public let fireAt: Int64
        public let coversThrough: Int64
    }

    public let seconds: Int64

    public init(advertisedSeconds: Int64?) {
        // Older storage servers don't advertise their 30-day renewal window.
        let advertised = advertisedSeconds ?? 0
        seconds = advertised > 0 ? advertised : 30 * Self.day
    }

    public func eligibleFiles(in files: [BlossomStorageBlob], now: Int64) -> [BlossomStorageBlob] {
        files.compactMap { file -> (BlossomStorageBlob, Int64)? in
            guard file.tier == .protected, let expiry = file.protectedUntil, expiry > now,
                  expiry <= adding(seconds, to: now) else { return nil }
            return (file, expiry)
        }
        .sorted { $0.1 < $1.1 }
        .map(\.0)
    }

    public func reminders(
        expiries: [Int64], now: Int64, after previous: Reminder?, limit: Int = 3
    ) -> [Reminder] {
        // Give users a week to act where possible, and leave half of very short windows open.
        let lead = min(7 * Self.day, seconds / 2)
        var coverage = max(now, previous?.coversThrough ?? now)
        var lastFire = previous?.fireAt
        var reminders: [Reminder] = []
        for expiry in expiries.sorted() where expiry > coverage {
            guard reminders.count < limit else { break }
            var fireAt = max(now, expiry - lead)
            if let lastFire {
                let preferredSpacing = adding(60 * Self.day, to: lastFire)
                if preferredSpacing <= expiry - min(Self.day, lead) {
                    fireAt = max(fireAt, preferredSpacing)
                }
            }
            coverage = adding(seconds, to: fireAt)
            reminders.append(Reminder(fireAt: fireAt, coversThrough: coverage))
            lastFire = fireAt
        }
        return reminders
    }

    private func adding(_ interval: Int64, to timestamp: Int64) -> Int64 {
        let (result, overflow) = timestamp.addingReportingOverflow(interval)
        return overflow ? .max : result
    }
}

public enum BlossomStorageReferenceSource: String, Sendable {
    case task
    case event
    case chat
}

public struct BlossomStorageLocalReference: Identifiable, Equatable, Sendable {
    public var sha256: String
    public var url: String
    public var referenceID: String
    public var referenceLabel: String
    public var source: BlossomStorageReferenceSource
    public var boardID: String
    public var filename: String
    public var mimeType: String
    public var document: TaskDocument?
    public var chatAttachment: NostrDirectMessageAttachment?

    public var id: String { "\(referenceID)::\(url)" }
}

public enum BlossomStorageInventoryMatcher {
    public static func sha256(fromAttachmentURL value: String?) -> String? {
        guard let value,
              let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        let name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        let hash = name.split(separator: ".", maxSplits: 1).first.map(String.init)?.lowercased()
        guard let hash, hash.count == 64, hash.allSatisfy(\.isHexDigit) else { return nil }
        return hash
    }

    public static func references(in snapshot: TaskifySnapshot) -> [BlossomStorageLocalReference] {
        var references: [BlossomStorageLocalReference] = []

        for task in snapshot.tasks {
            for (index, document) in (task.documents ?? []).enumerated() {
                guard let remoteURL = document.remoteURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let sha256 = sha256(fromAttachmentURL: remoteURL) else { continue }
                references.append(BlossomStorageLocalReference(
                    sha256: sha256,
                    url: remoteURL,
                    referenceID: task.id,
                    referenceLabel: task.title.isEmpty ? "Untitled task" : task.title,
                    source: .task,
                    boardID: document.encryptionBoardID ?? task.boardID,
                    filename: document.name.isEmpty ? "Attachment \(index + 1)" : document.name,
                    mimeType: document.mimeType,
                    document: document,
                    chatAttachment: nil
                ))
            }

            for (index, imageURL) in (task.images ?? []).enumerated() {
                guard let sha256 = sha256(fromAttachmentURL: imageURL) else { continue }
                references.append(BlossomStorageLocalReference(
                    sha256: sha256,
                    url: imageURL,
                    referenceID: task.id,
                    referenceLabel: task.title.isEmpty ? "Untitled task" : task.title,
                    source: .task,
                    boardID: task.boardID,
                    filename: (task.images ?? []).count == 1 ? "Image" : "Image \(index + 1)",
                    mimeType: "image/*",
                    document: nil,
                    chatAttachment: nil
                ))
            }
        }

        for event in snapshot.taskifyEvents ?? [] {
            let label = event.title.isEmpty ? "Untitled event" : event.title
            let boardID = event.boardID ?? snapshot.selectedBoardID
            for (index, document) in (event.documents ?? []).enumerated() {
                guard let remoteURL = document.remoteURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let sha256 = sha256(fromAttachmentURL: remoteURL) else { continue }
                references.append(BlossomStorageLocalReference(
                    sha256: sha256,
                    url: remoteURL,
                    referenceID: event.id,
                    referenceLabel: label,
                    source: .event,
                    boardID: document.encryptionBoardID ?? boardID,
                    filename: document.name.isEmpty ? "Event attachment \(index + 1)" : document.name,
                    mimeType: document.mimeType,
                    document: document,
                    chatAttachment: nil
                ))
            }
            guard let imageURL = event.imageURL,
                  let sha256 = sha256(fromAttachmentURL: imageURL) else { continue }
            references.append(BlossomStorageLocalReference(
                sha256: sha256,
                url: imageURL,
                referenceID: event.id,
                referenceLabel: label,
                source: .event,
                boardID: boardID,
                filename: "Event image",
                mimeType: "image/*",
                document: nil,
                chatAttachment: nil
            ))
        }

        for message in snapshot.directMessages ?? [] {
            guard let attachment = message.attachment,
                  let sha256 = attachment.sha256 ?? sha256(fromAttachmentURL: attachment.url) else { continue }
            references.append(BlossomStorageLocalReference(
                sha256: sha256.lowercased(),
                url: attachment.url,
                referenceID: message.id,
                referenceLabel: "Chat attachment",
                source: .chat,
                boardID: "",
                filename: attachment.displayName,
                mimeType: attachment.mimeType,
                document: nil,
                chatAttachment: attachment
            ))
        }

        var seen = Set<String>()
        return references.filter { seen.insert($0.id).inserted }
    }

    public static func matches(
        blob: BlossomStorageBlob,
        serverURL: URL,
        references: [BlossomStorageLocalReference]
    ) -> [BlossomStorageLocalReference] {
        let hash = blob.sha256.lowercased()
        return references.filter {
            $0.sha256 == hash && attachmentBelongsToServer($0.url, serverURL: serverURL)
        }
    }

    private static func attachmentBelongsToServer(_ attachmentURL: String, serverURL: URL) -> Bool {
        guard let attachment = URL(string: attachmentURL),
              let attachmentHost = attachment.host?.lowercased(),
              let serverHost = serverURL.host?.lowercased(),
              attachmentHost == serverHost else { return false }
        let serverPath = serverURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !serverPath.isEmpty else { return true }
        let attachmentPath = attachment.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return attachmentPath == serverPath || attachmentPath.hasPrefix(serverPath + "/")
    }

}
