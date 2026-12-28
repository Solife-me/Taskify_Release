#if os(iOS) || os(macOS)
import AVFoundation
import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#endif
import TaskifyWatchShared

/// A wake notification contains no identity or permission to use audio.
/// Establish the caller from the signed frame on the authenticated socket.
public enum CallSignal {
    public static func isToken(_ value: String) -> Bool {
        value.utf8.count == 64 && value.allSatisfy(\.isHexDigit)
    }

    public static func verify(_ event: NostrEvent, operation: String, account: String,
                              endpoint: String, peer: String, callID: String,
                              acceptance: String, now: Date = Date()) -> [String: String]? {
        guard event.kind == 20078, event.publicKey != account,
              abs(now.timeIntervalSince1970 - Double(event.createdAt)) <= 60, event.verify(),
              let msg = try? JSONDecoder().decode([String: String].self, from: Data(event.content.utf8)),
              msg["op"] == operation, msg["endpoint"] == endpoint, msg["to"] == account,
              let id = msg["id"], isToken(id) else { return nil }
        if operation == "call" {
            return peer.isEmpty && callID.isEmpty && msg["peer"] == "v1" ? msg : nil
        }
        guard event.publicKey == peer, id == callID else { return nil }
        switch operation {
        case "accept": return acceptance.isEmpty ? msg : nil
        case "offer", "answer":
            guard !acceptance.isEmpty, msg["accept"] == acceptance,
                  msg["sdp"]?.contains("a=fingerprint:") == true else { return nil }
            return msg
        default: return nil
        }
    }
}

/// The workspace retains this identity and endpoint across navigation and resizing.
public struct BotCallRequest: Identifiable {
    public static let peerEndpoint = "wss://voice.solife.me/v1"

    public static func supportsCalls(advertisedInbox: [String]) -> Bool {
        TaskifyRelayURL.normalizedList(advertisedInbox).contains(TaskifyFirstPartyRelays.pushRelayURL)
    }

    public let id = UUID()
    public let isPeer: Bool
    public let endpoint: String
    public let bot: String
    public let identity: NostrIdentity
    public let name: String

    public init(endpoint: String, bot: String, identity: NostrIdentity, name: String, isPeer: Bool = false) {
        self.isPeer = isPeer
        self.endpoint = endpoint
        self.bot = bot
        self.identity = identity
        self.name = name
    }
}

private struct ActiveBotCallKey: EnvironmentKey {
    static let defaultValue: Binding<BotCallRequest?> = .constant(nil)
}

public extension EnvironmentValues {
    var activeBotCall: Binding<BotCallRequest?> {
        get { self[ActiveBotCallKey.self] }
        set { self[ActiveBotCallKey.self] = newValue }
    }
}

public extension View {
    func botCallHost(account: String, incomingIdentity: NostrIdentity?, callerName: @escaping (String) -> String?,
                     accent: Color = .blue, accentOn: Color = .black) -> some View {
        modifier(BotCallHost(account: account, incomingIdentity: incomingIdentity, callerName: callerName,
                             accent: accent, accentOn: accentOn))
    }
}

private struct BotCallHost: ViewModifier {
    let account: String
    let incomingIdentity: NostrIdentity?
    let callerName: (String) -> String?
    let accent: Color
    let accentOn: Color
    @State private var call: BotCallRequest?
    @State private var compact = false

    // The idle listener and the answering UI must share the same WebKit page and socket.
    private var page: BotCallRequest? {
        if let call { return call.identity.publicKeyHex == account ? call : nil }
        guard let identity = incomingIdentity, identity.publicKeyHex == account else { return nil }
        return BotCallRequest(endpoint: BotCallRequest.peerEndpoint, bot: "", identity: identity, name: "", isPeer: true)
    }

