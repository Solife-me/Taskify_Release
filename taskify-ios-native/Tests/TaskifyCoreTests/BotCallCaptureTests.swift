#if os(iOS) || os(macOS)
import AVFoundation
import Testing
import WebKit
@testable import TaskifyCore

@MainActor
struct BotCallCaptureTests {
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
