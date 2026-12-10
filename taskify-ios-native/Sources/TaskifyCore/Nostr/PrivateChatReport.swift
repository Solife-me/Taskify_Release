import Foundation

/// Report details for the operator that serves an encrypted message or attachment.
public struct PrivateChatReport: Sendable {
    public enum Reason: String, CaseIterable, Identifiable, Sendable {
        case spam, profanity, nudity, malware, illegal, impersonation, other

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .spam: "Spam or scam"
            case .profanity: "Hate speech or abusive language"
            case .nudity: "Explicit sexual content"
            case .malware: "Malicious file or link"
            case .illegal: "Potentially illegal content"
            case .impersonation: "Impersonation"
            case .other: "Other safety concern"
            }
        }
    }

    public let subject = "Taskify chat safety report"
    public let body: String

    public init(senderPublicKey: String, wrapID: String?, reason: Reason, details: String) {
        let key = NostrPublicKey.parse(senderPublicKey)?.hexString ?? "Unavailable"
        var lines = ["Reason: \(reason.title) (\(reason.rawValue))", "Reported Nostr public key: \(key)"]
        if let wrapID, Self.isEventID(wrapID) {
            lines.append("Encrypted event ID: \(wrapID)")
        }
        let note = String(details.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000))
        if !note.isEmpty {
            lines += ["", note]
        }
        body = lines.joined(separator: "\n")
    }

    public static func isEventID(_ value: String) -> Bool {
        value.utf8.count == 64
            && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public func emailURL(to contact: URL) -> URL? {
        guard var parts = URLComponents(url: contact, resolvingAgainstBaseURL: false),
              parts.scheme == "mailto", !parts.path.isEmpty, !parts.path.contains(","),
              !parts.path.contains(";"), !parts.path.contains("?"),
              !parts.path.contains(where: \.isNewline) else { return nil }
        parts.fragment = nil
        parts.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: body)]
        // Some mail clients decode "+" as space in query values.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }
}


public struct ChatReportRelay: Identifiable, Sendable {
    public let id: String
    public let publicKey: String?
    public let contact: URL?

    public static func discover(at relay: String) async -> Self? {
        guard var origin = URLComponents(string: relay), origin.scheme == "wss",
              origin.host != nil, origin.user == nil, origin.password == nil,
              origin.query == nil, origin.fragment == nil else { return nil }
        origin.scheme = "https"
        guard let url = origin.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 7)
        request.setValue("application/nostr+json", forHTTPHeaderField: "Accept")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request, delegate: ChatReportTransport()),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= 64 * 1024 else { return nil }
        return decode(data, relay: relay)
    }

    public static func decode(_ data: Data, relay: String) -> Self? {
        guard let info = try? JSONDecoder().decode(Information.self, from: data) else { return nil }
        let publicKey = info.pubkey.flatMap { NostrPublicKey.parse($0)?.hexString }
        let contact = info.contact.flatMap(safeContact)
        guard publicKey != nil || contact != nil else { return nil }
        return .init(id: relay, publicKey: publicKey, contact: contact)
    }

    private static func safeContact(_ value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.contains(":") ? trimmed : "mailto:" + trimmed
        guard let parts = URLComponents(string: raw), parts.user == nil, parts.password == nil else { return nil }
        switch parts.scheme {
        case "mailto" where parts.path.contains("@"): return parts.url
        case "https" where parts.host != nil: return parts.url
        default: return nil
        }
    }

    private struct Information: Decodable {
        let pubkey: String?
        let contact: String?
    }
}

public struct ChatReportBlob: Sendable {
    public let endpoint: URL
    public let hash: String

    public init?(attachment: NostrDirectMessageAttachment) {
        guard let url = URL(string: attachment.url),
              var origin = URLComponents(url: url, resolvingAgainstBaseURL: false),
              origin.scheme == "https", origin.host != nil,
              origin.user == nil, origin.password == nil else { return nil }
        let hash = url.deletingPathExtension().lastPathComponent.lowercased()
        guard PrivateChatReport.isEventID(hash), attachment.sha256 == nil || attachment.sha256 == hash else { return nil }
        origin.path = "/report"
        origin.query = nil
        origin.fragment = nil
        guard let endpoint = origin.url else { return nil }
        self.endpoint = endpoint
        self.hash = hash
    }

    public func request(reason: PrivateChatReport.Reason, details: String, identity: NostrIdentity) throws -> URLRequest {
        let event = try NostrEvent.signed(
            privateKey: identity.privateKey,
            createdAt: Int(Date().timeIntervalSince1970),
            kind: 1984,
            tags: [["x", hash, reason.rawValue]],
            content: String(details.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000))
        )
        var request = URLRequest(url: endpoint, timeoutInterval: 12)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(event)
        return request
    }

    public func send(reason: PrivateChatReport.Reason, details: String, identity: NostrIdentity) async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let request = try request(reason: reason, details: details, identity: identity)
        let (_, response) = try await session.data(for: request, delegate: ChatReportTransport())
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw ReportError.rejected(http.statusCode)
        }
    }

    private enum ReportError: LocalizedError {
        case rejected(Int)
        var errorDescription: String? {
            switch self {
            case let .rejected(status): return "The media server did not accept the report (HTTP \(status))."
            }
        }
    }
}

private final class ChatReportTransport: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
