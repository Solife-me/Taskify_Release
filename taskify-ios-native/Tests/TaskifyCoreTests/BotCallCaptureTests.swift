#if os(iOS) || os(macOS)
import AVFoundation
import Testing
import WebKit
@testable import TaskifyCore

@MainActor
struct BotCallCaptureTests {
    @Test func onlyThePeersSignedPushInboxEnablesCalling() throws {
        let identity = try NostrIdentity(privateKey: Data(repeating: 7, count: 32))
        let listed = try NIP17InboxRelayPreference.event(identity: identity, relayURLs: ["wss://PUSH.solife.me/"], createdAt: 1)
        let removed = try NIP17InboxRelayPreference.event(identity: identity,
            relayURLs: ["wss://relay.solife.me", "wss://push.solife.me.example", "wss://push.solife.me/foo"], createdAt: 2)
        var forged = listed
        forged.createdAt = 3
        func eligible(_ events: [NostrEvent]) -> Bool {
            BotCallRequest.supportsCalls(advertisedInbox: NIP17InboxRelayResolver.relayURLs(
                from: events, recipientPublicKey: identity.publicKeyHex))
        }
        #expect(!eligible([]))
        #expect(eligible([listed]))
        #expect(!eligible([listed, removed, forged]))
    }

    @Test func nativeCallRequiresTheSignedPeerAndAcceptedSession() throws {
        let alice = try NostrIdentity(privateKey: Data(repeating: 9, count: 32))
        let bob = try NostrIdentity(privateKey: Data(repeating: 8, count: 32))
        let endpoint = BotCallRequest.peerEndpoint
        let id = String(repeating: "a", count: 64)
        let accepted = String(repeating: "b", count: 64)
        let now = Date(timeIntervalSince1970: 1000)
        func signal(_ op: String) throws -> NostrEvent {
            let content = ["op": op, "peer": "v1", "to": bob.publicKeyHex, "endpoint": endpoint,
                           "id": id, "accept": accepted, "sdp": "a=fingerprint:example"]
            return try NostrEvent.signed(privateKey: alice.privateKey, createdAt: 1000, kind: 20078,
                tags: [], content: String(decoding: JSONEncoder().encode(content), as: UTF8.self))
        }
        let invite = try signal("call")
        func caller(_ event: NostrEvent, at date: Date) -> Bool {
            CallSignal.verify(event, operation: "call", account: bob.publicKeyHex, endpoint: endpoint,
                              peer: "", callID: "", acceptance: "", now: date) != nil
        }
        #expect(caller(invite, at: now))
        #expect(!caller(invite, at: now.addingTimeInterval(61)))
        var forged = invite
        forged.signature = String(repeating: "0", count: 128)
        #expect(!caller(forged, at: now))
        let offer = try signal("offer")
        func valid(_ peer: String, _ call: String, _ accept: String) -> Bool {
            CallSignal.verify(offer, operation: "offer", account: bob.publicKeyHex, endpoint: endpoint,
                              peer: peer, callID: call, acceptance: accept, now: now) != nil
        }
        #expect(valid(alice.publicKeyHex, id, accepted))
        #expect(!valid(bob.publicKeyHex, id, accepted))
        #expect(!valid(alice.publicKeyHex, accepted, accepted))
        #expect(!valid(alice.publicKeyHex, id, ""))
        #expect(!valid(alice.publicKeyHex, id, id))
    }

    @Test func firstGrantAndSubsequentCalls() async {
        var prompts = 0
        for status in [AVAuthorizationStatus.notDetermined, .authorized, .authorized] {
            let result = await BotCallCapture.decide(mainFrame: true, type: .microphone, scheme: "https",
                host: "voice.taskify.invalid", port: 0, status: status) {
                prompts += 1
                return true
            }
            #expect(result == .grant)
        }
        #expect(prompts == 1)
    }

    @Test func denialIsRespectedWithoutPromptingAgain() async {
        var prompts = 0
        for status in [AVAuthorizationStatus.notDetermined, .denied, .restricted] {
            let result = await BotCallCapture.decide(mainFrame: true, type: .microphone, scheme: "https",
                host: "voice.taskify.invalid", port: 443, status: status) {
                prompts += 1
                return false
            }
            #expect(result == .deny)
        }
        #expect(prompts == 1)
    }

    @Test func onlyBundledMainFrameCanUseMicrophone() async {
        let trusted = "voice.taskify.invalid"
        let requests: [(Bool, WKMediaCaptureType, String, String, Int)] = [
            (false, .microphone, "https", trusted, 443),
            (true, .camera, "https", trusted, 443),
            (true, .cameraAndMicrophone, "https", trusted, 443),
            (true, .microphone, "http", trusted, 80),
            (true, .microphone, "https", "voice.solife.me", 443),
            (true, .microphone, "https", trusted, 8443),
        ]
        for (main, type, scheme, host, port) in requests {
            let result = await BotCallCapture.decide(mainFrame: main, type: type, scheme: scheme,
                host: host, port: port, status: .authorized) { true }
            #expect(result == .deny)
        }
    }
}
#endif
