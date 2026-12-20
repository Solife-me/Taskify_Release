import Foundation

/// One command advertised by a bot in its NIP-51 commands list.
/// Contract: docs/reference/bot-command-lists.md (mirrors taskify-pwa/src/lib/botCommands.ts).
public enum BotCommandRole: String, Codable, CaseIterable, Sendable {
    case owner, family, friend
}

public struct BotCommand: Codable, Equatable, Sendable, Identifiable {
    public var id: String { name }
    public let name: String
    public let description: String
    public let requiresArguments: Bool?
    public let roles: [BotCommandRole]?

    public init(name: String, description: String, requiresArguments: Bool? = nil,
                roles: [BotCommandRole]? = nil) {
        self.name = name
        self.description = description
        self.requiresArguments = requiresArguments
        self.roles = roles?.isEmpty == true ? nil : roles
    }
}

/// NIP-51 bot commands list: parameterized replaceable kind 30078 with the
/// exact d-tag "taskify-bot-commands". The presence of this list is the
/// signal that the peer is a bot; the client shows a Telegram-style "/"
/// command menu in the composer.
public enum BotCommandsContract {
    public static let eventKind = 30_078
    public static let eventDTag = "taskify-bot-commands"
    public static let maxCommandCount = 100
    public static let maxDescriptionLength = 100

    private static let allowedNameCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_"
    )

    private static func isNameValid(_ raw: String) -> Bool {
        let name = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...32).contains(name.count) &&
            name.unicodeScalars.allSatisfy { allowedNameCharacters.contains($0) }
    }

    private static func normalizeDescription(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strict recognition: the event is a bot commands list only when it is
    /// kind 30078, signed by the peer, with the exact d-tag and at least one
    /// valid `command` tag. Any other NIP-51 list (Chat-Friends, app backups,
    /// future d-tags) is ignored — returns nil.
    public static func decode(event: NostrEvent, publicKey: String) -> [BotCommand]? {
        guard event.kind == eventKind,
              event.publicKey.lowercased() == publicKey.lowercased(),
              event.firstTagValue(named: "d") == eventDTag,
              event.verify(),
              let commands = parseCommands(from: event) else { return nil }
        return commands
    }

    /// Parses `command` tags after the kind/d-tag checks have passed.
    /// Same caps as the PWA parser: name charset, single-line description
    /// capped at 100 chars, dedupe by name (first wins), max 100 commands.
    public static func parseCommands(from event: NostrEvent) -> [BotCommand]? {
        var commands: [BotCommand] = []
        var seen = Set<String>()
        for tag in event.tags {
            guard tag.count >= 2, tag[0] == "command", isNameValid(tag[1]) else { continue }
            let name = tag[1].lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if seen.contains(name) { continue }
            seen.insert(name)
            let description = tag.count > 2
                ? String(normalizeDescription(tag[2]).prefix(maxDescriptionLength))
                : ""
            let roles = BotCommandRole.allCases.filter { role in
                tag.contains("role:\(role.rawValue)")
            }
            commands.append(BotCommand(
                name: name, description: description,
                requiresArguments: tag.count > 3 && tag[3] == "requires-arguments" ? true : nil,
                roles: roles.isEmpty ? nil : roles
            ))
            if commands.count >= maxCommandCount { break }
        }
        return commands.isEmpty ? nil : commands
    }

    /// Builds a signed kind-30078 commands event (parity with the PWA/CLI
    /// publishers; used by tests and any future in-app publisher). Applies
    /// the same normalization the readers apply.
    public static func event(
        commands: [BotCommand],
        identity: NostrIdentity,
        createdAt: Int
    ) throws -> NostrEvent {
        var seen = Set<String>()
        var commandTags: [[String]] = []
        for command in commands.prefix(maxCommandCount) {
            guard isNameValid(command.name) else { continue }
            let name = command.name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            guard seen.insert(name).inserted else { continue }
            var tag = [
                "command",
                name,
                String(normalizeDescription(command.description).prefix(maxDescriptionLength))
            ]
            if command.requiresArguments == true { tag.append("requires-arguments") }
            tag.append(contentsOf: (command.roles ?? []).map { "role:\($0.rawValue)" })
            commandTags.append(tag)
        }
        guard !commandTags.isEmpty else {
            throw NostrEventError.invalidEvent
        }
        return try NostrEvent.signed(
            privateKey: identity.privateKey,
            createdAt: createdAt,
            kind: eventKind,
            tags: [["d", eventDTag]] + commandTags,
            content: ""
        )
    }
}

