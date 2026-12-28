import AVFoundation
import CallKit
import Observation
import PushKit
import TaskifyCore
import WebRTC

enum CallFailure: String, Error {
    case invalid = "Could not verify this call."
    case connection = "Unable to connect the call."
    case noRelay = "Relay-only calling is unavailable."
    case microphone = "Allow microphone access in Settings to talk."
    case offline = "No answer. They may be offline or busy."
}

/// One authenticated socket per registration or outgoing call. A wake is
/// merely a hint. Only the matching signed invitation establishes a peer.
@MainActor
private final class CallSocket {
    let identity: NostrIdentity
    let endpoint: String
    let socket: URLSessionWebSocketTask
    var challenge = ""
    var peer = ""
    var id = ""
    var acceptance = ""
    var servers: [[String: String]]?
    let media = NativeCallMedia()

    init(identity: NostrIdentity, endpoint: String) {
        self.identity = identity
        self.endpoint = endpoint
        socket = URLSession.shared.webSocketTask(with: URL(string: endpoint)!)
        socket.maximumMessageSize = 65536
        socket.resume()
    }

    func close() {
        socket.cancel(with: .normalClosure, reason: nil)
        media.close()
    }

    func receive() async throws -> Any {
        let message = try await socket.receive()
        try Task.checkCancellation()
        guard case .string(let text) = message else { throw CallFailure.invalid }
        return try JSONSerialization.jsonObject(with: Data(text.utf8))
    }

    func send(_ op: String, _ extra: [String: String] = [:]) async throws {
        var content = extra
        content["op"] = op
        content["endpoint"] = endpoint
        content["challenge"] = challenge
        if op != "register" {
            content["to"] = peer
            content["id"] = id
        }
        let event = try NostrEvent.signed(privateKey: identity.privateKey,
            createdAt: Int(Date().timeIntervalSince1970), kind: 20078, tags: [],
            content: String(decoding: JSONEncoder().encode(content), as: UTF8.self))
        if op == "accept" { acceptance = event.id }
        try await socket.send(.string(String(decoding: JSONEncoder().encode(event), as: UTF8.self)))
    }

    func handshake(outgoing: BotCallRequest?, transcript: Bool, wake: String?) async throws {
        guard let frame = try await receive() as? [String: String], frame["type"] == "challenge",
              let nonce = frame["challenge"], CallSignal.isToken(nonce) else { throw CallFailure.invalid }
        challenge = nonce
        if let outgoing {
            peer = outgoing.bot
            var random = Data(count: 32)
            guard random.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess
            else { throw CallFailure.connection }
            id = random.hexString
            try await send("call", outgoing.isPeer ? ["peer": "v1"] : ["transcript": transcript ? "yes" : "no"])
            return
        }
        try await send("register", wake.map { ["wake": $0] } ?? [:])
        guard let auth = try await receive() as? [String], auth.count == 2, auth[0] == "AUTH",
              CallSignal.isToken(auth[1]) else { throw CallFailure.invalid }
        let event = try NostrEvent.signed(privateKey: identity.privateKey,
            createdAt: Int(Date().timeIntervalSince1970), kind: 22242,
            tags: [["relay", endpoint], ["challenge", auth[1]]], content: "")
        try await socket.send(.string("[\"AUTH\",\(String(decoding: try JSONEncoder().encode(event), as: UTF8.self))]"))
        guard let ok = try await receive() as? [Any], ok.count >= 3, ok[0] as? String == "OK",
              ok[1] as? String == event.id, ok[2] as? Bool == true,
              let registered = try await receive() as? [String: String], registered["type"] == "registered"
        else { throw CallFailure.invalid }
    }

    func verified(_ frame: [String: Any], op: String) throws -> (NostrEvent, [String: String]) {
        guard let raw = frame["event"] as? [String: Any] else { throw CallFailure.invalid }
        let event = try JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: raw))
        guard let msg = CallSignal.verify(event, operation: op, account: identity.publicKeyHex,
                                          endpoint: endpoint, peer: peer, callID: id, acceptance: acceptance)
        else { throw CallFailure.invalid }
        return (event, msg)
    }
}

@MainActor @Observable
final class NativeCallController: NSObject {
    static let shared = NativeCallController()
    private weak var model: AppModel?
    private let provider: CXProvider
    private let controller = CXCallController()
    private var registry: PKPushRegistry?
    private var token: String?
    private var registeredIdentity: NostrIdentity?
    private var registration: Task<Void, Never>?
    private var foreground = false
    private var wire: CallSocket?
    private var reader: Task<Void, Never>?
    private var negotiation: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var systemID: UUID?
    private var answer: CXAnswerCallAction?
    private var wake: String?
    private(set) var request: BotCallRequest?
    private(set) var incoming = false
    private(set) var connectedAt: Date?
    private(set) var muted = false
    private(set) var status = ""
    private(set) var ready = false
    private(set) var ringing = false
    var compact = false
    var relayOnly = false
    var transcript = false
    var failure: String?

