import Foundation

public enum VoiceDictationError: LocalizedError, Equatable {
    case invalidResponse
    case notConfigured
    case quotaExceeded
    case unavailable(status: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "Taskify couldn't read the task results. Your transcript is still here. Tap Retry."
        case .notConfigured:
            return "Voice dictation isn't available right now."
        case .quotaExceeded:
            return "Daily voice limit reached."
        case .unavailable(let status):
            return "Voice extraction is unavailable right now (\(status))."
        }
    }
}

/// Board/list context sent to `/api/voice/finalize` so the model can route a
/// task to a named board ("add this to my Errands board") the same way the PWA
/// does. Mirrors the Worker's `VoiceBoardContext` wire format.
public struct VoiceBoardContext: Codable, Hashable, Sendable {
    public struct Column: Codable, Hashable, Sendable {
        public var id: String
        public var name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    public var id: String
    public var name: String
    public var kind: String
    public var columns: [Column]?

    public init(id: String, name: String, kind: String, columns: [Column]? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.columns = columns
    }
}

public struct VoiceExtractionResult: Equatable, Sendable {
    public var operations: [VoiceTaskOperation]
    /// Set when the worker refused on quota grounds. It can still return operations alongside a
    /// 429 (a rule-based fallback rather than the model), which the PWA surfaces too, so this is a
    /// banner rather than an error path.
    public var quotaExhausted: Bool

    public init(operations: [VoiceTaskOperation], quotaExhausted: Bool = false) {
        self.operations = operations
        self.quotaExhausted = quotaExhausted
    }
}

/// Talks to the Taskify Worker's voice endpoints, the same two the PWA uses (`worker/src/voice.ts`):
/// `/api/voice/extract` turns a raw transcript into candidate-list edits via the Worker's model, and
/// `/api/voice/finalize` resolves confirmed candidates into concrete tasks with real due dates.
///
/// The transcription itself is on-device (`SFSpeechRecognizer`); only the text is ever sent, and
/// only when the user has finished speaking. Requests are signed with the existing Nostr identity
/// so another caller cannot spend that identity's daily quota.
public struct VoiceDictationClient: Sendable {
    /// The deployed Taskify Worker. The PWA discovers this at runtime from `/api/config` because it
    /// is served by the Worker itself; a native app has no such origin, so it is pinned here.
    public static let defaultBaseURL = URL(string: "https://taskify.solife.me")!

    private let baseURL: URL
    private let session: URLSession

    public init(baseURL: URL = VoiceDictationClient.defaultBaseURL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public func extract(
        identity: NostrIdentity,
        transcript: String,
        candidates: [VoiceTaskCandidate],
        sessionDurationSeconds: Int
    ) async throws -> VoiceExtractionResult {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/voice/extract"), timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(
            ExtractRequest(
                npub: identity.npub,
                transcript: transcript,
                candidates: candidates,
                sessionDurationSeconds: sessionDurationSeconds
            )
        )
        try authenticate(&request, identity: identity)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw VoiceDictationError.unavailable(status: 0) }

        if http.statusCode == 429 {
            return VoiceExtractionResult(
                operations: (try? Self.parseOperations(from: data)) ?? [],
                quotaExhausted: true
            )
        }
        if http.statusCode == 501 { throw VoiceDictationError.notConfigured }
        guard (200..<300).contains(http.statusCode) else {
            throw VoiceDictationError.unavailable(status: http.statusCode)
        }
        return VoiceExtractionResult(operations: try Self.parseOperations(from: data))
    }