/// Authenticated role permissions for one bot command catalog.
public struct BotCommandPermissionReceipt: Codable, Equatable, Sendable {
    public let role: BotCommandRole
    public let commands: Set<String>
    public let messageID: String
    public let receivedAt: Date
}

/// A receipt can be delivered in the same shared-inbox batch as, or before, the outgoing
/// request it answers. Retain it until one snapshot contains both halves of the handshake.
public struct BotCommandPermissionReceiptInbox: Sendable {
    public struct Resolution: Equatable, Sendable {
        public let botPublicKey: String
        public let receipt: BotCommandPermissionReceipt
    }

    private var pending: [String: NostrDirectMessage] = [:]

    public init() {}

    public var pendingCount: Int { pending.count }

    /// Returns true when the message is a receipt worth retaining.
    @discardableResult
    public mutating func retain(_ message: NostrDirectMessage) -> Bool {
        guard let requestID = message.replyToEventID,
              message.isIncoming,
              message.groupID == nil,
              message.botControlTags?.filter({
                  $0.first == BotCommandPermissionContract.marker[0]
              }) == [BotCommandPermissionContract.marker] else { return false }
        pending[requestID] = message
        if pending.count > 128, let oldest = pending.keys.first {
            pending.removeValue(forKey: oldest)
        }
        return true
    }

    /// Resolve retained receipts after a batch has been ingested. A receipt and its request in
    /// one relay batch are therefore validated together, and an early receipt is resolved as
    /// soon as the request arrives in a later batch.
    public mutating func resolve(
        snapshot: TaskifySnapshot,
        identityPublicKey: String
    ) -> [Resolution] {
        var resolved: [Resolution] = []
        var resolvedRequestIDs: [String] = []
        for (requestID, message) in pending {
            guard let receipt = BotCommandPermissionContract.receiptValidated(
                message: message,
                bot: message.senderPublicKey,
                requestID: requestID,
                messages: snapshot.directMessageHistory
            ) else { continue }
            resolved.append(Resolution(botPublicKey: message.senderPublicKey, receipt: receipt))
            resolvedRequestIDs.append(requestID)
        }
        for requestID in resolvedRequestIDs {
            pending.removeValue(forKey: requestID)
        }
        return resolved
    }
}

public enum BotCommandPermissionContract {
    public static let requestMarker = ["taskify-bot-command-permissions", "v1", "request"]
    public static let marker = ["taskify-bot-command-permissions", "v1", "response"]

    public static func tags(role: BotCommandRole, commands: [String]) -> [[String]] {
        [marker, ["role", role.rawValue]] + commands.map { ["command", $0] }
    }

    public static func receipt(
        message: NostrDirectMessage,
        bot: String,
        requestID: String,
        request: NostrDirectMessage? = nil
    ) -> BotCommandPermissionReceipt? {
        receiptValidated(
            message: message,
            bot: bot,
            requestID: requestID,
            messages: request.map { [$0] } ?? []
        )
    }

    /// Validates both halves of the handshake against one snapshot. Shared-inbox ingestion is
    /// batched, so a receipt can be accepted after its request was added to the same in-memory
    /// snapshot even though the pre-batch snapshot did not contain it yet.
    public static func receiptValidated(
        message: NostrDirectMessage,
        bot: String,
        requestID: String,
        messages: [NostrDirectMessage]
    ) -> BotCommandPermissionReceipt? {
        guard let request = messages.first(where: { $0.rumorEventID == requestID }),
              !request.isIncoming,
              request.content.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                == "/command_permissions",
              let tags = message.botControlTags,
              message.isIncoming, message.senderPublicKey == bot, message.groupID == nil,
              message.replyToEventID == requestID,
              tags.filter({ $0.first == marker[0] }) == [marker],
              let roleTag = tags.first(where: { $0.count == 2 && $0[0] == "role" }),
              let role = BotCommandRole(rawValue: roleTag[1]) else { return nil }
        let names = Set(tags.compactMap { tag -> String? in
            tag.count == 2 && tag[0] == "command" ? tag[1] : nil
        })
        return BotCommandPermissionReceipt(role: role, commands: names,
                                           messageID: message.rumorEventID, receivedAt: Date())
    }
}

