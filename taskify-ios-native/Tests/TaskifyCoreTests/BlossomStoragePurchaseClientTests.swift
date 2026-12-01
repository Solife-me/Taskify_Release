import CryptoKit
import Foundation
import XCTest
@testable import TaskifyCore

final class BlossomStoragePurchaseClientTests: XCTestCase {
    private let privateKey = try! Data(hex: String(repeating: "0", count: 63) + "1")

    func testSignsExactManagedURLAndActivationBodyBytes() throws {
        let body = Data(#"{"signedTransaction":"header.payload.signature"}"#.utf8)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let request = try BlossomStoragePurchaseClient().request(
            path: "apple/transactions", body: body, privateKey: privateKey, now: now
        )
        let url = "https://blossom.solife.me/api/storage/v1/apple/transactions"
        let event = try signedEvent(in: request)

        XCTAssertEqual(request.url?.absoluteString, url)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.httpBody, body)
        XCTAssertEqual(event.kind, 27_235)
        XCTAssertEqual(event.createdAt, 1_700_000_000)
        XCTAssertEqual(event.tags.filter { $0.first != "nonce" }, [
            ["u", url], ["method", "POST"], ["payload", Data(SHA256.hash(data: body)).hexString],
        ])
        XCTAssertTrue(event.verify())
    }

    func testExplicitAppleSandboxUsesOnlyASeparateHTTPSOrigin() throws {
        let sandbox = try XCTUnwrap(BlossomStoragePurchaseClient(appleSandboxOrigin: "https://blossom-test.example:443"))
        let request = try sandbox.request(path: "apple/transactions", body: Data(), privateKey: privateKey)
        XCTAssertEqual(request.url?.absoluteString, "https://blossom-test.example:443/api/storage/v1/apple/transactions")
        XCTAssertTrue(sandbox.usesAppleSandbox)
        XCTAssertFalse(BlossomStoragePurchaseClient().usesAppleSandbox)
        for origin in ["", "http://blossom-test.example", "https://blossom-test.example/path",
                       "https://BLOSSOM.solife.me:443", "https://blossom.solife.me."] {
            XCTAssertNil(BlossomStoragePurchaseClient(appleSandboxOrigin: origin), origin)
        }
    }

    func testSummarySignsABodylessRequest() throws {
        let request = try BlossomStoragePurchaseClient().request(path: nil, body: nil, privateKey: privateKey)
        let event = try signedEvent(in: request)

        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertEqual(event.tags.filter { $0.first != "nonce" }, [
            ["u", "https://blossom.solife.me/api/storage/v1"], ["method", "GET"],
        ])
        XCTAssertTrue(event.verify())
    }

    func testSummaryCanDecodeWithAndWithoutAppleCheckout() throws {
        let oldSummary = #"{"total":{"usedBytes":2,"limitBytes":5},"protected":{"usedBytes":1,"limitBytes":3}}"#
        let enabled = String(oldSummary.dropLast()) + #","appleOffers":[]}"#
        let decoder = JSONDecoder()

        let unsupported = try decoder.decode(BlossomStoragePurchaseClient.Summary.self, from: Data(oldSummary.utf8))
        let paused = try decoder.decode(BlossomStoragePurchaseClient.Summary.self, from: Data(enabled.utf8))

        XCTAssertNil(unsupported.appleOffers)
        XCTAssertEqual(paused.appleOffers?.count, 0)
    }

    func testRenewalEligibilityIncludesTheWindowBoundaryAndExcludesExpiredAndStandardFiles() throws {
        let now: Int64 = 1_800_000_000
        let day: Int64 = 86_400
        let json = #"{"total":{"usedBytes":2,"limitBytes":5},"protected":{"usedBytes":1,"limitBytes":3},"renewalWindowSeconds":7776000}"#
        let summary = try JSONDecoder().decode(BlossomStoragePurchaseClient.Summary.self, from: Data(json.utf8))
        let window = BlossomRenewalWindow(advertisedSeconds: summary.renewalWindowSeconds)
        func file(_ name: String, _ expiry: Int64?, tier: BlossomStorageRetention = .protected) -> BlossomStorageBlob {
            BlossomStorageBlob(url: name, sha256: name, size: 1, uploaded: now,
                               lastAccessed: now, tier: tier, protectedUntil: expiry)
        }
        let files = [
            file("boundary", now + 90 * day), file("too early", now + 90 * day + 1),
            file("standard", now + day, tier: .standard), file("expired", now),
            file("soon", now + day), file("missing", nil),
        ]
        XCTAssertEqual(window.eligibleFiles(in: files, now: now).map(\.sha256), ["soon", "boundary"])
        XCTAssertEqual(BlossomRenewalWindow(advertisedSeconds: nil).seconds, 30 * day)
    }

    func testRenewalRemindersGroupAcrossTheAdvertisedWindowAndRememberPreviousCoverage() {
        let now: Int64 = 1_800_000_000
        let day: Int64 = 86_400
        let window = BlossomRenewalWindow(advertisedSeconds: 90 * day)
        let expiries = [20, 21, 95, 103, 105].map { now + Int64($0) * day }
        let reminders = window.reminders(expiries: expiries, now: now, after: nil)
        XCTAssertEqual(reminders.map(\.fireAt), [now + 13 * day, now + 98 * day])
        XCTAssertEqual(reminders.map(\.coversThrough), [now + 103 * day, now + 188 * day])
        XCTAssertEqual(window.reminders(expiries: expiries, now: now + 14 * day, after: reminders.first),
                       Array(reminders.dropFirst()))
    }

    func testRenewalRemindersUseSixtyDaySpacingWhenPossibleAndWarnSoonerForShortWindows() {
        let now: Int64 = 1_800_000_000
        let day: Int64 = 86_400
        let sixtyDayWindow = BlossomRenewalWindow(advertisedSeconds: 60 * day)
        let sixtyDayExpiries = [now + 20 * day, now + 74 * day]
        let sixtyDayReminders = sixtyDayWindow.reminders(expiries: sixtyDayExpiries, now: now, after: nil)
        XCTAssertEqual(sixtyDayReminders.map(\.fireAt), [now + 13 * day, now + 73 * day])

        let olderWindow = BlossomRenewalWindow(advertisedSeconds: nil)
        let shortWindowExpiries = [now + day, now + 32 * day]
        let shortWindowReminders = olderWindow.reminders(expiries: shortWindowExpiries, now: now, after: nil)
        XCTAssertEqual(shortWindowReminders.map(\.fireAt), [now, now + 25 * day])
    }

    func testCatalogAcceptsExactlyTheDraftedProductsAndTheirPeriods() throws {
        let expected: [(String, Int64, String)] = [
            ("standard.yearly", 1_000_000_000, "year"),
            ("plus.yearly", 5_000_000_000, "year"),
            ("pro.monthly", 10_000_000_000, "month"),
            ("pro.yearly", 10_000_000_000, "year"),
            ("25gb.monthly", 25_000_000_000, "month"),
            ("25gb.yearly", 25_000_000_000, "year"),
        ]
        for (suffix, bytes, period) in expected {
            let productId = "solife.me.Taskify.Native.blossom.storage.\(suffix)"
            let offer = try decodeOffer(productId: productId, bytes: bytes, billingPeriod: period)
            XCTAssertEqual(offer.catalogProduct?.productId, productId)
            XCTAssertNil(try decodeOffer(productId: productId, bytes: bytes + 1, billingPeriod: period).catalogProduct)
            let wrongPeriod = period == "month" ? "year" : "month"
            XCTAssertNil(try decodeOffer(productId: productId, bytes: bytes, billingPeriod: wrongPeriod).catalogProduct)
        }
        XCTAssertEqual(BlossomStoragePurchaseClient.CatalogProduct.allCases.count, expected.count + 1)
        XCTAssertNil(try decodeOffer(
            productId: "solife.me.Taskify.Native.blossom.storage.standard.monthly",
            bytes: 1_000_000_000, billingPeriod: "month"
        ).catalogProduct)
    }

    func testPrepaidPilotStillDecodesWithoutBillingPeriod() throws {
        let offer = #"{"productId":"solife.me.Taskify.Native.blossom.storage.30days","planId":"sandbox","planName":"Sandbox","bytes":500000000,"durationSeconds":2592000}"#
        let decoded = try JSONDecoder().decode(BlossomStoragePurchaseClient.Offer.self, from: Data(offer.utf8))
        XCTAssertEqual(decoded.catalogProduct, .pilot)
    }

    func testSummaryReadsSubscriptionGracePeriodWhileNewSalesArePaused() throws {
        let json = #"{"total":{"usedBytes":0,"limitBytes":10500000000},"protected":{"usedBytes":0,"limitBytes":10100000000},"appleOffers":[],"appleSubscription":{"productId":"solife.me.Taskify.Native.blossom.storage.pro.monthly","state":"grace_period","expiresAt":1796000000,"willAutoRenew":true}}"#
        let summary = try JSONDecoder().decode(BlossomStoragePurchaseClient.Summary.self, from: Data(json.utf8))

        XCTAssertEqual(summary.appleOffers?.count, 0)
        XCTAssertEqual(summary.appleSubscription?.state, .gracePeriod)
        XCTAssertEqual(summary.appleSubscription?.expiresAt, 1_796_000_000)
        XCTAssertEqual(summary.appleSubscription?.grantsAccess, true)
    }

    func testInventoryDecodesFilesAndRetention() throws {
        let hash = String(repeating: "a", count: 64)
        let json = """
        {"blobs":[{"url":"https://blossom.solife.me/\(hash).bin","sha256":"\(hash)","size":321,"type":"application/octet-stream","uploaded":1700000000,"lastAccessed":1700000100,"standardInactivitySeconds":2592000,"tier":"protected","protectedUntil":1800000000}],"nextCursor":"next"}
        """.data(using: .utf8)!
        let page = try JSONDecoder().decode(BlossomStorageInventoryPage.self, from: json)

        XCTAssertEqual(page.blobs.first?.sha256, hash)
        XCTAssertEqual(page.blobs.first?.tier, .protected)
        XCTAssertEqual(page.blobs.first?.size, 321)
        XCTAssertEqual(page.nextCursor, "next")
    }

    func testRenewalInventoryReadsEveryPageAndDeduplicatesProtectedFiles() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RenewalInventoryResponseStub.self]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let client = BlossomStoragePurchaseClient(session: session)

        let files = try await client.protectedInventory(privateKey: privateKey)

        XCTAssertEqual(files.map(\.sha256).sorted(), ["first", "last"])
        XCTAssertEqual(files.first { $0.sha256 == "first" }?.protectedUntil, 1_800_000_001)
    }

    func testLocalAttachmentInventoryJoinsTasksAndChatByCiphertextHash() throws {
        let taskHash = String(repeating: "c", count: 64)
        let chatHash = String(repeating: "d", count: 64)
        var snapshot = TaskifySnapshot.empty
        snapshot.tasks = [
            TaskItem(
                id: "task",
                boardID: "board",
                title: "Tax documents",
                documents: [
                    TaskDocument(
                        name: "2025 return.pdf",
                        mimeType: "application/pdf",
                        kind: "pdf",
                        size: 100,
                        remoteURL: "https://blossom.solife.me/\(taskHash).bin",
                        encrypted: true,
                        encryptionBoardID: "board"
                    ),
                ]
            ),
        ]
        let chatAttachment = try XCTUnwrap(NostrDirectMessageAttachment(
            url: "https://blossom.solife.me/\(chatHash).bin",
            mimeType: "image/png",
            filename: "Receipt.png",
            keyHex: String(repeating: "1", count: 64),
            nonceHex: String(repeating: "2", count: 32),
            sha256: chatHash
        ))
        snapshot.directMessages = [
            NostrDirectMessage(
                rumorEventID: String(repeating: "3", count: 64),
                wrapEventID: String(repeating: "4", count: 64),
                peerPublicKey: String(repeating: "5", count: 64),
                senderPublicKey: String(repeating: "6", count: 64),
                content: "",
                createdAt: 1,
                isIncoming: true,
                attachment: chatAttachment
            ),
        ]

        let references = BlossomStorageInventoryMatcher.references(in: snapshot)
        let server = try XCTUnwrap(URL(string: "https://blossom.solife.me"))
        let taskBlob = BlossomStorageBlob(
            url: "https://blossom.solife.me/\(taskHash).bin", sha256: taskHash, size: 100,
            type: "application/octet-stream", uploaded: 1, lastAccessed: 1,
            standardInactivitySeconds: nil, tier: .standard, protectedUntil: nil
        )
        let chatBlob = BlossomStorageBlob(
            url: "https://blossom.solife.me/\(chatHash).bin", sha256: chatHash, size: 200,
            type: "application/octet-stream", uploaded: 1, lastAccessed: 1,
            standardInactivitySeconds: nil, tier: .protected, protectedUntil: 2
        )

        XCTAssertEqual(BlossomStorageInventoryMatcher.matches(blob: taskBlob, serverURL: server, references: references).first?.filename, "2025 return.pdf")
        XCTAssertEqual(BlossomStorageInventoryMatcher.matches(blob: chatBlob, serverURL: server, references: references).first?.filename, "Receipt.png")
    }

    private func decodeOffer(
        productId: String, bytes: Int64, billingPeriod: String
    ) throws -> BlossomStoragePurchaseClient.Offer {
        let data = try JSONSerialization.data(withJSONObject: [
            "productId": productId, "planId": "plan", "planName": "Storage", "bytes": bytes, "billingPeriod": billingPeriod,
        ])
        return try JSONDecoder().decode(BlossomStoragePurchaseClient.Offer.self, from: data)
    }

    func testActivationRequiresAcknowledgmentForTheSameTransaction() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ActivationResponseStub.self]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let client = BlossomStoragePurchaseClient(session: session)

        let activation = try await client.activate(
            signedTransaction: "test.jws.value", transactionId: "123", privateKey: privateKey
        )
        XCTAssertEqual(activation.paidThrough, 1_700_000_000)

        do {
            _ = try await client.activate(
                signedTransaction: "test.jws.value", transactionId: "456", privateKey: privateKey
            )
            XCTFail("A response for a different transaction cannot confirm activation")
        } catch let error as BlossomStoragePurchaseClient.RequestError {
            XCTAssertEqual(error, .invalidResponse)
        }
    }

