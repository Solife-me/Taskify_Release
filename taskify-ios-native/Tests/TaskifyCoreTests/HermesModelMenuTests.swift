import Foundation
import XCTest
@testable import TaskifyCore

final class HermesModelMenuTests: XCTestCase {
    private struct VectorFile: Decodable {
        let modelListings: [ModelListingVector]
        let providerCatalogs: [ProviderCatalogVector]
        let confirmations: [ConfirmationVector]
        let invalidModelListings: [String]
        let invalidProviderCatalogs: [String]
        let sessionListings: [SessionListingVector]
        let invalidSessionListings: [String]
    }

    private struct ModelListingVector: Decodable {
        let name: String
        let text: String
        let expected: HermesModelListing
    }

    private struct ProviderCatalogVector: Decodable {
        let name: String
        let text: String
        let expectedProviderSlug: String
        let expected: HermesProviderCatalog
    }

    private struct ConfirmationVector: Decodable {
        let name: String
        let text: String
        let expected: HermesModelSwitchConfirmation
    }

    private struct SessionListingVector: Decodable {
        let name: String
        let text: String
        let expected: HermesSessionListing
    }

    private static let fixtureURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("taskify-core/fixtures/hermes-bot-menu-vectors.json")

    private func fixture() throws -> VectorFile {
        try JSONDecoder().decode(VectorFile.self, from: Data(contentsOf: Self.fixtureURL))
    }

    func testModelListingsMatchSharedVectors() throws {
        for vector in try fixture().modelListings {
            XCTAssertEqual(HermesModelMenuParser.parseListing(vector.text), vector.expected, vector.name)
        }
    }

    func testProviderCatalogsMatchSharedVectors() throws {
        for vector in try fixture().providerCatalogs {
            XCTAssertEqual(
                HermesModelMenuParser.parseProviderCatalog(vector.text, expectedProviderSlug: vector.expectedProviderSlug),
                vector.expected,
                vector.name
            )
        }
    }

    func testConfirmationsMatchSharedVectors() throws {
        for vector in try fixture().confirmations {
            XCTAssertEqual(HermesModelMenuParser.parseConfirmation(vector.text), vector.expected, vector.name)
        }
    }

    func testSessionListingsMatchSharedVectors() throws {
        for vector in try fixture().sessionListings {
            XCTAssertEqual(HermesSessionMenuParser.parseListing(vector.text), vector.expected, vector.name)
        }
    }

    func testInvalidShapesAreIgnored() throws {
        let file = try fixture()
        for text in file.invalidModelListings {
            XCTAssertNil(HermesModelMenuParser.parseListing(text))
        }
        for text in file.invalidProviderCatalogs {
            XCTAssertNil(HermesModelMenuParser.parseProviderCatalog(text, expectedProviderSlug: "custom:local"))
        }
        for text in file.invalidSessionListings {
            XCTAssertNil(HermesSessionMenuParser.parseListing(text))
        }
        XCTAssertNil(HermesModelMenuParser.parseConfirmation("Model not changed."))
    }

    func testSessionResumeCommandsUseValidatedIdentifiers() throws {
        XCTAssertTrue(HermesSessionMenuParser.isValidSessionId("20261109_020143_82e5b835"))
        XCTAssertFalse(HermesSessionMenuParser.isValidSessionId("20261109_020143_82e5b835\n/help"))
        XCTAssertEqual(
            try HermesSessionMenuParser.resumeCommand(sessionId: "20261109_013330_790ece03"),
            "/resume 20261109_013330_790ece03"
        )
        XCTAssertThrowsError(try HermesSessionMenuParser.resumeCommand(sessionId: "bad session"))
    }

    func testIdentifiersAndPageSizesMatchPWA() {
        XCTAssertEqual(HermesModelMenuParser.providerPageSize, 10)
        XCTAssertEqual(HermesModelMenuParser.modelPageSize, 8)
        XCTAssertTrue(HermesModelMenuParser.isValidProviderSlug("custom:local"))
        XCTAssertFalse(HermesModelMenuParser.isValidProviderSlug("bad provider"))
        XCTAssertTrue(HermesModelMenuParser.isValidModelId("openai/gpt-6-astra"))
        XCTAssertFalse(HermesModelMenuParser.isValidModelId("model with spaces"))
    }
}