    func body(content: Content) -> some View {
        content
            .environment(\.activeBotCall, $call)
            .accessibilityHidden(call != nil && !compact)
            .padding(.top, call != nil && compact ? 64 : 0)
            .overlay {
                if let request = page {
                    ZStack {
                        if call != nil && !compact {
                            Color.black.opacity(0.48).ignoresSafeArea()
                                .onTapGesture { }
                        }
                        CallPage(endpoint: request.endpoint, bot: request.bot, identity: request.identity,
                                 name: request.name, isPeer: request.isPeer, accent: accent, accentOn: accentOn,
                                 present: { peer in
                            guard call == nil, let name = callerName(peer) else { return nil }
                            #if os(macOS)
                            if !NSApp.isActive { NSApp.requestUserAttention(.criticalRequest) }
                            #endif
                            call = request
                            return name
                        }, resize: { value in
                            if call?.id == request.id { compact = value }
                        }, dismiss: {
                            guard call?.id == request.id else { return }
                            call = nil
                            compact = false
                        })
                        .id(request.bot.isEmpty ? account : request.id.uuidString)
                        .frame(maxWidth: 440, maxHeight: compact ? 56 : 396)
                        .clipShape(RoundedRectangle(cornerRadius: compact ? 20 : 28))
                        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                        .padding(.horizontal, compact ? 6 : 12)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: compact ? .top : .center)
                    }
                    .opacity(call == nil ? 0 : 1)
                    .allowsHitTesting(call != nil)
                    .accessibilityHidden(call == nil)
                }
            }
            .onChange(of: account) { _, _ in
                call = nil
                compact = false
            }
    }
}

#if os(iOS)
private typealias CallRepresentable = UIViewRepresentable
#else
private typealias CallRepresentable = NSViewRepresentable
#endif

@MainActor
enum BotCallCapture {
    static func decide(mainFrame: Bool, type: WKMediaCaptureType, scheme: String, host: String,
                       port: Int, status: AVAuthorizationStatus,
                       requestAccess: () async -> Bool) async -> WKPermissionDecision {
        guard mainFrame, type == .microphone, scheme == "https", host == "voice.taskify.invalid",
              port == 0 || port == 443 else { return .deny }
        switch status {
        case .authorized: return .grant
        case .notDetermined: return await requestAccess() ? .grant : .deny
        default: return .deny
        }
    }
}

private struct CallPage: CallRepresentable {
    let endpoint: String
    let bot: String
    let identity: NostrIdentity
    let name: String
    let isPeer: Bool
    let accent: Color
    let accentOn: Color
    let present: (String) -> String?
    let resize: (Bool) -> Void
    let dismiss: () -> Void

    func makeCoordinator() -> Bridge { Bridge(page: self) }

    #if os(iOS)
    func makeUIView(context: Context) -> WKWebView { build(context) }
    func updateUIView(_ view: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: Bridge) { teardown(view) }
    #else
    func makeNSView(context: Context) -> WKWebView { build(context) }
    func updateNSView(_ view: WKWebView, context: Context) {}
    static func dismantleNSView(_ view: WKWebView, coordinator: Bridge) { teardown(view) }
    #endif

    static func teardown(_ view: WKWebView) {
        view.configuration.userContentController.removeAllScriptMessageHandlers()
        view.evaluateJavaScript("window.endCall?.()")
        view.loadHTMLString("", baseURL: nil)
    }

