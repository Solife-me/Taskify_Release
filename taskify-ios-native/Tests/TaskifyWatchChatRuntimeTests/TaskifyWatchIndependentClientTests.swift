import Foundation
import XCTest
@testable import TaskifyWatchShared
@testable import TaskifyWatchChatRuntime

private final class WatchIndependentTransport: URLProtocol {
    private static let lock = NSLock()
    private static var capturedURLs: [URL] = []
    private static var responder: ((URLRequest) -> Data)?
    private static var httpResponder: ((URLRequest) -> (status: Int, headers: [String: String], data: Data))?

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        capturedURLs = []
        responder = nil
        httpResponder = nil
    }

    static func respond(_ response: @escaping (URLRequest) -> Data) {
        lock.lock()
        defer { lock.unlock() }
        responder = response
    }

    static func respondHTTP(
        _ response: @escaping (URLRequest) -> (status: Int, headers: [String: String], data: Data)
    ) {
        lock.lock()
        defer { lock.unlock() }
        httpResponder = response
    }

    static var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return capturedURLs
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        Self.lock.lock()
        Self.capturedURLs.append(url)
        let responder = Self.responder
        let httpResponder = Self.httpResponder
        Self.lock.unlock()

        if let response = httpResponder?(request) {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(
                url: url, statusCode: response.status, httpVersion: nil, headerFields: response.headers
            )!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: response.data)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        let isWorker = url.host == "taskify.solife.me"
        let status = isWorker || responder != nil ? 200 : 503
        let workerBody = url.path.hasSuffix("/publish") ? #"{"accepted":1}"# : #"{"events":[]}"#
        let data = responder?(request) ?? Data(isWorker ? workerBody.utf8 : #"{"error":"offline"}"#.utf8)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(
            url: url, statusCode: status, httpVersion: nil, headerFields: nil
        )!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class TaskifyWatchIndependentClientTests: XCTestCase {
    private let privateKey = Data(repeating: 7, count: 32)

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WatchIndependentTransport.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel() }
        return session
    }

    private func profile() throws -> TaskifyWatchIndependentProfile {
        TaskifyWatchIndependentProfile(
            publicKeyHex: try TaskifyWatchNostrCrypto.publicKeyHex(for: privateKey),
            publicKeyNpub: "npub-test",
            relayURLs: ["wss://relay.example"]
        )
    }

    private func board() -> TaskifyWatchBoard {
        TaskifyWatchBoard(
            id: "board",
            name: "Board",
            openTaskCount: 0,
            nostrBoardID: "private-board-secret",
            relayURLs: ["wss://relay.example"]
        )
    }

    override func setUp() {
        super.setUp()
        WatchIndependentTransport.reset()
    }

    func testHistoryResumesCappedPagesAndRecoversOlderTasksFromEveryBoard() async throws {
        struct Page: Encodable {
            let historyPage = true
            let refreshed = true
            let events: [TaskifyWatchNostrEvent]
        }
        let boardIDs = ["first-board-private-key", "second-board-private-key"]
        let boards = boardIDs.map { TaskifyWatchBoard(id: $0, name: $0, openTaskCount: 0, nostrBoardID: $0) }
        let stamp = Int(Date().timeIntervalSince1970)
        var fixtures: [String: [TaskifyWatchNostrEvent]] = [:]
        for boardID in boardIDs {
            let author = try TaskifyWatchNostrCrypto.boardPublicKeyHex(for: boardID)
            fixtures[author] = try (0..<7).map { number in
                try TaskifyWatchNostrCrypto.taskEvent(
                    taskID: "\(boardID)-\(number)", boardID: boardID, columnTag: "", status: "open",
                    payload: Data("{}".utf8), createdAt: stamp - 30 - number / 2
                )
            }
        }
        WatchIndependentTransport.respond { request in
            let body = request.httpBody ?? {
                guard let stream = request.httpBodyStream else { return Data() }
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4_096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read <= 0 { break }
                    data.append(buffer, count: read)
                }
                return data
            }()
            let object = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
            let filter = object["filter"] as! [String: Any]
            let author = (filter["authors"] as! [String])[0]
            let until = filter["until"] as! Int
            let events = (fixtures[author] ?? []).filter { $0.createdAt <= until && $0.createdAt >= (filter["since"] as! Int) }
            return try! JSONEncoder().encode(Page(events: Array(events.prefix(3))))
        }
        let client = TaskifyWatchIndependentClient(session: session())
        let profile = TaskifyWatchIndependentProfile(
            publicKeyHex: try TaskifyWatchNostrCrypto.publicKeyHex(for: privateKey),
            publicKeyNpub: "npub-test", relayURLs: []
        )
        let started = try await client.recoverTaskHistory(
            boards: boards, gatewayBaseURL: nil, profile: profile, privateKey: privateKey, pageBudget: 3
        )
        XCTAssertFalse(started.completed)
        XCTAssertEqual(Set(started.events.map(\.publicKey)).count, 2)
        let continued = try await client.recoverTaskHistory(
            boards: boards, gatewayBaseURL: nil, profile: profile, privateKey: privateKey, previous: started.cursors
        )
        XCTAssertTrue(continued.completed)
        XCTAssertEqual(Set((started.events + continued.events).map(\.id)), Set(fixtures.values.flatMap { $0.map(\.id) }))
    }

    func testSelfHostedGatewayFailureNeverFallsBackToTaskifyWorker() async throws {
        let client = TaskifyWatchIndependentClient(session: session())

        do {
            _ = try await client.fetchTasks(
                boards: [board()],
                gatewayBaseURL: URL(string: "https://relay.example")!,
                profile: profile(),
                privateKey: privateKey
            )
            XCTFail("An unavailable self-hosted gateway must remain unavailable")
        } catch TaskifyWatchIndependentError.serviceUnavailable {
            // Expected. The request must not leave the configured self-hosted service.
        }

        XCTAssertEqual(
            WatchIndependentTransport.urls.map(\.absoluteString),
            ["https://relay.example/v1/watch/tasks/query"]
        )
    }

    func testTaskifyGatewayFailureStillUsesTemporaryWorkerFallback() async throws {
        let client = TaskifyWatchIndependentClient(session: session())

        let events = try await client.fetchTasks(
            boards: [board()],
            gatewayBaseURL: URL(string: "https://push.solife.me")!,
            profile: profile(),
            privateKey: privateKey
        )

        XCTAssertEqual(events, [])
        XCTAssertEqual(WatchIndependentTransport.urls.map(\.absoluteString), [
            "https://push.solife.me/v1/watch/tasks/query",
            "https://taskify.solife.me/api/watch/nostr/query",
        ])
    }

    func testDirectTaskRetriesOnlyTheRelayThatNamesAProofOfWorkFloor() async throws {
        let requirements = TaskifyRelayRequirements(learnedURL: nil)
        let client = TaskifyWatchIndependentClient(session: session(), requirements: requirements)
        let event = try TaskifyWatchNostrCrypto.taskEvent(
            taskID: "task", boardID: "private-board-secret", columnTag: "",
            status: "open", payload: Data("{}".utf8), createdAt: 1_793_000_000
        )
        WatchIndependentTransport.respond { _ in
            let reply = WatchIndependentTransport.urls.count == 1
                ? #"{"accepted":1,"results":[{"relay":"wss://push.solife.me","status":"accepted"},{"relay":"wss://relay.solife.me","status":"rejected","message":"pow: difficulty 0 is less than 10"}]}"#
                : #"{"accepted":1,"results":[{"relay":"wss://relay.solife.me","status":"accepted"}]}"#
            return Data(reply.utf8)
        }

        try await client.publish(
            event, relayURLs: ["wss://push.solife.me", "wss://relay.solife.me", "wss://unrelated.example"],
            boardID: "private-board-secret", gatewayBaseURL: URL(string: "https://relay.example")!,
            profile: profile(), privateKey: privateKey
        )
        XCTAssertEqual(WatchIndependentTransport.urls.count, 2)
        let learned = await requirements.knownDifficulty(for: "wss://relay.solife.me")
        XCTAssertEqual(learned, 10)
    }

    func testSelfHostedPublishFailureNeverFallsBackToTaskifyWorker() async throws {
        let client = TaskifyWatchIndependentClient(session: session())
        let event = try TaskifyWatchNostrCrypto.taskEvent(
            taskID: "task",
            boardID: "private-board-secret",
            columnTag: "",
            status: "open",
            payload: Data("{}".utf8),
            createdAt: 1_793_000_000
        )

        do {
            try await client.publish(
                event,
                relayURLs: ["wss://relay.example"],
                boardID: "private-board-secret",
                gatewayBaseURL: URL(string: "https://relay.example")!,
                profile: profile(),
                privateKey: privateKey
            )
            XCTFail("An unavailable self-hosted gateway must remain unavailable")
        } catch TaskifyWatchIndependentError.serviceUnavailable {
            // Expected. The signed event must not leave the configured self-hosted service.
        }

        XCTAssertEqual(
            WatchIndependentTransport.urls.map(\.absoluteString),
            ["https://relay.example/v1/watch/task-events/publish"]
        )
    }

    // MARK: - Independent Watch voice

    private enum ExpectedVoiceFailure {
        case quota(Int?)
        case unavailable
        case invalidResponse
        case noTasks
    }

    private func assertVoiceFailure(
        _ expected: ExpectedVoiceFailure,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> TaskifyWatchVoicePreview
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected voice interpretation to fail", file: file, line: line)
        } catch let error as TaskifyWatchIndependentError {
            switch (expected, error) {
            case (.quota(let expectedRetry), .voiceQuotaExceeded(let actualRetry)):
                XCTAssertEqual(actualRetry, expectedRetry, file: file, line: line)
            case (.unavailable, .voiceUnavailable), (.invalidResponse, .voiceInvalidResponse),
                 (.noTasks, .voiceNoTasks):
                break
            default:
                XCTFail("Unexpected voice error: \(error)", file: file, line: line)
            }
        } catch {
            XCTFail("Unexpected non-voice error: \(error)", file: file, line: line)
        }
    }

    private func interpret(
        _ transcript: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> TaskifyWatchVoicePreview {
        let client = TaskifyWatchIndependentClient(session: session())
        return try await client.interpretVoice(
            transcript: transcript,
            boardID: "board",
            boards: [],
            profile: try profile(),
            privateKey: privateKey
        )
    }

    private func respondToVoice(
        extract: (status: Int, headers: [String: String], data: Data) = (
            200, [:], Data(#"{"operations":[]}"#.utf8)
        ),
        finalize: (status: Int, headers: [String: String], data: Data) = (
            200, [:], Data(#"{"tasks":[]}"#.utf8)
        )
    ) {
        WatchIndependentTransport.respondHTTP { request in
            request.url?.path.hasSuffix("/finalize") == true ? finalize : extract
        }
    }

    private func createTaskResponse(_ count: Int) -> Data {
        let operations = (1...count).map { number in
            #"{"type":"create_task","title":"Task \#(number)"}"#
        }.joined(separator: ",")
        return Data(#"{"operations":[\#(operations)]}"#.utf8)
    }

    func testVoiceCallsCloudWorkerForExtractionAndFinalization() async throws {
        respondToVoice(
            extract: (200, [:], createTaskResponse(1)),
            finalize: (200, [:], Data(#"{"tasks":[{"title":"Call Sam","dueISO":"2026-12-16T18:00:00.000Z","boardId":"board","priority":2}]}"#.utf8))
        )

        let preview = try await interpret("Call Sam tomorrow")

        XCTAssertEqual(
            WatchIndependentTransport.urls.map(\.path),
            ["/api/voice/extract", "/api/voice/finalize"]
        )
        XCTAssertTrue(WatchIndependentTransport.urls.allSatisfy { $0.host == "taskify.solife.me" })
        XCTAssertNil(preview.recoveryNotice)
        XCTAssertEqual(preview.tasks.map(\.title), ["Call Sam"])
        XCTAssertEqual(preview.tasks.first?.dueISO, "2026-12-16T18:00:00.000Z")
        XCTAssertEqual(preview.tasks.first?.boardId, "board")
        XCTAssertNotEqual(preview.tasks.map(\.title), [preview.transcript])
    }

    func testEmptyExtractionReturnsRecoveredDraftWithNoticeWithoutFinalizing() async throws {
        respondToVoice()
        let transcript = "Just let me know when you're done with that Start talking Chessboard needs to be set up outside toys need to be put away Porch needs to be blowed off"

        let preview = try await interpret(transcript)

        XCTAssertEqual(WatchIndependentTransport.urls.map(\.path), ["/api/voice/extract"])
        XCTAssertEqual(preview.transcript, transcript)
        XCTAssertEqual(preview.tasks.map(\.title), [
            "Chessboard needs to be set up", "outside toys need to be put away", "Porch needs to be blowed off"
        ])
        XCTAssertTrue(preview.tasks.allSatisfy {
            $0.dueISO == nil && $0.reminderTime == nil && $0.reminderMinutesBeforeDue == nil
                && $0.recurrence == nil && ($0.subtasks ?? []).isEmpty && $0.notes == nil
        })
        XCTAssertEqual(preview.recoveryNotice, "On-device preview only. Dates, reminders and destinations were not interpreted.")
    }

    func testEmptyExtractionWithoutRecoverableTasksNeverReturnsTranscriptAsTask() async throws {
        respondToVoice()

        await assertVoiceFailure(.noTasks) {
            try await self.interpret("Can you hear me Just checking the microphone")
        }
        XCTAssertEqual(WatchIndependentTransport.urls.map(\.path), ["/api/voice/extract"])
    }

    func testMalformedOrUnusableExtractionTriesNoFallbackAndReturnsNoDraft() async throws {
        let payloads = [
            #"{"error":"voice_unavailable","message":"try again"}"#,
            #"{}"#,
            #"{"operations":null}"#,
            #"not json"#,
            #"{"operations":[{"type":"create_task","title":"   "}]}"#,
            #"{"operations":[{"type":"update_task","title":"Rename a task"}]}"#,
            #"{"operations":[{"type":"create_task"}]}"#,
        ]
        for payload in payloads {
            WatchIndependentTransport.reset()
            respondToVoice(extract: (200, [:], Data(payload.utf8)))
            await assertVoiceFailure(.invalidResponse) {
                try await self.interpret("Call Sam tomorrow")
            }
            XCTAssertEqual(WatchIndependentTransport.urls.map(\.path), ["/api/voice/extract"], payload)
        }
    }

    func testVoiceHTTPFailuresKeepQuotaAndServiceErrorsDistinct() async throws {
        WatchIndependentTransport.reset()
        respondToVoice(extract: (429, ["Retry-After": "120"], Data(#"{"error":"quota_exceeded"}"#.utf8)))
        await assertVoiceFailure(.quota(120)) { try await self.interpret("Call Sam tomorrow") }
        XCTAssertEqual(WatchIndependentTransport.urls.map(\.path), ["/api/voice/extract"])

        WatchIndependentTransport.reset()
        respondToVoice(extract: (429, [:], Data()))
        await assertVoiceFailure(.quota(nil)) { try await self.interpret("Call Sam tomorrow") }
        XCTAssertEqual(WatchIndependentTransport.urls.map(\.path), ["/api/voice/extract"])

        WatchIndependentTransport.reset()
        respondToVoice(extract: (503, [:], Data(#"{"error":"voice_unavailable"}"#.utf8)))
        await assertVoiceFailure(.unavailable) { try await self.interpret("Call Sam tomorrow") }
        XCTAssertEqual(WatchIndependentTransport.urls.map(\.path), ["/api/voice/extract"])

        WatchIndependentTransport.reset()
        respondToVoice(extract: (200, [:], createTaskResponse(1)),
                       finalize: (503, [:], Data(#"{"error":"voice_unavailable"}"#.utf8)))
        await assertVoiceFailure(.unavailable) { try await self.interpret("Call Sam tomorrow") }
        XCTAssertEqual(WatchIndependentTransport.urls.map(\.path), ["/api/voice/extract", "/api/voice/finalize"])

        WatchIndependentTransport.reset()
        respondToVoice(extract: (200, [:], createTaskResponse(1)),
                       finalize: (429, ["Retry-After": "60"], Data(#"{"error":"quota_exceeded"}"#.utf8)))
        await assertVoiceFailure(.quota(60)) { try await self.interpret("Call Sam tomorrow") }
        XCTAssertEqual(WatchIndependentTransport.urls.map(\.path), ["/api/voice/extract", "/api/voice/finalize"])
    }

    func testFinalizationRejectsEmptyPartialMalformedAndInvalidTaskLists() async throws {
        let payloads = [
            #"{"tasks":[]}"#,
            #"{"tasks":[{"title":"Only one task"}]}"#,
            #"{"tasks":[{"title":"First"},{"title":"   "}]}"#,
            #"{"tasks":[{"title":"First"},{"title":"Second","dueISO":""}]}"#,
            #"{"error":"voice_unavailable"}"#,
            #"not json"#,
        ]
        for payload in payloads {
            WatchIndependentTransport.reset()
            respondToVoice(extract: (200, [:], createTaskResponse(2)),
                           finalize: (200, [:], Data(payload.utf8)))
            await assertVoiceFailure(.invalidResponse) {
                try await self.interpret("Call Sam and email Alex tomorrow")
            }
            XCTAssertEqual(WatchIndependentTransport.urls.map(\.path), ["/api/voice/extract", "/api/voice/finalize"], payload)
        }
    }
}