/// A verified catalog and the commands it grants to the account reading it.
public struct BotCommandCatalog: Sendable {
    static let grantTag = "taskify-bot-command-grants"
    static let grantLifetime: TimeInterval = 60 * 60

    public let commands: [BotCommand]
    let eventID: String
    let createdAt: Int
    let identityPublicKey: String?
    let grantedNames: Set<String>?
    public let voiceEndpoint: String?
    public var voiceExpiry: Date { Date(timeIntervalSince1970: Double(createdAt) + Self.grantLifetime) }

    init(event: NostrEvent, commands: [BotCommand], identity: NostrIdentity?) {
        self.commands = commands
        eventID = event.id
        createdAt = event.createdAt
        identityPublicKey = identity?.publicKeyHex
        let grantTags = event.tags.filter { $0.first == Self.grantTag }
        let grant = Self.grantedNames(
            tags: grantTags, commands: commands, bot: event.publicKey, identity: identity
        )
        grantedNames = grantTags.isEmpty ? nil : grant.names
        voiceEndpoint = event.createdAt <= Int(Date().timeIntervalSince1970) + 60 ? grant.endpoint : nil
    }

    private struct Grant: Decodable {
        let voice: String?
        let role: BotCommandRole
        let mask: String
    }

    private static func grantedNames(
        tags: [[String]], commands: [BotCommand], bot: String, identity: NostrIdentity?
    ) -> (names: Set<String>, endpoint: String?) {
        guard tags.count == 1, tags[0].dropFirst().first == "v1", let identity,
              let peer = NostrPublicKey.parse(bot),
              let key = try? NIP44V2.conversationKey(privateKey: identity.privateKey, publicKey: peer)
        else { return ([], nil) }
        for payload in tags[0].dropFirst(2) where payload.utf8.count <= 512 {
            guard let data = try? NIP44V2.decrypt(payload, conversationKey: key),
                  let grant = try? JSONDecoder().decode(Grant.self, from: data),
                  grant.mask.utf8.count == commands.count,
                  grant.mask.utf8.allSatisfy({ $0 == 48 || $0 == 49 })
            else { continue }
            let names = Set(zip(commands, grant.mask).compactMap { command, bit in
                bit == "1" && command.roles?.contains(grant.role) == true ? command.name : nil
            })
            guard grant.role != .friend, let voice = grant.voice, voice.utf8.count <= 96,
                  voice.range(of: #"^wss://[a-z0-9.-]+(:[0-9]{1,5})?/v1$"#, options: .regularExpression) != nil,
                  URL(string: voice)?.host != nil else { return (names, nil) }
            return (names, voice)
        }
        return ([], nil)
    }
}

/// Fetches a peer's bot commands from its relays. Modeled on
/// `NostrContactFinder.profiles`: one connection per relay in a task group,
/// collecting until EOSE/timeout; the newest event by `createdAt` wins.
public enum BotCommandFinder {
    public static func catalog(
        publicKey: String,
        relayURLs: [String],
        identity: NostrIdentity? = nil,
        timeout: Duration = .seconds(3),
        fetcher: any NostrOneShotFetching = NostrFreshConnectionFetcher()
    ) async -> BotCommandCatalog? {
        let relays = TaskifyRelayURL.normalizedList(relayURLs)
        guard let parsedKey = NostrPublicKey.parse(publicKey)?.hexString, !relays.isEmpty else {
            return nil
        }
        let filter = NostrRelayFilter(
            kinds: [BotCommandsContract.eventKind],
            authors: [parsedKey],
            dTags: [BotCommandsContract.eventDTag],
            limit: 5
        )
        let events = await fetchFromRelays(
            filter: filter,
            relayURLs: relays,
            identity: identity,
            timeout: timeout,
            fetcher: fetcher
        )
        let newestFirst = events.sorted {
            $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
        }
        for event in newestFirst {
            if let commands = BotCommandsContract.decode(event: event, publicKey: parsedKey) {
                return BotCommandCatalog(event: event, commands: commands, identity: identity)
            }
        }
        return nil
    }

