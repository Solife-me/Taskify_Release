import Foundation
import Testing
@testable import TaskifyCore

@Suite("BotCommands")
struct BotCommandsTests {
    private let identity: NostrIdentity

    init() throws {
        // Deterministic test key (mirrors the fixture-key style in AccountBackupTests).
        identity = try NostrIdentity(privateKey: Data(hex: String(repeating: "01", count: 32)))
    }

    private func commandsEvent(
        _ commands: [(name: String, description: String)],
        kind: Int = BotCommandsContract.eventKind,
        dTag: String = BotCommandsContract.eventDTag,
        author: NostrIdentity? = nil,
        createdAt: Int = 1_700_000_000
    ) throws -> NostrEvent {
        try NostrEvent.signed(
            privateKey: (author ?? identity).privateKey,
            createdAt: createdAt,
            kind: kind,
            tags: [
                ["d", dTag],
                ["alt", "Taskify bot commands (\(commands.count))"],
                ["client", "test"],
            ] + commands.map { ["command", $0.name, $0.description] },
            content: ""
        )
    }

    private func decode(_ event: NostrEvent, author: NostrIdentity? = nil) -> [BotCommand]? {
        BotCommandsContract.decode(event: event, publicKey: (author ?? identity).publicKeyHex)
    }

    // MARK: - Strict recognition

    @Test("decode accepts a valid signed commands event")
    func decodeAcceptsValidEvent() throws {
        let event = try commandsEvent([
            ("start", "Begin setup"),
            ("today_tasks", "List today's tasks"),
        ])
        let commands = try #require(decode(event))
        #expect(commands.map(\.name) == ["start", "today_tasks"])
        #expect(commands.map(\.description) == ["Begin setup", "List today's tasks"])
    }

    @Test("decode rejects the wrong kind, d-tag, author, or signature")
    func decodeRejectsNonCommandEvents() throws {
        // Wrong kind: the Chat-Friends contacts list kind must never register.
        let wrongKind = try commandsEvent([("start", "Begin setup")], kind: 30_000)
        #expect(decode(wrongKind) == nil)

        // Wrong d-tag: generic 30078 app data (e.g. taskify-app-backup) must never register.
        let wrongDTag = try commandsEvent([("start", "Begin setup")], dTag: "taskify-app-backup")
        #expect(decode(wrongDTag) == nil)

        // Wrong author: a list signed by someone else for this peer.
        let otherIdentity = try NostrIdentity(privateKey: Data(hex: String(repeating: "02", count: 32)))
        let foreignAuthor = try commandsEvent([("start", "Begin setup")], author: otherIdentity)
        #expect(decode(foreignAuthor) == nil)

        // Tampered: a valid event whose signature no longer matches its content.
        let valid = try commandsEvent([("start", "Begin setup")])
        let tampered = NostrEvent(
            id: valid.id,
            publicKey: valid.publicKey,
            createdAt: valid.createdAt,
            kind: valid.kind,
            tags: valid.tags + [["command", "extra", "injected"]],
            content: valid.content,
            signature: valid.signature
        )
        #expect(decode(tampered) == nil)
    }

    @Test("decode rejects the right kind and d-tag with no valid commands")
    func decodeRejectsEmptyCommandList() throws {
        let event = try commandsEvent([])
        #expect(decode(event) == nil)

        let onlyInvalid = try commandsEvent([("Bad Name!", "x"), ("/slash", "y")])
        #expect(decode(onlyInvalid) == nil)
    }

    // MARK: - Parser caps

    @Test("parser enforces name charset, description cap, dedupe, and count cap")
    func parserEnforcesCaps() throws {
        var many: [(String, String)] = []
        for index in 0..<150 {
            many.append(("cmd_\(index)", "Description \(index)"))
        }
        let event = try commandsEvent(many)
        let commands = try #require(decode(event))
        #expect(commands.count == BotCommandsContract.maxCommandCount)

        let mixed = try commandsEvent([
            ("good_one", "fine"),
            ("UPPER", "normalized to lowercase"),
            ("has space", "rejected"),
            ("toolongname\(String(repeating: "a", count: 40))", "rejected"),
            ("good_one", "duplicate dropped"),
            ("desc", String(repeating: "x", count: 250)),
            ("multiline", "line one\nline two"),
        ])
        let parsed = try #require(decode(mixed))
        #expect(parsed.map(\.name) == ["good_one", "upper", "desc", "multiline"])
        #expect(parsed[0].description == "fine")
        #expect(parsed[2].description.count == BotCommandsContract.maxDescriptionLength)
        #expect(parsed[3].description == "line one line two")
    }

    // MARK: - Builder round-trip

