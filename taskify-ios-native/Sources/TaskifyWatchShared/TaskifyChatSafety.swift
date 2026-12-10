import Foundation

/// A small, deterministic on-device filter for abusive language and explicit solicitation.
/// Word matching avoids hiding ordinary words that happen to contain a blocked term.
public enum TaskifyChatSafety {
    public static let hiddenMessage = "Message hidden by the chat safety filter."

    private static let blockedWords: Set<String> = [
        "asshole", "cunt", "fuck", "fucker", "fucking", "motherfucker",
        "faggot", "kike", "nigger", "spic", "tranny",
    ]
    private static let blockedPhrases = [
        ["kill", "yourself"], ["send", "me", "nudes"], ["send", "nudes"],
        ["send", "nude", "pictures"],
    ]

    public static func isObjectionable(_ text: String) -> Bool {
        let normalized = text.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
        let words = normalized.unicodeScalars
            .filter { $0.properties.generalCategory != .format }
            .split { !CharacterSet.alphanumerics.contains($0) }
            .map { String(String.UnicodeScalarView($0)) }
        guard !words.contains(where: blockedWords.contains) else { return true }
        return blockedPhrases.contains { phrase in
            words.indices.contains { words[$0...].starts(with: phrase) }
        }
    }

    public static func visibleText(_ text: String) -> String {
        isObjectionable(text) ? hiddenMessage : text
    }
}
