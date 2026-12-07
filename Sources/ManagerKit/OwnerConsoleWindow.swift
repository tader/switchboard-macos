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
final class OwnerConsoleWindow: NSObject, NSWindowDelegate, WKNavigationDelegate {
    private let window: NSWindow
    private let webView: WKWebView
    private let bootstrap: OwnerConsoleBootstrap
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
    }

    func show() {
        guard onClose != nil, bootstrap.expiresAt > Date() else {
            close()
            return
        }
        webView.load(URLRequest(url: bootstrap.origin))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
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
        webView.stopLoading()
        webView.navigationDelegate = nil
        window.contentView = nil
        callback?(bootstrap.windowID)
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