#if DEBUG
    func testSandboxOverrideRequiresAnHTTPSOrigin() {
        let sandbox = BlossomStoragePurchaseClient.storageURL(sandboxOrigin: "https://blossom-staging.example:8443/")
        XCTAssertEqual(sandbox?.absoluteString, "https://blossom-staging.example:8443/api/storage/v1")

        XCTAssertEqual(
            BlossomStoragePurchaseClient.storageURL(sandboxOrigin: nil)?.absoluteString,
            "https://blossom.solife.me/api/storage/v1"
        )

        for invalid in ["http://staging.example", "https://user@staging.example", "https://staging.example/path", "https://staging.example/?test=1"] {
            XCTAssertNil(BlossomStoragePurchaseClient.storageURL(sandboxOrigin: invalid))
        }
    }
#endif

    private func signedEvent(in request: URLRequest) throws -> NostrEvent {
        let authorization = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertTrue(authorization.hasPrefix("Nostr "))
        let data = try XCTUnwrap(Data(base64Encoded: String(authorization.dropFirst("Nostr ".count))))
        return try JSONDecoder().decode(NostrEvent.self, from: data)
    }
}

private final class ActivationResponseStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"transactionId":"123","paidThrough":1700000000}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class RenewalInventoryResponseStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              url.path.hasSuffix("/blobs"), request.httpMethod == "GET",
              queryItems.contains(URLQueryItem(name: "limit", value: "100")),
              let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let firstPage = """
        {"blobs":[
          {"url":"first","sha256":"first","size":1,"uploaded":1,"lastAccessed":1,"tier":"protected","protectedUntil":1800000000},
          {"url":"standard","sha256":"standard","size":1,"uploaded":1,"lastAccessed":1,"tier":"standard"}
        ],"nextCursor":"page-2"}
        """
        let lastPage = """
        {"blobs":[
          {"url":"first","sha256":"first","size":1,"uploaded":1,"lastAccessed":1,"tier":"protected","protectedUntil":1800000001},
          {"url":"last","sha256":"last","size":1,"uploaded":1,"lastAccessed":1,"tier":"protected","protectedUntil":1800000002}
        ]}
        """
        let body = queryItems.contains(URLQueryItem(name: "cursor", value: "page-2")) ? lastPage : firstPage
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
