#if os(iOS) || os(macOS)
import SwiftUI
import WebKit

public struct BotCallButton: View {
    let endpoint: String
    let bot: String
    let identity: NostrIdentity
    @State private var showing = false

    public init(endpoint: String, bot: String, identity: NostrIdentity) {
        self.endpoint = endpoint
        self.bot = bot
        self.identity = identity
    }

    public var body: some View {
        Button { showing = true } label: {
            Image(systemName: "phone.fill").frame(width: 34, height: 40)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Call bot")
        .sheet(isPresented: $showing) {
            CallPage(endpoint: endpoint, bot: bot, identity: identity, dismiss: { showing = false })
                .frame(minWidth: 300, minHeight: 380)
                .presentationDetents([.medium, .large])
        }
    }
}

#if os(iOS)
private typealias CallRepresentable = UIViewRepresentable
#else
private typealias CallRepresentable = NSViewRepresentable
#endif

private struct CallPage: CallRepresentable {
    let endpoint: String
    let bot: String
    let identity: NostrIdentity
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
        guard let url = Bundle.module.url(forResource: "call", withExtension: "js", subdirectory: "CallAssets"),
              let script = try? String(contentsOf: url, encoding: .utf8),
              let params = try? JSONEncoder().encode(["endpoint": endpoint, "bot": bot, "account": identity.publicKeyHex])
        else {
            view.loadHTMLString("Voice calling is unavailable.", baseURL: nil)
            return view
        }
        // Use only bundled script and a nonpersistent, secure origin. Never load a relay page.
        view.loadHTMLString("""
          <meta name="viewport" content="width=device-width,initial-scale=1">
          <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; media-src blob:; connect-src \(endpoint)">
          <body style="background:#101e30;margin:0"><script>
          \(script.replacingOccurrences(of: "export function mountCall", with: "function mountCall"))
          const bridge = msg => webkit.messageHandlers.call.postMessage(msg);
          window.endCall = mountCall(document.body, {
            ...\(String(decoding: params, as: UTF8.self)),
            sign: content => bridge({content}), verify: event => bridge({event}),
            dismiss: () => bridge({dismiss:true})
          });
          </script></body>
          """, baseURL: URL(string: "https://voice.taskify.invalid/"))
        return view
    }

    @MainActor final class Bridge: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
        let page: CallPage
        init(page: CallPage) { self.page = page }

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
                if body["dismiss"] as? Bool == true {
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