    /// The shared one-shot fetcher deliberately stays anonymous: it serves public metadata and
    /// must not reuse a process-wide account key across account switches. Bot catalogs are
    /// different because Solife's relays require NIP-42 for this replaceable event. Use an
    /// account-scoped connection here, and keep the generic fetcher for injectable tests.
    private static func fetchFromRelays(
        filter: NostrRelayFilter,
        relayURLs: [String],
        identity: NostrIdentity?,
        timeout: Duration,
        fetcher: any NostrOneShotFetching
    ) async -> [NostrEvent] {
        guard identity != nil else {
            return await fetcher.fetchOnce(
                filter: filter,
                relayURLs: relayURLs,
                timeout: timeout.seconds
            )
        }
        return await withTaskGroup(of: [NostrEvent].self) { group in
            for relayURL in relayURLs {
                group.addTask {
                    await fetchAuthenticatedEvents(
                        filter: filter,
                        relayURL: relayURL,
                        identity: identity,
                        timeout: timeout
                    )
                }
            }
            var events: [NostrEvent] = []
            for await batch in group { events.append(contentsOf: batch) }
            return events
        }
    }

    private static func fetchAuthenticatedEvents(
        filter: NostrRelayFilter,
        relayURL: String,
        identity: NostrIdentity?,
        timeout: Duration
    ) async -> [NostrEvent] {
        guard let identity else { return [] }
        let connection = NostrRelayConnection(
            relayURL: relayURL,
            automaticallyAuthenticate: true,
            authenticationIdentity: identity
        )
        let id = "taskify-bot-commands-\(UUID().uuidString)"
        let stream = connection.messages()
        do {
            try await connection.connect()
            try await connection.request(id: id, filter: filter)
        } catch {
            await connection.disconnect()
            return []
        }
        let events = await collect(stream: stream, subscriptionID: id, timeout: timeout)
        try? await connection.closeSubscription(id: id)
        await connection.disconnect()
        return events
    }

    private static func collect(
        stream: AsyncStream<NostrRelayMessage>,
        subscriptionID: String,
        timeout: Duration
    ) async -> [NostrEvent] {
        await withTaskGroup(of: [NostrEvent].self) { group in
            group.addTask {
                var matches: [NostrEvent] = []
                for await message in stream {
                    guard !Task.isCancelled else { return matches }
                    switch message {
                    case .event(let id, let event) where id == subscriptionID:
                        matches.append(event)
                    case .endOfStoredEvents(let id) where id == subscriptionID:
                        return matches
                    case .closed(let id, _) where id == subscriptionID:
                        return matches
                    case .disconnected:
                        return matches
                    default:
                        continue
                    }
                }
                return matches
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return []
            }
            let first = await group.next() ?? []
            group.cancelAll()
            return first
        }
    }
}

/// Persisted cache of parsed commands per peer so the "/" menu is available
/// instantly at startup, with refreshes reconciling in the background.
/// Stored in UserDefaults. Published grants are scoped to the account that
/// decrypted them and the event that advertised them. Used from the main actor only.
public struct BotCommandsCache {
    private struct Entry: Codable {
        let commands: [BotCommand]
        let fetchedAt: Date
        var eventID: String? = nil
        var publishedAt: Int? = nil
        var publishedGrants: [String: Set<String>]? = nil
    }

    public static let refreshInterval: TimeInterval = 24 * 60 * 60
    private let storageKey: String
    private let permissionStorageKey: String
    private let defaults: UserDefaults

