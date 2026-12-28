import AVFoundation
import WebRTC

/// Audio belongs to CallKit. Creating a track must never start the microphone
/// while the phone is still ringing or another system call owns the session.
final class NativeCallMedia: NSObject, RTCPeerConnectionDelegate {
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory()
    }()
    private var connection: RTCPeerConnection?
    private var track: RTCAudioTrack?
    var onState: ((RTCPeerConnectionState) -> Void)?

    static func configureAudio() throws {
        let session = RTCAudioSession.sharedInstance()
        session.useManualAudio = true
        session.lockForConfiguration()
        defer { session.unlockForConfiguration() }
        try session.setCategory(.playAndRecord, with: [.allowBluetoothHFP])
        try session.setMode(.voiceChat)
    }

    static func activate(_ session: AVAudioSession, enabled: Bool) {
        let rtc = RTCAudioSession.sharedInstance()
        if enabled { rtc.audioSessionDidActivate(session) }
        rtc.isAudioEnabled = enabled
        if !enabled { rtc.audioSessionDidDeactivate(session) }
    }

    func mute(_ muted: Bool) { track?.isEnabled = !muted }

    func close() {
        track?.isEnabled = false
        connection?.delegate = nil
        connection?.close()
        connection = nil
        track = nil
    }

    @MainActor
    func negotiate(servers: [[String: String]], relayOnly: Bool, offer: String?, muted: Bool) async throws -> String {
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.iceTransportPolicy = relayOnly ? .relay : .all
        configuration.iceServers = servers.compactMap { server in
            guard let url = server["urls"] else { return nil }
            return RTCIceServer(urlStrings: [url], username: server["username"], credential: server["credential"])
        }
        if relayOnly && !servers.contains(where: { $0["urls"]?.hasPrefix("turn") == true }) {
            throw CallFailure.noRelay
        }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = Self.factory.peerConnection(with: configuration, constraints: constraints, delegate: self)
        else { throw CallFailure.connection }
        connection = pc
        let mic = Self.factory.audioTrack(with: Self.factory.audioSource(with: constraints), trackId: "voice")
        track = mic
        mic.isEnabled = !muted
        guard pc.add(mic, streamIds: ["taskify"]) != nil else { throw CallFailure.connection }
        if let offer {
            try await pc.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offer))
        }
        let description: RTCSessionDescription
        if offer == nil { description = try await pc.offer(for: constraints) }
        else { description = try await pc.answer(for: constraints) }
        try await pc.setLocalDescription(description)
        // Both ends sign one complete, non-trickle SDP (including the ICE candidates).
        for _ in 0..<80 {
            if pc.iceGatheringState == .complete { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        guard connection === pc, let sdp = pc.localDescription?.sdp, sdp.contains("a=candidate:") else {
            throw CallFailure.connection
        }
        return sdp
    }

    func answer(_ sdp: String) async throws {
        guard let connection else { throw CallFailure.invalid }
        try await connection.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp))
    }

    func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCPeerConnectionState) { onState?(state) }
    func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCSignalingState) {}
    func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCIceConnectionState) {}
    func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
    func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
    func peerConnection(_ pc: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ pc: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ pc: RTCPeerConnection, didOpen channel: RTCDataChannel) {}
}
