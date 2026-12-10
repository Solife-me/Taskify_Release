import Foundation

/// Recognizes legacy bearer tokens so chat can preserve them and suppress sensitive previews.
public enum CashuTokenText {
    private static let tokenTextExpression = try! NSRegularExpression(
        pattern: #"cashu[A-Za-z0-9_+/=-]{10,}"#,
        options: [.caseInsensitive]
    )

    /// Finds a Cashu token embedded in free text, matching the PWA's `extractFirstCashuTokenFromText`
    /// fallback for tokens sent as plain chat text rather than through the formal NUT-18
    /// payment-request/response flow.
    public static func firstTokenSubstring(in text: String) -> String? {
        guard text.range(of: "cashu", options: .caseInsensitive) != nil else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = tokenTextExpression.firstMatch(in: text, range: range),
              let matchRange = Range(match.range, in: text) else { return nil }
        var candidate = String(text[matchRange])
        while let last = candidate.last, ".,!?;:'\"”’)]}>".contains(last) {
            candidate.removeLast()
        }
        return candidate.isEmpty ? nil : candidate
    }

    /// Identifies structured legacy payments without decoding or reconstructing bearer tokens.
    public static func isStructuredPaymentPayload(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              let mint = dictionary["mint"] as? String,
              !mint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let proofs = dictionary["proofs"] as? [[String: Any]],
              !proofs.isEmpty else {
            return false
        }
        return true
    }
}