    public init(storageKey: String = "taskify_bot_commands_cache_v1", defaults: UserDefaults = .standard) {
        self.storageKey = storageKey
        self.permissionStorageKey = storageKey + "_permissions_v1"
        self.defaults = defaults
    }

    public func commands(for publicKey: String) -> [BotCommand]? {
        entries()[publicKey.lowercased()]?.commands
    }

    /// Visible chats revalidate even a fresh persisted entry; passive lookups use the TTL.
    public func shouldRefresh(publicKey: String, force: Bool = false) -> Bool {
        if force { return true }
        guard let entry = entries()[publicKey.lowercased()] else { return true }
        return Date().timeIntervalSince(entry.fetchedAt) > Self.refreshInterval
    }

    public func save(_ commands: [BotCommand], for publicKey: String) {
        var all = entries()
        all[publicKey.lowercased()] = Entry(commands: commands, fetchedAt: Date())
        persist(all)
    }

    @discardableResult public func save(_ catalog: BotCommandCatalog, for publicKey: String) -> Bool {
        let key = publicKey.lowercased()
        var all = entries()
        let previous = all[key]
        if let publishedAt = previous?.publishedAt, let eventID = previous?.eventID,
           (catalog.createdAt < publishedAt ||
            (catalog.createdAt == publishedAt && catalog.eventID > eventID)) {
            return false
        }
        var grants: [String: Set<String>]?
        if let grantedNames = catalog.grantedNames {
            grants = previous?.eventID == catalog.eventID ? previous?.publishedGrants ?? [:] : [:]
            if let identityPublicKey = catalog.identityPublicKey {
                grants?[identityPublicKey] = grantedNames
            }
        }
        all[key] = Entry(commands: catalog.commands, fetchedAt: Date(), eventID: catalog.eventID,
                         publishedAt: catalog.createdAt, publishedGrants: grants)
        persist(all)
        return true
    }

    private func persist(_ all: [String: Entry]) {
        guard let data = try? JSONEncoder().encode(all) else { return }
        defaults.set(data, forKey: storageKey)
    }

    /// Use the current published grant, with a legacy receipt for older catalogs.
    public func authorizedCommands(for publicKey: String, identityPublicKey: String) -> [BotCommand]? {
        guard let entry = entries()[publicKey.lowercased()] else { return nil }
        let commands = entry.commands
        if let grants = entry.publishedGrants {
            guard let publishedAt = entry.publishedAt,
                  Date().timeIntervalSince1970 - Double(publishedAt) < BotCommandCatalog.grantLifetime,
                  let allowed = grants[identityPublicKey.lowercased()] else { return [] }
            return commands.filter { allowed.contains($0.name) }
        }
        let receipt = permissionReceipt(for: publicKey, identityPublicKey: identityPublicKey)
        if commands.contains(where: { !($0.roles ?? []).isEmpty }) {
            guard let receipt else { return [] }
            return commands.filter { receipt.commands.contains($0.name) }
        }
        return commands
    }

    public func permissionReceipt(for publicKey: String, identityPublicKey: String)
        -> BotCommandPermissionReceipt? {
        allPermissions()[permissionKey(publicKey, identityPublicKey)]
    }

    public func savePermission(_ receipt: BotCommandPermissionReceipt, for publicKey: String,
                               identityPublicKey: String) {
        var all = allPermissions()
        all[permissionKey(publicKey, identityPublicKey)] = receipt
        guard let data = try? JSONEncoder().encode(all) else { return }
        defaults.set(data, forKey: permissionStorageKey)
    }

    private func permissionKey(_ publicKey: String, _ identity: String) -> String {
        publicKey.lowercased() + ":" + identity.lowercased()
    }

    private func allPermissions() -> [String: BotCommandPermissionReceipt] {
        guard let data = defaults.data(forKey: permissionStorageKey),
              let decoded = try? JSONDecoder().decode([String: BotCommandPermissionReceipt].self, from: data)
        else { return [:] }
        return decoded
    }

    private func entries() -> [String: Entry] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return [:]
        }
        return decoded
    }
}
