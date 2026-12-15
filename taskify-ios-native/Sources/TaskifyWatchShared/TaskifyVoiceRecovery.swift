import Foundation

/// Shared conservative recovery for every Apple client. Titles are review
/// suggestions only: spoken timing stays in the title and no date, reminder,
/// or destination is inferred without the model.
public enum TaskifyVoiceRecovery {
    public static func taskTitles(from text: String) -> [String] {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return [] }
        guard input.range(
            of: #"\b(scratch that|never mind|nevermind|cancel that|forget (it|that))\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) == nil else { return [] }

        let request = #"(?i)\b(?:and\s+)?(?:then\s+)?(?:(?:i|we)\s+(?:also\s+)?(?:need|have)\s+to|remind me to)\s+"#
        let passive = #"(?i)\b((?:needs?\s+)?to\s+be\s+[\p{L}']+(?:\s+(?:up|away|out|off|down|inside|outside|in place))?)\b"#
        let lines = input
            .replacingOccurrences(of: request, with: "\n>", options: .regularExpression)
            .replacingOccurrences(of: passive, with: "$1\n", options: .regularExpression)
            .components(separatedBy: .newlines)

        var seen: Set<String> = []
        var titles: [String] = []
        for line in lines {
            var title = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if title.hasPrefix(">") {
                title.removeFirst()
            } else if title.range(of: passive, options: [.regularExpression, .caseInsensitive]) != nil {
                // The passive split starts a new line at each chore verb phrase.
                title = title.replacingOccurrences(
                    of: #"(?i)^.*\bstart (?:talking|recording)\s+|^(?:and |then )+"#,
                    with: "", options: .regularExpression
                )
            } else {
                continue
            }
            title = title.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?:;"))
            guard !title.isEmpty, title.count <= 300, seen.insert(title.lowercased()).inserted else { continue }
            titles.append(title)
        }
        return titles
    }
}