    @Test("builder round-trips through decode")
    func builderRoundTrips() throws {
        let commands = [
            BotCommand(name: "Start", description: "Begin setup"),
            BotCommand(name: "start", description: "duplicate dropped"),
            BotCommand(name: "help", description: "Show what I can do"),
            BotCommand(name: "queue", description: "Queue a prompt", requiresArguments: true),
        ]
        let event = try BotCommandsContract.event(
            commands: commands,
            identity: identity,
            createdAt: 1_700_000_000
        )
        #expect(event.kind == BotCommandsContract.eventKind)
        #expect(event.content == "")
        #expect(event.firstTagValue(named: "d") == BotCommandsContract.eventDTag)

        let decoded = try #require(decode(event))
        #expect(decoded.map(\.name) == ["start", "help", "queue"])
        #expect(decoded.map(\.description) == ["Begin setup", "Show what I can do", "Queue a prompt"])
        #expect(decoded.map(\.requiresArguments) == [nil, nil, true])
    }

    @Test("builder throws when no valid commands remain")
    func builderThrowsOnEmpty() throws {
        #expect(throws: (any Error).self) {
            _ = try BotCommandsContract.event(
                commands: [BotCommand(name: "bad name", description: "x")],
                identity: identity,
                createdAt: 1
            )
        }
    }

    // MARK: - Relay fetching

    @Test("finder selects the newest verified catalog returned by a one-shot fetch")
    func finderUsesInjectableFetchAndChoosesNewest() async throws {
        let older = try commandsEvent([("old", "Older")], createdAt: 1_700_000_000)
        let newer = try commandsEvent([("new", "Newer"), ("queue", "Queue")], createdAt: 1_700_000_100)
        let fetcher = BotCommandRecordingFetcher(events: [older, newer])
        let catalog = await BotCommandFinder.catalog(
            publicKey: identity.publicKeyHex,
            relayURLs: [fetcher.relayURL],
            timeout: .milliseconds(200),
            fetcher: fetcher
        )
        #expect(catalog?.commands.map(\.name) == ["new", "queue"])
        let requested = await fetcher.requestedFilter
        #expect(requested?.kinds == [BotCommandsContract.eventKind])
        #expect(requested?.authors == [identity.publicKeyHex])
        #expect(requested?.dTags == [BotCommandsContract.eventDTag])
    }

    @Test("an account-scoped bot catalog connection can answer NIP-42")
    func finderConnectionCarriesAccountIdentity() async throws {
        let connection = NostrRelayConnection(
            relayURL: "wss://auth-required.example",
            automaticallyAuthenticate: true,
            authenticationIdentity: identity
        )
        let resolved = await connection.authenticationIdentityForChallenge()
        #expect(resolved?.publicKeyHex == identity.publicKeyHex)
    }

    @Test("receipt resolves when its request is in the same ingested batch")
    func permissionReceiptResolvesWithRequestInSameBatch() throws {
        let bot = try NostrIdentity(privateKey: Data(repeating: 5, count: 32)).publicKeyHex
        let account = try NostrIdentity(privateKey: Data(repeating: 6, count: 32)).publicKeyHex
        let request = try NIP17Rumor(publicKey: account, createdAt: 100, kind: 14,
            tags: [["p", bot]], content: "/command_permissions")
        let response = try NIP17Rumor(publicKey: bot, createdAt: 101, kind: 14,
            tags: [
                ["p", account], ["e", request.id],
                ["taskify-bot-command-permissions", "v1", "response"], ["role", "owner"],
                ["command", "status"],
            ], content: "permissions")
        let requestMessage = try #require(NostrDirectMessage(decrypted: NIP17DecryptedRumor(
            wrapEventID: "request-wrap", rumor: request), identityPublicKey: account))
        let responseMessage = try #require(NostrDirectMessage(decrypted: NIP17DecryptedRumor(
            wrapEventID: "response-wrap", rumor: response), identityPublicKey: account))
        var snapshot = TaskifySnapshot.empty
        _ = snapshot.ingestDirectMessages([requestMessage, responseMessage])
        var inbox = BotCommandPermissionReceiptInbox()
        let retained = inbox.retain(responseMessage)
        #expect(retained)
        let resolutions = inbox.resolve(snapshot: snapshot, identityPublicKey: account)
        #expect(resolutions.count == 1)
        #expect(resolutions.first?.botPublicKey == bot)
        #expect(resolutions.first?.receipt.commands == ["status"])
        #expect(inbox.pendingCount == 0)
    }

    @Test("unsolicited permission data is not accepted without its request")
    func unsolicitedPermissionReceiptRejected() throws {
        let bot = try NostrIdentity(privateKey: Data(repeating: 9, count: 32)).publicKeyHex
        let account = try NostrIdentity(privateKey: Data(repeating: 10, count: 32)).publicKeyHex
        let response = try NIP17Rumor(publicKey: bot, createdAt: 120, kind: 14,
            tags: [
                ["p", account], ["e", String(repeating: "a", count: 64)],
                ["taskify-bot-command-permissions", "v1", "response"], ["role", "owner"],
                ["command", "status"],
            ], content: "permissions")
        let responseMessage = try #require(NostrDirectMessage(decrypted: NIP17DecryptedRumor(
            wrapEventID: "response-wrap-3", rumor: response), identityPublicKey: account))
        var inbox = BotCommandPermissionReceiptInbox()
        let retained = inbox.retain(responseMessage)
        #expect(retained)
        #expect(inbox.resolve(snapshot: .empty, identityPublicKey: account).isEmpty)
        #expect(inbox.pendingCount == 1)
    }

    @Test("receipt waits when it arrives before its request")
    func permissionReceiptWaitsForRequest() throws {
        let bot = try NostrIdentity(privateKey: Data(repeating: 7, count: 32)).publicKeyHex
        let account = try NostrIdentity(privateKey: Data(repeating: 8, count: 32)).publicKeyHex
        let request = try NIP17Rumor(publicKey: account, createdAt: 110, kind: 14,
            tags: [["p", bot]], content: "/command_permissions")
        let response = try NIP17Rumor(publicKey: bot, createdAt: 111, kind: 14,
            tags: [
                ["p", account], ["e", request.id],
                ["taskify-bot-command-permissions", "v1", "response"], ["role", "family"],
                ["command", "sessions"],
            ], content: "permissions")
        let requestMessage = try #require(NostrDirectMessage(decrypted: NIP17DecryptedRumor(
            wrapEventID: "request-wrap-2", rumor: request), identityPublicKey: account))
        let responseMessage = try #require(NostrDirectMessage(decrypted: NIP17DecryptedRumor(
            wrapEventID: "response-wrap-2", rumor: response), identityPublicKey: account))
        var snapshot = TaskifySnapshot.empty
        var inbox = BotCommandPermissionReceiptInbox()
        let retained = inbox.retain(responseMessage)
        #expect(retained)
        #expect(inbox.resolve(snapshot: snapshot, identityPublicKey: account).isEmpty)
        _ = snapshot.ingestDirectMessage(requestMessage)
        let resolutions = inbox.resolve(snapshot: snapshot, identityPublicKey: account)
        #expect(resolutions.map(\.receipt.commands) == [["sessions"]])
        #expect(inbox.pendingCount == 0)
    }

    // MARK: - Cache

    @Test("published grants populate a clean cache and newer catalogs revoke access")
    func publishedGrantLifecycle() throws {
        let family = try NostrIdentity(privateKey: Data(repeating: 4, count: 32))
        let other = try NostrIdentity(privateKey: Data(repeating: 5, count: 32))
        let bot = identity.publicKeyHex
        let now = Int(Date().timeIntervalSince1970)
        let commands = [
            BotCommand(name: "role", description: "Manage", roles: [.owner]),
            BotCommand(name: "status", description: "Status", roles: [.owner, .family]),
        ]
        let ciphertext = try NIP44V2.encrypt(
            Data(#"{"role":"family","mask":"01","voice":"wss://voice.example/v1"}"#.utf8),
            privateKey: identity.privateKey, publicKey: family.publicKey
        )
        func event(grants: [String], at createdAt: Int) throws -> NostrEvent {
            try NostrEvent.signed(
                privateKey: identity.privateKey, createdAt: createdAt, kind: 30078,
                tags: [["d", "taskify-bot-commands"], ["command", "role", "Manage", "role:owner"],
                       ["command", "status", "Status", "role:owner", "role:family"],
                       ["taskify-bot-command-grants", "v1"] + grants], content: ""
            )
        }
        let suite = "PublishedBotCommands-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cache = BotCommandsCache(defaults: defaults)
        let original = try event(grants: [ciphertext], at: now)
        let expired = try event(grants: [ciphertext], at: now - 3601)
        let usable = BotCommandCatalog(event: original, commands: commands, identity: family)
        #expect(usable.voiceEndpoint == "wss://voice.example/v1")
        #expect(BotCommandCatalog(event: original, commands: commands, identity: other).voiceEndpoint == nil)
        cache.save(BotCommandCatalog(event: expired, commands: commands, identity: family), for: bot)
        #expect(cache.authorizedCommands(for: bot, identityPublicKey: family.publicKeyHex) == [])
        cache.save(usable, for: bot)
        cache.save(BotCommandCatalog(event: original, commands: commands, identity: other), for: bot)
        #expect(cache.authorizedCommands(for: bot, identityPublicKey: family.publicKeyHex) == [commands[1]])
        #expect(cache.authorizedCommands(for: bot, identityPublicKey: other.publicKeyHex) == [])
        let revoked = try event(grants: [], at: now + 1)
        cache.save(BotCommandCatalog(event: revoked, commands: commands, identity: family), for: bot)
        cache.save(usable, for: bot)
        #expect(cache.authorizedCommands(for: bot, identityPublicKey: family.publicKeyHex) == [])
    }

    @Test("role tags and authenticated receipts filter the picker without changing its shape")
    func roleFilteredCommands() throws {
        let bot = try NostrIdentity(privateKey: Data(repeating: 3, count: 32)).publicKeyHex
        let account = try NostrIdentity(privateKey: Data(repeating: 4, count: 32)).publicKeyHex
        let request = try NIP17Rumor(publicKey: account, createdAt: 100, kind: 14,
            tags: [["p", bot]], content: "/command_permissions")
        let response = try NIP17Rumor(publicKey: bot, createdAt: 101, kind: 14,
            tags: [
                ["p", account], ["e", request.id],
                ["taskify-bot-command-permissions", "v1", "response"], ["role", "family"],
                ["command", "status"], ["command", "sessions"],
            ], content: "permission receipt")
        let requestMessage = try #require(NostrDirectMessage(decrypted: NIP17DecryptedRumor(
            wrapEventID: "request-wrap", rumor: request), identityPublicKey: account))
        let message = try #require(NostrDirectMessage(decrypted: NIP17DecryptedRumor(
            wrapEventID: "wrap", rumor: response), identityPublicKey: account))
        let receipt = try #require(BotCommandPermissionContract.receipt(
            message: message, bot: bot, requestID: request.id, request: requestMessage))
        #expect(receipt.role == .family)
        #expect(receipt.commands == ["status", "sessions"])

        let suite = "RoleFilter-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cache = BotCommandsCache(defaults: defaults)
        cache.save([
            BotCommand(name: "role", description: "Owner", roles: [.owner]),
            BotCommand(name: "status", description: "Status", roles: [.owner, .family]),
            BotCommand(name: "sessions", description: "Sessions", roles: [.owner, .family]),
        ], for: bot)
        #expect(cache.authorizedCommands(for: bot, identityPublicKey: account)?.isEmpty == true)
        cache.savePermission(receipt, for: bot, identityPublicKey: account)
        #expect(cache.authorizedCommands(for: bot, identityPublicKey: account)?.map(\.name) == ["status", "sessions"])
        #expect(cache.authorizedCommands(for: bot, identityPublicKey: String(repeating: "f", count: 64))?.isEmpty == true)
    }

    @Test("opening a chat revalidates persisted commands without clearing the offline list")
    func visibleChatRefreshesPersistedCommands() throws {
        let suiteName = "BotCommandsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let original = [BotCommand(name: "start", description: "Begin setup")]
        BotCommandsCache(defaults: defaults).save(original, for: identity.publicKeyHex)

        let reopenedCache = BotCommandsCache(defaults: defaults)
        #expect(!reopenedCache.shouldRefresh(publicKey: identity.publicKeyHex))
        #expect(reopenedCache.shouldRefresh(publicKey: identity.publicKeyHex, force: true))
        #expect(reopenedCache.commands(for: identity.publicKeyHex) == original)

        let updated = [BotCommand(name: "help", description: "Show commands")]
        reopenedCache.save(updated, for: identity.publicKeyHex)
        #expect(BotCommandsCache(defaults: defaults).commands(for: identity.publicKeyHex) == updated)
    }

    @Test("cache persists commands per peer and keys are case-insensitive")
    func cachePersistsCommands() throws {
        let suiteName = "BotCommandsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let cache = BotCommandsCache(defaults: defaults)

        #expect(cache.shouldRefresh(publicKey: identity.publicKeyHex))
        #expect(cache.commands(for: identity.publicKeyHex) == nil)

        let commands = [BotCommand(name: "start", description: "Begin setup")]
        cache.save(commands, for: identity.publicKeyHex)
        #expect(cache.commands(for: identity.publicKeyHex) == commands)
        // Upper-case lookup hits the same entry.
        #expect(cache.commands(for: identity.publicKeyHex.uppercased()) == commands)
        #expect(!cache.shouldRefresh(publicKey: identity.publicKeyHex))
        // A fresh cache over the same defaults re-reads the persisted entry.
        #expect(BotCommandsCache(defaults: defaults).commands(for: identity.publicKeyHex) == commands)
    }
}

private actor BotCommandRecordingFetcher: NostrOneShotFetching {
    let relayURL = "wss://bot-catalog.example"
    private let events: [NostrEvent]
    private(set) var requestedFilter: NostrRelayFilter?

    init(events: [NostrEvent]) {
        self.events = events
    }

    func fetchOnce(filter: NostrRelayFilter, relayURLs: [String], timeout: TimeInterval) async -> [NostrEvent] {
        requestedFilter = filter
        return events
    }
}