    private func build(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #elseif os(macOS)
        // The hidden call page owns the authenticated listener and live audio.
        config.preferences.inactiveSchedulingPolicy = .none
        #endif
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "call")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        guard let url = Bundle.module.url(forResource: "call", withExtension: "js", subdirectory: "CallAssets"),
              let script = try? String(contentsOf: url, encoding: .utf8),
              let params = try? JSONEncoder().encode(["endpoint": endpoint, "bot": bot, "account": identity.publicKeyHex, "name": name])
        else {
            view.loadHTMLString("""
                <meta name="viewport" content="width=device-width,initial-scale=1">
                <p>Voice calling is unavailable.</p>
                <button onclick="webkit.messageHandlers.call.postMessage({dismiss:true})">Close</button>
                """, baseURL: nil)
            return view
        }
        func cssColor(_ color: Color) -> String {
            let rgb = color.resolve(in: context.environment)
            return "rgb(\(rgb.red * 255) \(rgb.green * 255) \(rgb.blue * 255))"
        }
        // Use only bundled script and a nonpersistent, secure origin. Never load a relay page.
        view.loadHTMLString("""
          <meta name="viewport" content="width=device-width,initial-scale=1">
          <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; media-src blob:; connect-src \(endpoint)">
          <body style="background:#27272b;margin:0;--accent:\(cssColor(accent));--accent-on:\(cssColor(accentOn))">
          <style>body > [data-call-panel] { min-height: 100vh }</style>
          <script>
          \(script.replacingOccurrences(of: "export function ", with: "function "))
          const bridge = msg => webkit.messageHandlers.call.postMessage(msg);
          window.endCall = \(bot.isEmpty ? "listenForCalls" : "mountCall")(document.body, {
            peer: \(isPeer), auth: nonce => bridge({nonce}), present: caller => bridge({caller}),
            ...\(String(decoding: params, as: UTF8.self).replacingOccurrences(of: "<", with: "\\u003c")),
            sign: content => bridge({content}), verify: event => bridge({event}),
            resize: compact => bridge({compact}), dismiss: () => bridge({dismiss:true})
          });
          </script></body>
          """, baseURL: URL(string: "https://voice.taskify.invalid/"))
        return view
    }

    @MainActor final class Bridge: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate, WKUIDelegate {
        let page: CallPage
        private var verifiedCaller: String?
        private var incomingID: String?
        init(page: CallPage) { self.page = page }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { page.dismiss() }

        // Use the app's system permission only for the bundled call page. Never
        // persist a web grant or allow capture by a subframe, relay or camera.
        func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                     initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
            await BotCallCapture.decide(
                mainFrame: frame.isMainFrame, type: type, scheme: origin.protocol, host: origin.host,
                port: origin.port, status: AVCaptureDevice.authorizationStatus(for: .audio)
            ) {
                let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                return allowed && webView.window != nil
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let url = action.request.url?.absoluteString
            decisionHandler(url == "about:blank" || url == "https://voice.taskify.invalid/" ? .allow : .cancel)
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else {
                replyHandler(nil, "Invalid frame")
                return
            }
            do {
                if let compact = body["compact"] as? Bool {
                    page.resize(compact)
                    replyHandler(true, nil)
                } else if body["dismiss"] as? Bool == true {
                    verifiedCaller = nil
                    incomingID = nil
                    page.dismiss()
                    replyHandler(true, nil)
                } else if page.bot.isEmpty, let caller = body["caller"] as? String, caller == verifiedCaller {
                    replyHandler(page.present(caller) ?? "", nil)
                } else if page.bot.isEmpty, let nonce = body["nonce"] as? String,
                          nonce.utf8.count == 64, nonce.allSatisfy(\.isHexDigit) {
                    let event = try NostrEvent.signed(privateKey: page.identity.privateKey,
                        createdAt: Int(Date().timeIntervalSince1970), kind: 22242,
                        tags: [["relay", page.endpoint], ["challenge", nonce]], content: "")
                    replyHandler(try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)), nil)
                } else if let content = body["content"] as? String, content.utf8.count < 60000,
                          let request = try JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: String],
                          request["endpoint"] == page.endpoint, let op = request["op"] {
                    let permitted = page.bot.isEmpty
                        ? op == "register" || (verifiedCaller != nil && request["to"] == verifiedCaller &&
                            request["id"] == incomingID && ["accept", "answer"].contains(op))
                        : request["to"] == page.bot && ["call", "offer"].contains(op)
                    guard permitted else { return replyHandler(nil, "Invalid call operation") }
                    let event = try NostrEvent.signed(privateKey: page.identity.privateKey,
                        createdAt: Int(Date().timeIntervalSince1970), kind: 20078, tags: [], content: content)
                    replyHandler(try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)), nil)
                } else if let raw = body["event"] as? [String: Any] {
                    let event = try JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: raw))
                    guard event.kind == 20078, event.verify() else { return replyHandler(false, nil) }
                    if page.bot.isEmpty,
                       let request = try JSONSerialization.jsonObject(with: Data(event.content.utf8)) as? [String: String],
                       request["op"] == "call", request["endpoint"] == page.endpoint,
                       request["to"] == page.identity.publicKeyHex, request["peer"] == "v1",
                       let id = request["id"] {
                        verifiedCaller = event.publicKey
                        incomingID = id
                    }
                    replyHandler(event.publicKey == (page.bot.isEmpty ? verifiedCaller : page.bot), nil)
                } else {
                    replyHandler(nil, "Invalid call request")
                }
            } catch { replyHandler(nil, "Invalid call signal") }
        }
    }
}
#endif