extension HermesModelMenuTests {
    func testCommandApprovalUsesTheLatestPromptAndBindsTheDecision() throws {
        let warning = """
        ⚠️ **Hermes wants to run a command that needs your OK**

        Reply `/approve` to run it once, or `/deny` to cancel.
        If you don't answer within 10 minutes it will NOT run.

        Why it was flagged: Write to protected agent-instruction file(s): SOUL.md.
        ```
        <write to SOUL.md>
        ```
        """
        let earlier = message(id: String(repeating: "d", count: 64), content: warning, incoming: true, createdAt: 1)
        let latest = message(id: Self.menuID, content: warning, incoming: true, createdAt: 2)
        let approval = try XCTUnwrap(HermesCommandApproval.latest(in: [earlier, latest], botPublicKey: Self.peer))
        XCTAssertEqual(approval.messageID, latest.id)
        XCTAssertEqual(approval.expiresAt, Date(timeIntervalSince1970: 602))
        XCTAssertEqual(approval.actionTag(for: .approve), ["taskify-bot-ui", "v1", "command-approval", latest.id, "approve"])
        XCTAssertEqual(approval.actionTag(for: .deny), ["taskify-bot-ui", "v1", "command-approval", latest.id, "deny"])
        XCTAssertNil(HermesCommandApproval.latest(in: [latest], botPublicKey: "untrusted"))

        var nativeWithSession = latest
        nativeWithSession.content = warning.replacingOccurrences(of: "Why it was flagged:",
            with: "Session approval is available. Reply `/approve session` to allow it for this session.\nWhy it was flagged:")
        let sessionCard = try XCTUnwrap(HermesCommandApproval.latest(in: [nativeWithSession], botPublicKey: Self.peer))
        XCTAssertEqual(sessionCard.decisions, [.approve, .session, .deny])
        XCTAssertEqual(sessionCard.command(for: .session), "/approve session")
        XCTAssertEqual(sessionCard.actionTag(for: .session).last, "session")

        let family = message(id: String(repeating: "f", count: 64), content: """
            🔔 **Hermes family approval 00ab**

            Reply `/approve 00ab` to run it once, or `/deny 00ab` to cancel.
            Buttons expire after 15 minutes.
            """, incoming: true, createdAt: 3)
        let cards = HermesCommandApproval.pending(in: [nativeWithSession, family], botPublicKey: Self.peer)
        let familyCard = try XCTUnwrap(cards[family.id])
        XCTAssertEqual(cards.count, 2)
        XCTAssertEqual(familyCard.decisions, [.approve, .deny])
        XCTAssertEqual(familyCard.command(for: .approve), "/approve 00ab")
        XCTAssertEqual(familyCard.actionTag(for: .deny),
            ["taskify-bot-ui", "v1", "command-approval", family.id, "deny", "00ab"])
        let plainFamilyDecision = message(id: "typed decision", content: "/approve 00ab",
            incoming: false, createdAt: 4)
        XCTAssertEqual(Set(HermesCommandApproval.pending(in: [nativeWithSession, family, plainFamilyDecision],
            botPublicKey: Self.peer).keys), [nativeWithSession.id])

        for (window, seconds) in [("5 minutes", 300.0), ("90 seconds", 90), ("1 hour", 3_600)] {
            var configured = latest
            configured.content = warning.replacingOccurrences(of: "10 minutes", with: window)
            XCTAssertEqual(HermesCommandApproval.latest(in: [configured], botPublicKey: Self.peer)?.expiresAt,
                           Date(timeIntervalSince1970: 2 + seconds))
        }

        let quote = message(id: "quote", content: "Here is the warning:\n\(warning)", incoming: true, createdAt: 3)
        XCTAssertNil(HermesCommandApproval.latest(in: [quote], botPublicKey: Self.peer))

        var decision = message(id: "decision", content: "/deny", incoming: false, createdAt: 3)
        decision.replyToEventID = earlier.id
        XCTAssertEqual(HermesCommandApproval.latest(in: [earlier, latest, decision], botPublicKey: Self.peer), approval)
        decision.replyToEventID = latest.id
        decision.deliveryState = .queued
        XCTAssertNil(HermesCommandApproval.latest(in: [earlier, latest, decision], botPublicKey: Self.peer))
        decision.deliveryState = .failed
        XCTAssertEqual(HermesCommandApproval.latest(in: [earlier, latest, decision], botPublicKey: Self.peer), approval)
        decision.deliveryState = .sent
        decision.replyToEventID = nil
        XCTAssertNil(HermesCommandApproval.latest(in: [earlier, latest, decision], botPublicKey: Self.peer))
    }