    private override init() {
        let config = CXProviderConfiguration()
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.generic]
        config.includesCallsInRecents = false
        config.supportsVideo = false
        provider = CXProvider(configuration: config)
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    func install(model: AppModel) {
        self.model = model
        #if DEBUG
        if ProcessInfo.processInfo.environment["TASKIFY_UI_TEST_CHAT_FIXTURE"] == "1" { return }
        #endif
        let registry = PKPushRegistry(queue: .main)
        self.registry = registry
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
    }

    func update(foreground: Bool) {
        self.foreground = foreground
        guard let model else { return }
        if let registeredIdentity, !model.isLoading, model.identityPublicKey != registeredIdentity.publicKeyHex {
            registerToken(identity: nil)
        }
        if let request, request.identity.publicKeyHex != model.identityPublicKey { finish() }
        if wire?.identity.publicKeyHex != model.identityPublicKey, !model.isLoading, !incoming { disconnect() }
        if !model.isLoading, !model.nip17InboxRelayURLs.isEmpty {
            registerToken(identity: model.incomingCallIdentity)
        }
        if request == nil && systemID == nil {
            if !foreground || model.incomingCallIdentity == nil { disconnect() }
            else { listen() }
        }
    }

    func reset() {
        foreground = false
        finish()
        registerToken(identity: nil)
        registry?.desiredPushTypes = []
        model = nil
    }

    private func registerToken(identity: NostrIdentity?, force: Bool = false) {
        let target = token == nil ? nil : identity
        if !force && registeredIdentity == target { return }
        let previous = registeredIdentity
        registeredIdentity = target
        let prior = registration
        registration = Task { [token] in
            await prior?.value
            let server = URL(string: TaskifyDMPushSettings.defaultServerURL)!
            let installation = TaskifyDMPushSettings.installationID + "-voip"
            if let previous, previous != target {
                _ = try? await DMPushRegistrationClient.unregister(installationID: installation, baseURL: server, identity: previous)
            }
            guard let target, let token else { return }
            #if DEBUG
            let environment = "sandbox"
            #else
            let environment = "production"
            #endif
            do {
                _ = try await DMPushRegistrationClient.register(deviceToken: token, environment: environment,
                    platform: .voip, installationID: installation, baseURL: server, identity: target)
            } catch {
                if registeredIdentity == target { registeredIdentity = nil }
            }
        }
    }

    private func listen() {
        guard foreground, wire == nil, request == nil, systemID == nil,
              let identity = model?.incomingCallIdentity else { return }
        connect(identity: identity)
    }

    private func disconnect() {
        retry?.cancel()
        reader?.cancel()
        negotiation?.cancel()
        negotiation = nil
        wire?.close()
        wire = nil
    }

    func prepare(_ call: BotCallRequest) {
        guard request == nil, systemID == nil, call.identity.publicKeyHex == model?.identityPublicKey else { return }
        disconnect()
        request = call
        status = URL(string: call.endpoint)?.host ?? "Voice call"
        ready = true
        transcript = false
        relayOnly = UserDefaults.standard.bool(forKey: "taskify.calls.relayOnly")
    }

    func start() {
        guard let request, ready else { return }
        ready = false
        let uuid = UUID()
        systemID = uuid
        UserDefaults.standard.set(relayOnly, forKey: "taskify.calls.relayOnly")
        status = "Calling…"
        let action = CXStartCallAction(call: uuid, handle: CXHandle(type: .generic, value: request.name))
        transact(action)
    }

    private func transact(_ action: CXCallAction) {
        let id = action.callUUID
        controller.request(CXTransaction(action: action)) { error in
            Task { @MainActor in
                if error != nil, self.systemID == id { self.finish(error: .connection) }
            }
        }
    }

    func end() {
        guard let systemID else { finish(); return }
        transact(CXEndCallAction(call: systemID))
    }

    func toggleMute() {
        if let systemID { transact(CXSetMutedCallAction(call: systemID, muted: !muted)) }
    }

