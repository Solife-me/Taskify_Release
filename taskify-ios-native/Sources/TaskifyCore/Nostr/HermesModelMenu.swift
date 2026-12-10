import Foundation

/// Parses the readable Hermes `/model` and `/sessions` replies used by the inline cards. The shared fixture in `taskify-core/fixtures/hermes-bot-menu-vectors.json`
/// keeps this parser aligned with the PWA parser.
public struct HermesModelProvider: Codable, Equatable, Sendable {
    public var name: String
    public var slug: String
    public var previewModels: [String]
    public var totalModels: Int
    public var isCurrent: Bool

    public init(name: String, slug: String, previewModels: [String], totalModels: Int, isCurrent: Bool) {
        self.name = name
        self.slug = slug
        self.previewModels = previewModels
        self.totalModels = totalModels
        self.isCurrent = isCurrent
    }
}

public struct HermesModelListing: Codable, Equatable, Sendable {
    public var currentModel: String?
    public var currentProviderSlug: String?
    public var providers: [HermesModelProvider]

    public init(currentModel: String?, currentProviderSlug: String?, providers: [HermesModelProvider]) {
        self.currentModel = currentModel
        self.currentProviderSlug = currentProviderSlug
        self.providers = providers
    }
}

public struct HermesProviderCatalog: Codable, Equatable, Sendable {
    public var providerName: String?
    public var providerSlug: String
    public var models: [String]

    public init(providerName: String?, providerSlug: String, models: [String]) {
        self.providerName = providerName
        self.providerSlug = providerSlug
        self.models = models
    }
}

public struct HermesModelSwitchConfirmation: Codable, Equatable, Sendable {
    public var modelId: String
    public var providerName: String?

    public init(modelId: String, providerName: String?) {
        self.modelId = modelId
        self.providerName = providerName
    }
}

public struct HermesSession: Codable, Equatable, Sendable {
    public var title: String
    public var sessionId: String
    public var isCurrent: Bool

    public init(title: String, sessionId: String, isCurrent: Bool) {
        self.title = title
        self.sessionId = sessionId
        self.isCurrent = isCurrent
    }
}

public struct HermesSessionListing: Codable, Equatable, Sendable {
    public var sessions: [HermesSession]

    public init(sessions: [HermesSession]) {
        self.sessions = sessions
    }
}

public enum HermesSessionMenuError: Error {
    case invalidSessionId
}

/// Byte-level substring checks for the guards that run once per incoming chat message. Foundation's
/// case-insensitive `range(of:)` is comparatively slow, and these needles are ASCII by definition.
private enum ASCIIHaystack {
    static let namedSessions = Array("named sessions".utf8)
    static let providerMarker = Array("--provider ".utf8)

    static func contains(
        _ needle: [UInt8],
        in text: String,
        caseInsensitive: Bool = false
    ) -> Bool {
        let haystack = text.utf8
        var start = haystack.startIndex
        while start < haystack.endIndex {
            var index = start
            var matched = 0
            while index < haystack.endIndex, matched < needle.count {
                var byte = haystack[index]
                if caseInsensitive, byte >= 0x41, byte <= 0x5A { byte |= 0x20 }
                guard byte == needle[matched] else { break }
                index = haystack.index(after: index)
                matched += 1
            }
            if matched == needle.count { return true }
            start = haystack.index(after: start)
        }
        return false
    }
}

public enum HermesSessionMenuParser {
    private static let sessionPattern = #"^\d{8}_\d{6}_[0-9A-Fa-f]{8}$"#

