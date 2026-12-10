import Foundation
import TaskifyCore
import TaskifyWatchShared
import XCTest

final class ChatSafetyTests: XCTestCase {
    func testFilterNormalizesTextAndPreservesOrdinaryWords() {
        XCTAssertTrue(TaskifyChatSafety.isObjectionable("SEND me, nudes"))
        XCTAssertTrue(TaskifyChatSafety.isObjectionable("ＦＵ\u{200B}ＣＫ"))
        XCTAssertFalse(TaskifyChatSafety.isObjectionable("Class assignments are ready."))
        XCTAssertFalse(TaskifyChatSafety.isObjectionable("I will send the pictures tomorrow."))
    }

    func testFilteredMessageDoesNotExposeContentInPreviewsOrSearch() {
        let message = NostrDirectMessage(
            rumorEventID: "rumor", wrapEventID: "wrap", peerPublicKey: "peer",
            senderPublicKey: "peer", content: "send me nudes: secret marker",
            createdAt: 1, isIncoming: true
        )
        XCTAssertTrue(message.isFilteredByChatSafety)
        XCTAssertEqual(message.displayContent, TaskifyChatSafety.hiddenMessage)
        XCTAssertFalse(message.matchesSearch("secret marker"))
        XCTAssertEqual(DMPushNotificationPreviewPolicy.messagePreview(message.content),
                       TaskifyChatSafety.hiddenMessage)
    }

    func testReportIncludesNostrIdentifiersAndEncodesUserDetailsAsBodyOnly() throws {
        let publicKey = "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let rumorID = String(repeating: "a", count: 64)
        let report = PrivateChatReport(
            senderPublicKey: publicKey, wrapID: rumorID, reason: .spam,
            details: "Example + more &cc=third-party@example.com\nSecond line"
        )
        let url = try XCTUnwrap(report.emailURL(to: URL(string: "mailto:moderator@example.com?bcc=unexpected@example.com")!))
        let encoded = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(encoded.scheme, "mailto")
        XCTAssertEqual(encoded.path, "moderator@example.com")
        XCTAssertEqual(encoded.queryItems?.map(\.name), ["subject", "body"])
        XCTAssertEqual(encoded.queryItems?.last?.value, report.body)
        XCTAssertTrue(url.absoluteString.contains("%2B"))
        XCTAssertTrue(report.body.contains(publicKey))
        XCTAssertTrue(report.body.contains(rumorID))
        XCTAssertTrue(report.body.contains("(spam)"))
    }

    func testRelayContactDisallowsUnexpectedSchemes() throws {
        let data = Data(#"{"contact":"moderator@example.com"}"#.utf8)
        let route = try XCTUnwrap(ChatReportRelay.decode(data, relay: "wss://relay.example/inbox"))
        XCTAssertEqual(route.contact?.absoluteString, "mailto:moderator@example.com")
        XCTAssertNil(ChatReportRelay.decode(Data(#"{"contact":"javascript:alert(1)"}"#.utf8), relay: route.id))
        let filter = NostrRelayFilter(kinds: [1059], authors: [], limit: 1, ids: ["wrap"])
        XCTAssertEqual(filter.jsonObject()["ids"] as? [String], ["wrap"])
    }

    func testSignedRelayReportReferencesTheEncryptedEventAndOmitsPrivateContent() throws {
        let author = try NostrIdentity(privateKey: Data(repeating: 1, count: 32))
        let reporter = try NostrIdentity(privateKey: Data(repeating: 2, count: 32))
        let wrap = String(repeating: "a", count: 64)
        let event = try PrivateChatReport.signedEvent(
            senderPublicKey: author.publicKeyHex, wrapID: wrap, reason: .spam,
            identity: reporter, createdAt: 123
        )
        XCTAssertTrue(event.verify())
        XCTAssertEqual(event.kind, 1984)
        XCTAssertEqual(event.publicKey, reporter.publicKeyHex)
        XCTAssertEqual(event.tags, [["p", author.publicKeyHex], ["e", wrap, "spam"]])
        XCTAssertEqual(event.content, "")
        XCTAssertThrowsError(try PrivateChatReport.signedEvent(
            senderPublicKey: author.publicKeyHex, wrapID: "missing", reason: .spam,
            identity: reporter, createdAt: 123
        ))
    }

    func testBlossomReportTargetsOnlyTheFileHostAndOmitsPrivateMessageData() throws {
        let hash = String(repeating: "a", count: 64)
        let attachment = try XCTUnwrap(NostrDirectMessageAttachment(
            url: "https://media.example/\(hash).bin?access=private", mimeType: "image/png",
            keyHex: String(repeating: "1", count: 64), nonceHex: String(repeating: "2", count: 32),
            sha256: hash
        ))
        let blob = try XCTUnwrap(ChatReportBlob(attachment: attachment))
        let identity = try NostrIdentity(privateKey: Data(repeating: 1, count: 32))
        let request = try blob.request(reason: .nudity, details: "User-entered detail", identity: identity)
        XCTAssertEqual(request.url?.absoluteString, "https://media.example/report")
        XCTAssertEqual(request.httpMethod, "PUT")
        let event = try JSONDecoder().decode(NostrEvent.self, from: XCTUnwrap(request.httpBody))
        XCTAssertTrue(event.verify())
        XCTAssertEqual(event.kind, 1984)
        XCTAssertEqual(event.tags, [["x", hash, "nudity"]])
        XCTAssertEqual(event.content, "User-entered detail")
        let sender = try NostrIdentity(privateKey: Data(repeating: 2, count: 32))
        let relayEvent = try PrivateChatReport.signedEvent(
            senderPublicKey: sender.publicKeyHex, wrapID: String(repeating: "b", count: 64),
            reason: .nudity, blob: blob, identity: identity, createdAt: 123
        )
        XCTAssertTrue(relayEvent.verify())
        XCTAssertEqual(Array(relayEvent.tags.suffix(2)), [["x", hash, "nudity"], ["server", "https://media.example/"]])
        XCTAssertEqual(relayEvent.content, "")
        var mismatch = attachment
        mismatch.sha256 = String(repeating: "b", count: 64)
        XCTAssertNil(ChatReportBlob(attachment: mismatch))
    }

}