    private static let listingText = """
    Current: `deepseek-v4.1-flash:cloud` on custom:local

    **local** `--provider custom:local` (current):
      `lfm3-audio:latest`, `deepseek-v4.1-flash:cloud` (+11 more)

    **Nous Portal** `--provider nous`:
      `anthropic/claude-opus-5.5`, `anthropic/claude-sonnet-5.5` (+67 more)
    """

    private static let menuID = String(repeating: "c", count: 64)
    private static let peer = String(repeating: "b", count: 64)

    private func message(
        id: String,
        content: String,
        incoming: Bool,
        createdAt: Int,
        action: TaskifyBotUiAction? = nil
    ) -> NostrDirectMessage {
        NostrDirectMessage(
            rumorEventID: id,
            wrapEventID: id,
            peerPublicKey: Self.peer,
            senderPublicKey: incoming ? Self.peer : String(repeating: "a", count: 64),
            content: content,
            createdAt: createdAt,
            isIncoming: incoming,
            botUiAction: action
        )
    }

    func testProjectionHidesCatalogTrafficAndReconstructsCatalog() throws {
        let listing = message(id: Self.menuID, content: Self.listingText, incoming: true, createdAt: 1)
        let action = TaskifyBotUiAction(kind: .catalogRequest, menuId: Self.menuID, providerSlug: "custom:local")
        let request = message(
            id: String(repeating: "d", count: 64),
            content: try TaskifyBotUiContract.catalogRequestPrompt(providerSlug: "custom:local"),
            incoming: false,
            createdAt: 2,
            action: action
        )
        let response = message(
            id: String(repeating: "e", count: 64),
            content: #"{"provider":"custom:local","models":["lfm3-audio:latest","deepseek-v4.1-flash:cloud"]}"#,
            incoming: true,
            createdAt: 3
        )

        let projection = HermesModelPickerProjection.project(
            messages: [listing, request, response],
            enabled: true
        )
        XCTAssertTrue(projection.hiddenMessageIDs.contains(request.id))
        XCTAssertTrue(projection.hiddenMessageIDs.contains(response.id))
        XCTAssertEqual(
            projection.menusByListingMessageID[listing.id]?.catalogs["custom:local"]?.models,
            ["lfm3-audio:latest", "deepseek-v4.1-flash:cloud"]
        )
        XCTAssertNil(projection.menusByListingMessageID[listing.id]?.pendingAction)
    }

    func testOrderedProjectionMatchesTheSortedProjection() throws {
        let listing = message(id: Self.menuID, content: Self.listingText, incoming: true, createdAt: 1)
        let action = TaskifyBotUiAction(kind: .catalogRequest, menuId: Self.menuID, providerSlug: "custom:local")
        let request = message(
            id: String(repeating: "d", count: 64),
            content: try TaskifyBotUiContract.catalogRequestPrompt(providerSlug: "custom:local"),
            incoming: false,
            createdAt: 2,
            action: action
        )
        let response = message(
            id: String(repeating: "e", count: 64),
            content: #"{"provider":"custom:local","models":["lfm3-audio:latest"]}"#,
            incoming: true,
            createdAt: 3
        )
        let plain = message(id: String(repeating: "f", count: 64), content: "Hello there", incoming: true, createdAt: 4)
        let shuffled = [response, plain, listing, request]
        let ordered = shuffled.enumerated().sorted {
            if $0.element.createdAt != $1.element.createdAt {
                return $0.element.createdAt < $1.element.createdAt
            }
            return $0.offset < $1.offset
        }.map(\.element)

        XCTAssertEqual(
            HermesModelPickerProjection.project(messages: shuffled, enabled: true),
            HermesModelPickerProjection.project(orderedMessages: ordered, enabled: true)
        )
    }

