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
            senderPublicKey: publicKey, rumorID: rumorID, reason: .spam,
            details: "Example + more &cc=third-party@example.com\nSecond line"
        )
        let url = try XCTUnwrap(report.emailURL)
        let encoded = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(encoded.scheme, "mailto")
        XCTAssertEqual(encoded.path, "support@solife.me")
        XCTAssertEqual(encoded.queryItems?.map(\.name), ["subject", "body"])
        XCTAssertEqual(encoded.queryItems?.last?.value, report.body)
        XCTAssertTrue(url.absoluteString.contains("%2B"))
        XCTAssertTrue(report.body.contains(publicKey))
        XCTAssertTrue(report.body.contains(rumorID))
        XCTAssertTrue(report.body.contains("(spam)"))
    }
}