    public static func isValidSessionId(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: sessionPattern, options: .regularExpression) != nil
    }

    private static func cleanLabel(_ value: String) -> String {
        value.components(separatedBy: .controlCharacters)
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .prefix(120)
            .description
    }

    private static let headingExpression = try? NSRegularExpression(
        pattern: #"^\s*(?:📋\s*)?\*\*Named Sessions\*\*\s*$"#,
        options: [.caseInsensitive]
    )
    private static let rowExpression = try? NSRegularExpression(
        pattern: #"^\s*\d+[.)]\s+\*\*(.+?)\*\*\s*(\(current\))?\s*[—–-]\s*`([^`\n]+)`(?:\s*[—–-].*)?$"#,
        options: [.caseInsensitive]
    )

    private static func lineMatches(_ expression: NSRegularExpression?, _ line: String) -> Bool {
        guard let expression else { return false }
        return expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    public static func parseListing(_ text: String) -> HermesSessionListing? {
        // Ordinary chat text is the common input, and this runs for every incoming message in a
        // thread projection. The heading is required, so reject in one scan before splitting
        // lines and matching each of them.
        guard ASCIIHaystack.contains(
            ASCIIHaystack.namedSessions,
            in: text,
            caseInsensitive: true
        ) else { return nil }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        guard let headingIndex = lines.firstIndex(where: { lineMatches(headingExpression, $0) }) else {
            return nil
        }

        guard let expression = rowExpression else { return nil }
        var sessions: [HermesSession] = []
        var seen = Set<String>()
        for line in lines.dropFirst(headingIndex + 1) {
            let range = NSRange(line.startIndex..., in: line)
            guard let match = expression.firstMatch(in: line, range: range),
                  let titleRange = Range(match.range(at: 1), in: line),
                  let idRange = Range(match.range(at: 3), in: line) else { continue }
            let title = cleanLabel(String(line[titleRange]))
            let sessionId = String(line[idRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, isValidSessionId(sessionId), seen.insert(sessionId.lowercased()).inserted else {
                continue
            }
            sessions.append(HermesSession(
                title: title,
                sessionId: sessionId,
                isCurrent: match.range(at: 2).location != NSNotFound
            ))
            if sessions.count == 100 { break }
        }
        return sessions.isEmpty ? nil : HermesSessionListing(sessions: sessions)
    }

    public static func resumeCommand(sessionId: String) throws -> String {
        let value = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidSessionId(value) else { throw HermesSessionMenuError.invalidSessionId }
        return "/resume \(value)"
    }
}

public enum HermesModelMenuParser {
    public static let providerPageSize = 10
    public static let modelPageSize = 8

    private static let providerPattern = #"^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$"#
    private static let modelPattern = #"^[A-Za-z0-9][A-Za-z0-9._:/@+~-]{0,199}$"#

    public static func isValidProviderSlug(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: providerPattern, options: .regularExpression) != nil
    }

    public static func isValidModelId(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .range(of: modelPattern, options: .regularExpression) != nil
    }

    private static func normalizedLines(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
    }

    private static func cleanLabel(_ value: String, limit: Int = 120) -> String {
        value.components(separatedBy: .controlCharacters)
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .prefix(limit)
            .description
    }

    private static func codeSpans(in text: String) -> [String] {
        var spans: [String] = []
        var cursor = text.startIndex
        while let open = text[cursor...].firstIndex(of: "`") {
            let contentStart = text.index(after: open)
            guard let close = text[contentStart...].firstIndex(of: "`") else { break }
            let value = String(text[contentStart..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { spans.append(value) }
            cursor = text.index(after: close)
        }
        return spans
    }

    private static func uniqueModels(_ values: [String]) -> [String] {
        var models: [String] = []
        var seen = Set<String>()
        for raw in values {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidModelId(value) else { continue }
            let key = value.lowercased()
            guard seen.insert(key).inserted else { continue }
            models.append(value)
        }
        return models
    }

    private static func providerHeading(
        _ line: String
    ) -> (name: String, slug: String, isCurrent: Bool)? {
        guard let openBold = line.range(of: "**"),
              let closeBold = line[openBold.upperBound...].range(of: "**"),
              let marker = line.range(of: "`--provider "),
              let closeSlug = line[marker.upperBound...].firstIndex(of: "`") else { return nil }
        let name = cleanLabel(String(line[openBold.upperBound..<closeBold.lowerBound]))
        let slug = String(line[marker.upperBound..<closeSlug]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, isValidProviderSlug(slug) else { return nil }
        let tail = String(line[line.index(after: closeSlug)...])
        let current = tail.range(of: "(current)", options: .caseInsensitive) != nil
        guard tail.contains(":") || current else { return nil }
        return (name, slug, current)
    }

    private static let moreLineExpression = try? NSRegularExpression(pattern: #"\(\+\d+\s+more\)"#)
    private static let currentLineExpression = try? NSRegularExpression(
        pattern: #"^\s*Current:\s*`([^`]+)`\s+on\s+([^\s`]+)\s*$"#,
        options: [.anchorsMatchLines]
    )

    public static func parseListing(_ text: String) -> HermesModelListing? {
        // Every provider heading carries a `--provider marker. A model listing without one cannot
        // parse, so ordinary chat text is rejected here instead of being split and scanned line by
        // line. This runs for every incoming message in a thread projection.
        guard ASCIIHaystack.contains(ASCIIHaystack.providerMarker, in: text) else { return nil }
        let lines = normalizedLines(text)
        let headings = lines.enumerated().compactMap { index, line -> (index: Int, name: String, slug: String, isCurrent: Bool)? in
            guard let parsed = providerHeading(line) else { return nil }
            return (index, parsed.name, parsed.slug, parsed.isCurrent)
        }
        guard !headings.isEmpty else { return nil }

        var providers: [HermesModelProvider] = []
        var seen = Set<String>()
        for (offset, heading) in headings.enumerated() {
            var end = headings.dropFirst(offset + 1).first?.index ?? lines.count
            if let usage = lines.indices.first(where: { index in
                index > heading.index && lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("`/model")
            }) {
                end = min(end, usage)
            }
            let block = lines[(heading.index + 1)..<end].joined(separator: "\n")
            let preview = uniqueModels(codeSpans(in: block))
            var hidden = 0
            if let expression = moreLineExpression,
               let match = expression.firstMatch(
                   in: block,
                   range: NSRange(block.startIndex..., in: block)
               ),
               let range = Range(match.range, in: block) {
                hidden = Int(block[range].filter(\.isNumber)) ?? 0
            }
            let key = heading.slug.lowercased()
            guard seen.insert(key).inserted else { continue }
            providers.append(HermesModelProvider(
                name: heading.name,
                slug: heading.slug,
                previewModels: preview,
                totalModels: preview.count + hidden,
                isCurrent: heading.isCurrent
            ))
        }
        guard !providers.isEmpty else { return nil }

        var currentModel: String?
        var currentProviderSlug: String?
        if let expression = currentLineExpression,
           let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let modelRange = Range(match.range(at: 1), in: text),
           let providerRange = Range(match.range(at: 2), in: text) {
            let model = String(text[modelRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let provider = String(text[providerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if isValidModelId(model) { currentModel = model }
            if isValidProviderSlug(provider) { currentProviderSlug = provider }
        }
        if currentProviderSlug == nil {
            currentProviderSlug = providers.first(where: \.isCurrent)?.slug
        }
        return HermesModelListing(
            currentModel: currentModel,
            currentProviderSlug: currentProviderSlug,
            providers: providers
        )
    }

    private static func jsonObjectText(_ text: String) -> String? {
        var candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let fence = candidate.range(of: "```json", options: .caseInsensitive) {
            let contentStart = fence.upperBound
            if let close = candidate[contentStart...].range(of: "```") {
                candidate = String(candidate[contentStart..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        } else if let fence = candidate.range(of: "```") {
            let contentStart = fence.upperBound
            if let close = candidate[contentStart...].range(of: "```") {
                candidate = String(candidate[contentStart..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if candidate.hasPrefix("{"), candidate.hasSuffix("}") { return candidate }
        guard let start = candidate.firstIndex(of: "{"),
              let end = candidate.lastIndex(of: "}"),
              start < end else { return nil }
        return String(candidate[start...end])
    }

    private static func catalogCandidate(_ value: Any) -> (name: String?, slug: String, models: [Any])? {
        guard let row = value as? [String: Any],
              let slug = (row["slug"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              isValidProviderSlug(slug),
              let models = row["models"] as? [Any] else { return nil }
        let name = (row["name"] as? String).map { cleanLabel($0) }.flatMap { $0.isEmpty ? nil : $0 }
        return (name, slug, models)
    }

    public static func parseProviderCatalog(
        _ text: String,
        expectedProviderSlug: String? = nil
    ) -> HermesProviderCatalog? {
        guard let json = jsonObjectText(text),
              let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let expected = expectedProviderSlug?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        var candidate: (name: String?, slug: String, models: [Any])?

        if let provider = (root["provider"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let models = root["models"] as? [Any] {
            guard isValidProviderSlug(provider) else { return nil }
            if !expected.isEmpty, provider.lowercased() != expected { return nil }
            let name = (root["name"] as? String).map { cleanLabel($0) }.flatMap { $0.isEmpty ? nil : $0 }
            candidate = (name, provider, models)
        } else if let rows = root["providers"] as? [Any] {
            let candidates = rows.compactMap(catalogCandidate)
            if expected.isEmpty {
                candidate = candidates.count == 1 ? candidates[0] : nil
            } else {
                candidate = candidates.first { $0.slug.lowercased() == expected }
            }
        }
        guard let candidate else { return nil }
        let models = uniqueModels(candidate.models.compactMap { $0 as? String })
        return HermesProviderCatalog(
            providerName: candidate.name,
            providerSlug: candidate.slug,
            models: models
        )
    }

    public static func parseConfirmation(_ text: String) -> HermesModelSwitchConfirmation? {
        var modelId: String?
        var providerName: String?
        for line in normalizedLines(text) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("model switched to ") {
                let value = String(trimmed.dropFirst("Model switched to ".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "`"))
                if isValidModelId(value) { modelId = value }
            } else if trimmed.lowercased().hasPrefix("provider:") {
                let value = String(trimmed.dropFirst("Provider:".count))
                let cleaned = cleanLabel(value)
                if !cleaned.isEmpty { providerName = cleaned }
            }
        }
        guard let modelId else { return nil }
        return HermesModelSwitchConfirmation(modelId: modelId, providerName: providerName)
    }
}

/// Encrypted rumor tags used to hide Taskify bot-UI commands and correlate their replies.
public struct TaskifyBotUiAction: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        case catalogRequest = "catalog-request"
        case modelSelect = "model-select"
        case sessionResume = "session-resume"
    }

    public var kind: Kind
    public var menuId: String
    public var providerSlug: String
    public var modelId: String?
    public var sessionId: String?

    public init(
        kind: Kind, menuId: String, providerSlug: String = "",
        modelId: String? = nil, sessionId: String? = nil
    ) {
        self.kind = kind
        self.menuId = menuId
        self.providerSlug = providerSlug
        self.modelId = modelId
        self.sessionId = sessionId
    }
}

public enum TaskifyBotUiError: Error {
    case invalidAction
}

public enum TaskifyBotMenuKind: String, Codable, Sendable {
    case model
    case sessions

    public static func from(tags: [[String]]) -> Self? {
        let markers = tags.filter { $0.first == "taskify-bot-menu" }
        guard markers.count == 1, let marker = markers.first,
              marker.count == 3, marker[1] == TaskifyBotUiContract.version else { return nil }
        return Self(rawValue: marker[2])
    }
}

public enum TaskifyBotUiContract {
    public static let tagName = "taskify-bot-ui"
    public static let version = "v1"

    /// `^[A-Za-z0-9_-]{1,64}$` without compiling a regular expression for every message.
    static func isValidMenuID(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 64 else { return false }
        return value.utf8.allSatisfy {
            ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A)
                || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F || $0 == 0x2D
        }
    }

    public static func tag(for action: TaskifyBotUiAction) throws -> [String] {
        guard isValidMenuID(action.menuId) else {
            throw TaskifyBotUiError.invalidAction
        }
        let prefix = [tagName, version, action.kind.rawValue, action.menuId]
        switch action.kind {
        case .catalogRequest:
            guard HermesModelMenuParser.isValidProviderSlug(action.providerSlug) else {
                throw TaskifyBotUiError.invalidAction
            }
            return prefix + [action.providerSlug]
        case .modelSelect:
            guard HermesModelMenuParser.isValidProviderSlug(action.providerSlug),
                  let modelId = action.modelId, HermesModelMenuParser.isValidModelId(modelId) else {
                throw TaskifyBotUiError.invalidAction
            }
            return prefix + [action.providerSlug, modelId]
        case .sessionResume:
            guard let sessionId = action.sessionId, HermesSessionMenuParser.isValidSessionId(sessionId) else {
                throw TaskifyBotUiError.invalidAction
            }
            return prefix + [sessionId]
        }
    }

    public static func action(from tags: [[String]]) -> TaskifyBotUiAction? {
        for tag in tags where tag.count >= 5 && tag[0] == tagName && tag[1] == version {
            guard isValidMenuID(tag[3]),
                  let kind = TaskifyBotUiAction.Kind(rawValue: tag[2]) else { continue }
            if kind == .sessionResume, tag.count == 5, HermesSessionMenuParser.isValidSessionId(tag[4]) {
                return TaskifyBotUiAction(kind: kind, menuId: tag[3], sessionId: tag[4])
            }
            guard HermesModelMenuParser.isValidProviderSlug(tag[4]) else { continue }
            if kind == .catalogRequest, tag.count == 5 {
                return TaskifyBotUiAction(kind: kind, menuId: tag[3], providerSlug: tag[4])
            }
            if kind == .modelSelect, tag.count == 6,
               HermesModelMenuParser.isValidModelId(tag[5]) {
                return TaskifyBotUiAction(kind: kind, menuId: tag[3], providerSlug: tag[4], modelId: tag[5])
            }
        }
        return nil
    }

    public static func catalogRequestPrompt(providerSlug: String) throws -> String {
        let slug = providerSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        guard HermesModelMenuParser.isValidProviderSlug(slug) else {
            throw TaskifyBotUiError.invalidAction
        }
        return """
        List only the models available for provider slug `\(slug)` on this Hermes instance. Include every model ID accepted by `/model <model-id> --provider \(slug)`, without truncating or omitting any. Do not include API keys, credentials, endpoints, filesystem paths, or other secrets. Return only one fenced JSON code block in this exact shape:

        {"provider":"\(slug)","models":["model-id"]}
        """
    }

    public static func modelSwitchCommand(providerSlug: String, modelId: String) throws -> String {
        let slug = providerSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard HermesModelMenuParser.isValidProviderSlug(slug),
              HermesModelMenuParser.isValidModelId(model) else {
            throw TaskifyBotUiError.invalidAction
        }
        return "/model \(model) --provider \(slug)"
    }
}

public struct HermesSelectedModel: Equatable, Sendable {
    public var modelId: String
    public var providerSlug: String
    public var providerName: String?

    public init(modelId: String, providerSlug: String, providerName: String?) {
        self.modelId = modelId
        self.providerSlug = providerSlug
        self.providerName = providerName
    }
}

public struct HermesBotUiFailure: Equatable, Sendable {
    public var action: TaskifyBotUiAction
    public var responseEventId: String
    public var responseContent: String

    public init(action: TaskifyBotUiAction, responseEventId: String, responseContent: String) {
        self.action = action
        self.responseEventId = responseEventId
        self.responseContent = responseContent
    }
}

public struct HermesModelMenuProjection: Equatable, Sendable {
    public var listingEventId: String
    public var menuId: String
    public var listing: HermesModelListing
    public var catalogs: [String: HermesProviderCatalog]
    public var selectedModel: HermesSelectedModel?
    public var bindsActionsToListing: Bool
    public var pendingAction: TaskifyBotUiAction?
    public var failure: HermesBotUiFailure?

    public init(
        listingEventId: String,
        menuId: String,
        listing: HermesModelListing,
        catalogs: [String: HermesProviderCatalog] = [:],
        selectedModel: HermesSelectedModel? = nil,
        bindsActionsToListing: Bool = false,
        pendingAction: TaskifyBotUiAction? = nil,
        failure: HermesBotUiFailure? = nil
    ) {
        self.listingEventId = listingEventId
        self.menuId = menuId
        self.listing = listing
        self.catalogs = catalogs
        self.selectedModel = selectedModel
        self.bindsActionsToListing = bindsActionsToListing
        self.pendingAction = pendingAction
        self.failure = failure
    }
}

public struct HermesBotUiProjection: Equatable, Sendable {
    public var hiddenMessageIDs: Set<String>
    public var menusByListingMessageID: [String: HermesModelMenuProjection]
    public var sessionsByListingMessageID: [String: HermesSessionListing]

    public init(
        hiddenMessageIDs: Set<String> = [],
        menusByListingMessageID: [String: HermesModelMenuProjection] = [:],
        sessionsByListingMessageID: [String: HermesSessionListing] = [:]
    ) {
        self.hiddenMessageIDs = hiddenMessageIDs
        self.menusByListingMessageID = menusByListingMessageID
        self.sessionsByListingMessageID = sessionsByListingMessageID
    }
}

/// Reconstructs Hermes's button menu from encrypted message history. Internal commands carry a
/// typed tag; only the next incoming message that parses as the exact expected response is hidden.
public enum HermesModelPickerProjection {
    public static func project(messages: [NostrDirectMessage], enabled: Bool) -> HermesBotUiProjection {
        guard enabled else { return HermesBotUiProjection() }
        let ordered = messages.enumerated().sorted {
            if $0.element.createdAt != $1.element.createdAt {
                return $0.element.createdAt < $1.element.createdAt
            }
            return $0.offset < $1.offset
        }.map(\.element)
        return project(orderedMessages: ordered, enabled: true)
    }

    /// The same projection for messages already in chronological order (ties in their observed
    /// order), which is what `TaskifySnapshot.directMessageThreads` holds. Skips the sort.
    public static func project(
        orderedMessages ordered: [NostrDirectMessage],
        enabled: Bool
    ) -> HermesBotUiProjection {
        guard enabled else { return HermesBotUiProjection() }

        var hidden = Set<String>()
        var menusByListingMessageID: [String: HermesModelMenuProjection] = [:]
        var sessionsByListingMessageID: [String: HermesSessionListing] = [:]
        var menusByMenuID: [String: HermesModelMenuProjection] = [:]
        for message in ordered where message.isIncoming && message.groupID == nil && message.attachment == nil {
            if message.botControlTags?.contains(where: { $0.first == "taskify-bot-command-permissions" }) == true {
                hidden.insert(message.rumorEventID)
                continue
            }
            if message.botMenuKind != .model,
               let sessions = HermesSessionMenuParser.parseListing(message.content) {
                sessionsByListingMessageID[message.rumorEventID] = sessions
                continue
            }
            guard message.botMenuKind != .sessions,
                  let listing = HermesModelMenuParser.parseListing(message.content) else { continue }
            let menuId = message.rumorEventID
            guard TaskifyBotUiContract.isValidMenuID(menuId) else { continue }
            let menu = HermesModelMenuProjection(
                listingEventId: message.rumorEventID,
                menuId: menuId,
                listing: listing,
                bindsActionsToListing: message.botMenuKind == .model
            )
            menusByListingMessageID[message.rumorEventID] = menu
            menusByMenuID[menuId] = menu
        }
        var pending: TaskifyBotUiAction?
        var boundActions: [String: TaskifyBotUiAction] = [:]
        for message in ordered {
            if !message.isIncoming, let action = message.botUiAction {
                if action.kind == .sessionResume {
                    if message.replyToEventID == action.menuId,
                       let sessionId = action.sessionId,
                       message.content == (try? HermesSessionMenuParser.resumeCommand(sessionId: sessionId)) {
                        hidden.insert(message.rumorEventID)
                    }
                    continue
                }
                hidden.insert(message.rumorEventID)
                guard var menu = menusByMenuID[action.menuId] else { continue }
                menu.pendingAction = action
                menu.failure = nil
                menusByMenuID[action.menuId] = menu
                menusByListingMessageID[menu.listingEventId] = menu
                if menu.bindsActionsToListing {
                    if message.replyToEventID == action.menuId {
                        boundActions[message.rumorEventID] = action
                    }
                } else {
                    pending = action
                }
                continue
            }
            guard message.isIncoming else { continue }
            let bound = message.replyToEventID.flatMap { boundActions.removeValue(forKey: $0) }
            guard let action = bound ?? pending, var menu = menusByMenuID[action.menuId] else { continue }
            if bound == nil { pending = nil }

            if action.kind == .catalogRequest {
                if let catalog = HermesModelMenuParser.parseProviderCatalog(
                    message.content,
                    expectedProviderSlug: action.providerSlug
                ) {
                    hidden.insert(message.rumorEventID)
                    menu.catalogs[catalog.providerSlug.lowercased()] = catalog
                    menu.pendingAction = nil
                    menu.failure = nil
                    menusByMenuID[action.menuId] = menu
                    menusByListingMessageID[menu.listingEventId] = menu
                    continue
                }
            } else if let expectedModel = action.modelId,
                      let confirmation = HermesModelMenuParser.parseConfirmation(message.content),
                      confirmation.modelId.lowercased() == expectedModel.lowercased() {
                hidden.insert(message.rumorEventID)
                let catalog = menu.catalogs[action.providerSlug.lowercased()]
                menu.selectedModel = HermesSelectedModel(
                    modelId: confirmation.modelId,
                    providerSlug: action.providerSlug,
                    providerName: confirmation.providerName ?? catalog?.providerName
                )
                menu.pendingAction = nil
                menu.failure = nil
                menusByMenuID[action.menuId] = menu
                menusByListingMessageID[menu.listingEventId] = menu
                continue
            }

            menu.pendingAction = nil
            menu.failure = HermesBotUiFailure(
                action: action,
                responseEventId: message.rumorEventID,
                responseContent: message.content
            )
            menusByMenuID[action.menuId] = menu
            menusByListingMessageID[menu.listingEventId] = menu
        }

        return HermesBotUiProjection(
            hiddenMessageIDs: hidden,
            menusByListingMessageID: menusByListingMessageID,
            sessionsByListingMessageID: sessionsByListingMessageID
        )
    }
}
