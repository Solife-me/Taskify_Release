#if os(iOS) || os(macOS)
import AVFoundation
import SwiftUI
import WebKit

/// The workspace owns a single page for the lifetime of the WebRTC session.
/// Navigating, popping the conversation or resizing the panel must never reload it.
public struct BotCallRequest: Identifiable {
    public let id = UUID()
    let endpoint: String
    let bot: String
    let identity: NostrIdentity
    let name: String

    public init(endpoint: String, bot: String, identity: NostrIdentity, name: String) {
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
    func botCallHost(account: String, accent: Color = .blue, accentOn: Color = .black) -> some View {
        modifier(BotCallHost(account: account, accent: accent, accentOn: accentOn))
    }
}

private struct BotCallHost: ViewModifier {
    let account: String
    let accent: Color
    let accentOn: Color
    @State private var call: BotCallRequest?
    @State private var compact = false

    func body(content: Content) -> some View {
        content
            .environment(\.activeBotCall, $call)
            .accessibilityHidden(call != nil && !compact)
            // Reserve space outside the tab view, including custom chat headers.
            .padding(.top, call != nil && compact ? 64 : 0)
            .overlay {
                if let request = call, request.identity.publicKeyHex == account {
                    ZStack {
                        if !compact {
                            Color.black.opacity(0.48).ignoresSafeArea()
                                .onTapGesture { } // Only explicit call controls may hang up.
                        }
                        CallPage(endpoint: request.endpoint, bot: request.bot, identity: request.identity,
                                 name: request.name, accent: accent, accentOn: accentOn, resize: { value in
                            if call?.id == request.id { compact = value }
                        }, dismiss: {
                            guard call?.id == request.id else { return }
                            call = nil
                            compact = false
                        })
                        .id(request.id)
                        .frame(maxWidth: 440, maxHeight: compact ? 56 : 396)
                        .clipShape(RoundedRectangle(cornerRadius: compact ? 20 : 28))
                        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                        .padding(.horizontal, compact ? 6 : 12)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: compact ? .top : .center)
                    }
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
    let accent: Color
    let accentOn: Color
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
          \(script.replacingOccurrences(of: "export function mountCall", with: "function mountCall"))
          const bridge = msg => webkit.messageHandlers.call.postMessage(msg);
          window.endCall = mountCall(document.body, {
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
                    page.dismiss()
                    replyHandler(true, nil)
                } else if let content = body["content"] as? String, content.utf8.count < 60000,
                          let request = try JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: String],
                          request["endpoint"] == page.endpoint, request["to"] == page.bot,
                          ["call", "offer"].contains(request["op"] ?? "") {
                    let event = try NostrEvent.signed(privateKey: page.identity.privateKey,
                        createdAt: Int(Date().timeIntervalSince1970), kind: 20078, tags: [], content: content)
                    replyHandler(try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)), nil)
                } else if let raw = body["event"] as? [String: Any] {
                    let event = try JSONDecoder().decode(NostrEvent.self, from: JSONSerialization.data(withJSONObject: raw))
                    replyHandler(event.kind == 20078 && event.publicKey == page.bot && event.verify(), nil)
                } else {
                    replyHandler(nil, "Invalid call request")
                }
            } catch { replyHandler(nil, "Invalid call signal") }
        }
    }
}
#endif
