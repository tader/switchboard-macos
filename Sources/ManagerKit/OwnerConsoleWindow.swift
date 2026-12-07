import AppKit
import WebKit

struct OwnerConsoleBootstrap {
    let windowID: String
    let origin: URL
    let challenge: String
    let expiresAt: Date

    init?(windowID: String, origin: String, challenge: String, expiresAt: Date, now: Date = Date()) {
        guard !windowID.isEmpty, !challenge.isEmpty, expiresAt > now,
              let components = URLComponents(string: origin),
              components.scheme == "http", components.host == "127.0.0.1",
              let port = components.port, (1...65535).contains(port),
              components.user == nil, components.password == nil, components.path.isEmpty,
              components.query == nil, components.fragment == nil,
              origin == "http://127.0.0.1:\(port)", let url = components.url else { return nil }
        self.windowID = windowID
        self.origin = url
        self.challenge = challenge
        self.expiresAt = expiresAt
    }

    func allowsNavigation(to url: URL) -> Bool {
        url.scheme == origin.scheme && url.host == origin.host && url.port == origin.port
            && url.user == nil && url.password == nil
    }
}

@MainActor
final class OwnerConsoleWindow: NSObject, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    private let window: NSWindow
    private let webView: WKWebView
    private let bootstrap: OwnerConsoleBootstrap
    private static let proofHandler = "switchboardOwnerProof"
    private var proofRequested = false
    private var onClose: ((String) -> Void)?

    init(bootstrap: OwnerConsoleBootstrap, onClose: @escaping (String) -> Void) {
        self.bootstrap = bootstrap
        self.onClose = onClose
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: config)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Switchboard Private Console"
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.delegate = self
        webView.navigationDelegate = self
        webView.configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: Self.proofHandler)
    }

    func bringForward() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func show() {
        guard onClose != nil, bootstrap.expiresAt > Date() else {
            close()
            return
        }
        webView.load(URLRequest(url: bootstrap.origin))
        window.center()
        bringForward()
    }

    func close() {
        invalidate()
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        invalidate()
    }

    private func invalidate() {
        let callback = onClose
        onClose = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.proofHandler, contentWorld: .page)
        webView.stopLoading()
        webView.navigationDelegate = nil
        window.contentView = nil
        callback?(bootstrap.windowID)
    }

    func userContentController(_ controller: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        let frame = message.frameInfo
        let caller = frame.securityOrigin
        guard onClose != nil, !proofRequested, bootstrap.expiresAt > Date(),
              message.name == Self.proofHandler, message.webView === webView, frame.isMainFrame,
              caller.protocol == bootstrap.origin.scheme, caller.host == bootstrap.origin.host,
              caller.port == bootstrap.origin.port,
              let binding = message.body as? String, Self.isProofToken(binding) else {
            replyHandler(nil, "Private console authorization unavailable")
            return
        }
        proofRequested = true
        Task { @MainActor in
            do {
                let result = try await webView.callAsyncJavaScript(
                    """
                    if (location.origin !== expectedOrigin || window.top !== window) return false;
                    const response = await fetch('/api/owner-console/desktop-proof', {
                        method: 'POST', credentials: 'omit', redirect: 'error',
                        headers: {
                            'X-Switchboard-Owner-Proof': challenge,
                            'X-Switchboard-Owner-Binding': binding
                        }
                    });
                    return response.status === 204;
                    """,
                    arguments: ["expectedOrigin": bootstrap.origin.absoluteString,
                                "challenge": bootstrap.challenge, "binding": binding],
                    in: frame, contentWorld: .defaultClient
                )
                if result as? Bool == true { replyHandler(true, nil) }
                else { replyHandler(nil, "Private console authorization failed") }
            } catch {
                replyHandler(nil, "Private console authorization failed")
            }
        }
    }

    private static func isProofToken(_ value: String) -> Bool {
        value.utf8.count == 43 && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, action.targetFrame?.isMainFrame == true,
              bootstrap.allowsNavigation(to: url) else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard let url = response.response.url, response.isForMainFrame,
              bootstrap.allowsNavigation(to: url), response.canShowMIMEType else { return .cancel }
        return .allow
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        close()
    }
}