    /// Resolves confirmed candidates into final tasks. Any failure falls back to using the
    /// candidate titles verbatim rather than losing what the user just dictated -- the same
    /// trade the PWA makes, on the grounds that a task with no due date beats no task at all.
    public func finalize(
        identity: NostrIdentity,
        candidates: [VoiceTaskCandidate],
        boardID: String?,
        boards: [VoiceBoardContext] = [],
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) async -> [VoiceFinalTask] {
        let fallback = candidates.map {
            VoiceFinalTask(
                title: $0.title,
                boardId: $0.boardId ?? boardID,
                notes: $0.notes,
                subtasks: $0.subtasks
            )
        }
        guard !candidates.isEmpty else { return [] }

        return (try? await finalizeForPreview(
            identity: identity, candidates: candidates, boardID: boardID,
            boards: boards, now: now, timeZone: timeZone
        )) ?? fallback
    }

    /// Finalize before approval; failures must remain retryable instead of silently dropping dates.
    public func finalizeForPreview(
        identity: NostrIdentity, candidates: [VoiceTaskCandidate], boardID: String?,
        boards: [VoiceBoardContext] = [], now: Date = Date(), timeZone: TimeZone = .current
    ) async throws -> [VoiceFinalTask] {
        guard !candidates.isEmpty else { return [] }
        var request = URLRequest(url: baseURL.appendingPathComponent("api/voice/finalize"), timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(
            FinalizeRequest(
                npub: identity.npub,
                candidates: candidates,
                boardId: boardID,
                boards: boards,
                referenceDate: ISO8601DateFormatter().string(from: now),
                referenceTimeZone: timeZone.identifier,
                referenceOffsetMinutes: -timeZone.secondsFromGMT(for: now) / 60
            )
        )
        try authenticate(&request, identity: identity)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw VoiceDictationError.unavailable(status: (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        let tasks = Self.parseFinalTasks(from: data)
        guard tasks.count == candidates.count else { throw VoiceDictationError.invalidResponse }
        return tasks
    }

    /// Keep timeouts distinct from offline errors so the user can retry retained speech.
    public static func message(for error: Error) -> String {
        if let voiceError = error as? VoiceDictationError, let description = voiceError.errorDescription {
            return description
        }
        let failure = error as NSError
        if failure.domain == NSURLErrorDomain {
            switch failure.code {
            case NSURLErrorTimedOut:
                return "Taskify took too long to find tasks. Your transcript is saved here—tap Retry."
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                return "The connection was interrupted. Your transcript is saved here—reconnect and tap Retry."
            default:
                return "Couldn't connect to Taskify (network error \(failure.code)). Your transcript is saved here—tap Retry."
            }
        }
        return "Couldn't process this dictation. Your transcript is saved here—tap Retry."
    }

    // MARK: - Parsing (pure, unit-testable without a network)

    static func parseOperations(from data: Data) throws -> [VoiceTaskOperation] {
        struct Envelope: Decodable { let operations: [VoiceTaskOperation] }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.operations.allSatisfy({
                  $0.type != .createTask || $0.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
              }) else { throw VoiceDictationError.invalidResponse }
        return envelope.operations
    }

    static func parseFinalTasks(from data: Data) -> [VoiceFinalTask] {
        struct Envelope: Decodable { let tasks: [VoiceFinalTask]? }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { return [] }
        return (envelope.tasks ?? []).filter {
            !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && $0.dueISO?.isEmpty != true
        }
    }

    private func authenticate(_ request: inout URLRequest, identity: NostrIdentity) throws {
        guard let url = request.url else { throw URLError(.badURL) }
        let headers = try identity.taskifyRequestHeaders(
            method: request.httpMethod ?? "GET",
            url: url,
            body: request.httpBody ?? Data()
        )
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
    }

    // MARK: - Request bodies

    private struct ExtractRequest: Encodable {
        let npub: String
        let transcript: String
        let candidates: [VoiceTaskCandidate]
        let sessionDurationSeconds: Int
    }

    private struct FinalizeRequest: Encodable {
        let npub: String
        let candidates: [VoiceTaskCandidate]
        let boardId: String?
        let boards: [VoiceBoardContext]
        let referenceDate: String
        let referenceTimeZone: String
        let referenceOffsetMinutes: Int
    }
}