    private func expire(after seconds: Int, error: CallFailure? = nil) {
        timeout?.cancel()
        timeout = Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            finish(error: error, reason: .unanswered)
        }
    }

    private func finish(error: CallFailure? = nil, reason: CXCallEndedReason = .remoteEnded, report: Bool = true) {
        timeout?.cancel()
        answer?.fail()
        answer = nil
        if let systemID, report { provider.reportCall(with: systemID, endedAt: Date(), reason: reason) }
        disconnect()
        systemID = nil
        request = nil
        wake = nil
        incoming = false
        connectedAt = nil
        muted = false
        ready = false
        ringing = false
        compact = false
        failure = error?.rawValue
        listen()
    }

    private func connect(identity: NostrIdentity, outgoing: BotCallRequest? = nil) {
        disconnect()
        let link = CallSocket(identity: identity, endpoint: outgoing?.endpoint ?? BotCallRequest.peerEndpoint)
        wire = link
        reader = Task {
            do {
                try await link.handshake(outgoing: outgoing, transcript: transcript, wake: wake)
                while !Task.isCancelled {
                    guard let frame = try await link.receive() as? [String: Any],
                          let op = frame["type"] as? String else { throw CallFailure.invalid }
                    guard wire === link else { return }
                    try await handle(frame, op: op, link: link, outgoing: outgoing)
                }
            } catch {
                guard wire === link else { return }
                if systemID != nil {
                    let failure = error as? CallFailure ?? (outgoing == nil ? .connection : .offline)
                    finish(error: request == nil ? nil : failure, reason: .failed)
                } else {
                    disconnect()
                    retry = Task {
                        do { try await Task.sleep(for: .seconds(10)) } catch { return }
                        listen()
                    }
                }
            }
        }
    }

    private func handle(_ frame: [String: Any], op: String, link: CallSocket, outgoing: BotCallRequest?) async throws {
        if op == "ended", frame["id"] as? String == link.id { finish(); return }
        if op == "ice", outgoing == nil, !link.acceptance.isEmpty, link.servers == nil,
           frame["id"] as? String == link.id, let ice = frame["ice"] as? [[String: String]] {
            link.servers = ice
            return
        }
        let (event, msg) = try link.verified(frame, op: op)
        switch op {
        case "call":
            guard outgoing == nil, wake == nil || frame["wake"] as? String == wake else { throw CallFailure.invalid }
            guard let model else { throw CallFailure.invalid }
            while model.isLoading { try await Task.sleep(for: .milliseconds(100)) }
            guard wire === link, model.identityPublicKey == link.identity.publicKeyHex,
                  model.isAccountActive, !model.isDirectMessagePeerBlocked(event.publicKey),
                  model.nip17InboxRelayURLs.isEmpty || model.incomingCallIdentity != nil,
                  let id = msg["id"] else { throw CallFailure.invalid }
            link.peer = event.publicKey
            link.id = id
            let name = model.nostrContact(publicKey: link.peer)?.displayName ?? "Unknown · \(link.peer.prefix(8))…\(link.peer.suffix(6))"
            request = BotCallRequest(endpoint: link.endpoint, bot: link.peer, identity: link.identity, name: name, isPeer: true)
            relayOnly = UserDefaults.standard.bool(forKey: "taskify.calls.relayOnly")
            ringing = true
            status = "Incoming call"
            if let systemID {
                provider.reportCall(with: systemID, updated: updateForCaller(name))
                expire(after: 30)
                acceptIfReady()
            } else { ring(name: name, completion: {}) }
        case "answer":
            guard outgoing != nil, let sdp = msg["sdp"] else { throw CallFailure.invalid }
            try await link.media.answer(sdp)
        case "accept", "offer":
            let offer: String?
            if let outgoing {
                guard op == "accept", !outgoing.isPeer || msg["peer"] == "v1",
                      let ice = frame["ice"] as? [[String: String]] else { throw CallFailure.invalid }
                link.acceptance = event.id
                link.servers = ice
                offer = nil
            } else {
                guard op == "offer", let sdp = msg["sdp"] else { throw CallFailure.invalid }
                offer = sdp
            }
            guard negotiation == nil, let servers = link.servers else { throw CallFailure.invalid }
            status = "Connecting audio…"
            expire(after: 40, error: .connection)
            link.media.onState = { [weak self, weak link] state in
                Task { @MainActor in
                    guard let self, let link, self.wire === link else { return }
                    if state == .failed { self.finish(error: .connection, reason: .failed) }
                    if state == .connected {
                        self.timeout?.cancel()
                        if self.connectedAt == nil, let uuid = self.systemID, !self.incoming {
                            self.provider.reportOutgoingCall(with: uuid, connectedAt: Date())
                        }
                        self.connectedAt = self.connectedAt ?? Date()
                        self.status = "Connected"
                    }
                    if state == .disconnected { self.status = "Reconnecting…" }
                }
            }
            // Keep reading hangups while WebRTC gathers candidates. Closing the
            // socket cancels this work and immediately releases the microphone.
            negotiation = Task {
                guard wire === link else { return }
                do {
                    let local = try await link.media.negotiate(servers: servers, relayOnly: relayOnly,
                                                               offer: offer, muted: muted)
                    guard wire === link else { return }
                    try await link.send(offer == nil ? "offer" : "answer", ["sdp": local, "accept": link.acceptance])
                } catch {
                    if wire === link { finish(error: error as? CallFailure ?? .connection, reason: .failed) }
                }
            }
        default: throw CallFailure.invalid
        }
    }

    private func updateForCaller(_ name: String) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: name)
        update.localizedCallerName = name
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        return update
    }

    private func ring(name: String, completion: @escaping () -> Void) {
        let id = UUID()
        systemID = id
        incoming = true
        expire(after: 35)
        provider.reportNewIncomingCall(with: id, update: updateForCaller(name)) { error in
            Task { @MainActor in
                if self.systemID == id && error != nil { self.finish(report: false) }
                completion()
            }
        }
    }

    func answerInApp() {
        if let systemID, incoming, answer == nil { transact(CXAnswerCallAction(call: systemID)) }
    }

    private func acceptIfReady() {
        guard let action = answer, let request, let link = wire, link.acceptance.isEmpty,
              action.callUUID == systemID else { return }
        ringing = false
        status = "Answering…"
        Task {
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard wire === link, answer === action else { return }
            guard allowed else { finish(error: .microphone); return }
            guard model?.isDirectMessagePeerBlocked(request.bot) == false,
                  model?.identityPublicKey == request.identity.publicKeyHex else { finish(); return }
            do {
                try NativeCallMedia.configureAudio()
                try await link.send("accept", ["peer": "v1"])
                guard wire === link else { return }
                answer = nil
                action.fulfill()
                expire(after: 40, error: .connection)
                status = "Connecting audio…"
            } catch {
                if wire === link { finish(error: .connection) }
            }
        }
    }
}