    func testOrdinaryMessagesRejectListingsWithoutParsingLines() {
        // An incoming message without either listing marker returns nil from both parsers; the
        // early guards keep a thread projection from splitting and regex-scanning every line.
        let text = "A long ordinary chat message.\nIt has several lines, none of which is a menu."
        XCTAssertNil(HermesModelMenuParser.parseListing(text))
        XCTAssertNil(HermesSessionMenuParser.parseListing(text))
    }

    func testProjectionReconstructsCompletedModelSwitch() throws {
        let listing = message(id: Self.menuID, content: Self.listingText, incoming: true, createdAt: 1)
        let action = TaskifyBotUiAction(
            kind: .modelSelect,
            menuId: Self.menuID,
            providerSlug: "custom:local",
            modelId: "deepseek-v4.1-flash:cloud"
        )
        let request = message(
            id: String(repeating: "d", count: 64),
            content: try TaskifyBotUiContract.modelSwitchCommand(
                providerSlug: "custom:local",
                modelId: "deepseek-v4.1-flash:cloud"
            ),
            incoming: false,
            createdAt: 2,
            action: action
        )
        let response = message(
            id: String(repeating: "e", count: 64),
            content: "Model switched to `deepseek-v4.1-flash:cloud`\nProvider: local\nContext: 1,048,576 tokens",
            incoming: true,
            createdAt: 3
        )

        let projection = HermesModelPickerProjection.project(
            messages: [listing, request, response],
            enabled: true
        )
        XCTAssertTrue(projection.hiddenMessageIDs.contains(response.id))
        XCTAssertEqual(
            projection.menusByListingMessageID[listing.id]?.selectedModel,
            HermesSelectedModel(
                modelId: "deepseek-v4.1-flash:cloud",
                providerSlug: "custom:local",
                providerName: "local"
            )
        )
    }

    func testUnexpectedResponseStaysVisibleAndActionSurvivesSnapshotRoundTrip() throws {
        let listing = message(id: Self.menuID, content: Self.listingText, incoming: true, createdAt: 1)
        let action = TaskifyBotUiAction(kind: .catalogRequest, menuId: Self.menuID, providerSlug: "nous")
        let request = message(
            id: String(repeating: "d", count: 64),
            content: "request",
            incoming: false,
            createdAt: 2,
            action: action
        )
        let response = message(
            id: String(repeating: "e", count: 64),
            content: "I could not list those models.",
            incoming: true,
            createdAt: 3
        )

        let projection = HermesModelPickerProjection.project(
            messages: [listing, request, response],
            enabled: true
        )
        XCTAssertFalse(projection.hiddenMessageIDs.contains(response.id))
        XCTAssertEqual(
            projection.menusByListingMessageID[listing.id]?.failure?.responseEventId,
            response.id
        )

        let decoded = try JSONDecoder().decode(
            NostrDirectMessage.self,
            from: JSONEncoder().encode(request)
        )
        XCTAssertEqual(decoded.botUiAction, action)
    }

