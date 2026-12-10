import Foundation

/// Uses NIP-56 report categories and NIP-01 identifiers in a private support draft.
/// A private message rumor is not published as a public kind 1984 event.
public struct PrivateChatReport: Sendable {
    public static let supportEmail = "support@solife.me"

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

    public init(senderPublicKey: String, rumorID: String?, reason: Reason, details: String) {
        let key = NostrPublicKey.parse(senderPublicKey)?.hexString ?? "Unavailable"
        var lines = ["Reason: \(reason.title) (\(reason.rawValue))", "Reported Nostr public key: \(key)"]
        if let rumorID, rumorID.utf8.count == 64,
           rumorID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) {
            lines.append("Private message ID: \(rumorID)")
        }
        let note = String(details.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000))
        if !note.isEmpty {
            lines += ["", note]
        }
        body = lines.joined(separator: "\n")
    }

    public var emailURL: URL? {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = Self.supportEmail
        parts.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: body)]
        // Some mail clients decode "+" as space in query values.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url
    }
}