extension NativeCallController: @preconcurrency PKPushRegistryDelegate {
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        guard type == .voIP else { return }
        token = pushCredentials.token.hexString
        if let identity = model?.incomingCallIdentity { registerToken(identity: identity, force: true) }
    }

    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        token = nil
        registerToken(identity: nil)
    }

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload,
                      for type: PKPushType, completion: @escaping () -> Void) {
        // Report immediately, even on a cold launch. A stale or busy wake
        // cannot attach to another call or replace an established session.
        guard systemID == nil, request == nil,
              let info = payload.dictionaryPayload["taskify"] as? [String: String],
              info["type"] == "call", let nonce = info["wake"], CallSignal.isToken(nonce) else {
            let id = UUID()
            provider.reportNewIncomingCall(with: id, update: updateForCaller("Taskify")) { _ in
                Task { @MainActor in
                    self.provider.reportCall(with: id, endedAt: Date(), reason: .unanswered)
                    completion()
                }
            }
            return
        }
        wake = nonce
        ring(name: "Taskify", completion: completion)
        guard let identity = try? KeychainIdentityStore().load(), let model,
              model.isLoading || model.identityPublicKey == identity.publicKeyHex else {
            finish(reason: .failed)
            return
        }
        expire(after: 12)
        connect(identity: identity)
    }
}

extension NativeCallController: @preconcurrency CXProviderDelegate {
    func providerDidReset(_ provider: CXProvider) {
        finish(report: false)
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard let request, action.callUUID == systemID, !incoming else { action.fail(); return }
        Task {
            let allowed = await AVAudioApplication.requestRecordPermission()
            guard action.callUUID == systemID else { action.fail(); return }
            guard allowed else { action.fail(); finish(error: .microphone); return }
            do { try NativeCallMedia.configureAudio() }
            catch { action.fail(); finish(error: .connection); return }
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
            provider.reportCall(with: action.callUUID, updated: updateForCaller(request.name))
            connect(identity: request.identity, outgoing: request)
            expire(after: 40, error: .offline)
            action.fulfill()
        }
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard action.callUUID == systemID, incoming, answer == nil, wire?.acceptance.isEmpty == true
        else { action.fail(); return }
        answer = action
        acceptIfReady()
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard action.callUUID == systemID else { action.fail(); return }
        finish(report: false)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard action.callUUID == systemID else { action.fail(); return }
        muted = action.isMuted
        wire?.media.mute(muted)
        action.fulfill()
    }

    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        if (action as? CXCallAction)?.callUUID == systemID { finish(error: .connection) }
    }

    func provider(_ provider: CXProvider, didActivate session: AVAudioSession) {
        NativeCallMedia.activate(session, enabled: true)
    }

    func provider(_ provider: CXProvider, didDeactivate session: AVAudioSession) {
        NativeCallMedia.activate(session, enabled: false)
    }
}