    func testAuthenticatedPermissionControlStaysOutOfTheChat() throws {
        let request = message(id: "request", content: "/command_permissions", incoming: false, createdAt: 1)
        var reply = message(id: String(repeating: "e", count: 64), content: "Permissions ready", incoming: true, createdAt: 2)
        reply.replyToEventID = request.id
        reply.botControlTags = [
            ["taskify-bot-command-permissions", "v1", "response"], ["role", "family"],
            ["command", "status"],
        ]
        let projection = HermesModelPickerProjection.project(messages: [request, reply], enabled: true)
        XCTAssertTrue(projection.hiddenMessageIDs.contains(reply.id))
        let receipt = BotCommandPermissionContract.receipt(
            message: reply,
            bot: reply.senderPublicKey,
            requestID: request.id,
            request: request
        )
        XCTAssertEqual(receipt?.role, .family)
        XCTAssertEqual(receipt?.commands, ["status"])
        XCTAssertNil(BotCommandPermissionContract.receipt(message: reply, bot: reply.senderPublicKey,
                                                          requestID: "different"))
    }

    func testBoundModelConfirmationMustReplyToTheAction() throws {
        let listingTag = ["taskify-bot-menu", "v1", "model"]
        var listing = message(id: Self.menuID, content: Self.listingText, incoming: true, createdAt: 1)
        listing.botMenuKind = TaskifyBotMenuKind.from(tags: [listingTag])
        XCTAssertEqual(listing.botMenuKind, .model)
        XCTAssertNil(TaskifyBotMenuKind.from(tags: [listingTag, listingTag]))
        let action = TaskifyBotUiAction(
            kind: .modelSelect, menuId: listing.id, providerSlug: "nous", modelId: "anthropic/claude-opus-5.5"
        )
        var request = message(
            id: String(repeating: "d", count: 64), content: "/model anthropic/claude-opus-5.5 --provider nous",
            incoming: false, createdAt: 2, action: action
        )
        request.replyToEventID = listing.id
        let unrelated = message(id: "unrelated", content: "Model switched to `anthropic/claude-opus-5.5`",
                                incoming: true, createdAt: 3)
        var confirmed = message(id: "confirmed", content: unrelated.content, incoming: true, createdAt: 4)
        confirmed.replyToEventID = request.id
        let projection = HermesModelPickerProjection.project(messages: [listing, request, unrelated, confirmed], enabled: true)
        XCTAssertFalse(projection.hiddenMessageIDs.contains(unrelated.id))
        XCTAssertTrue(projection.hiddenMessageIDs.contains(confirmed.id))
        XCTAssertEqual(projection.menusByListingMessageID[listing.id]?.selectedModel?.modelId, action.modelId)
    }

    func testBoundSessionActionStaysHiddenInConversationsWithoutAModelMenu() throws {
        var listing = message(
            id: Self.menuID,
            content: "**Named Sessions**\n1. **Audit** — `20261109_013330_790ece03`",
            incoming: true, createdAt: 1
        )
        listing.botMenuKind = .sessions
        let action = TaskifyBotUiAction(kind: .sessionResume, menuId: listing.id, sessionId: "20261109_013330_790ece03")
        XCTAssertEqual(TaskifyBotUiContract.action(from: [try TaskifyBotUiContract.tag(for: action)]), action)
        var request = message(id: "request", content: "/resume 20261109_013330_790ece03",
                              incoming: false, createdAt: 2, action: action)
        request.replyToEventID = listing.id
        let response = message(id: "response", content: "Resumed session Audit.", incoming: true, createdAt: 3)
        let projection = HermesModelPickerProjection.project(messages: [listing, request, response], enabled: true)
        XCTAssertEqual(projection.hiddenMessageIDs, [request.id])
    }

    func testCatalogPromptAndSwitchCommandMatchTheTestedHermesFlow() throws {
        let prompt = try TaskifyBotUiContract.catalogRequestPrompt(providerSlug: "custom:local")
        XCTAssertTrue(prompt.contains("provider slug `custom:local`"))
        XCTAssertTrue(prompt.contains(#"{"provider":"custom:local","models":["model-id"]}"#))
        XCTAssertEqual(
            try TaskifyBotUiContract.modelSwitchCommand(
                providerSlug: "custom:local",
                modelId: "deepseek-v4.1-flash:cloud"
            ),
            "/model deepseek-v4.1-flash:cloud --provider custom:local"
        )
    }
}
