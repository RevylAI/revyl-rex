import AppKit
import WebKit

/// Takes the keyboard when clicked, so a sign-in form can be typed into.
final class WebPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, !isKeyWindow { makeKey() }
        super.sendEvent(event)
    }
}

/// A Revyl web page (session replay, Atlas) over a Rex pane. The pages share one persistent
/// sign-in, kept only for revyl-rex, so the person signs in to Revyl once.
@MainActor
final class WebApp: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate {
    static let store = UUID(uuidString: "7D3F2A9E-0B6C-4E1A-9C55-2F4E8B1D6A30")!

    let url: URL
    let title: String
    /// The pane's arguments when it shows a session, so `s` can switch to the bare stream.
    let stream: [String]?
    let pane: Pane
    let rex: RexHost?
    let panel: NSPanel
    let web: WKWebView
    var signals: [DispatchSourceSignal] = []
    var state = "loading"
    var quitting = false

    init(url: URL, title: String, stream: [String]? = nil) throws {
        self.url = url
        self.title = title
        self.stream = stream
        pane = try Pane()
        rex = RexHost()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: Self.store)
        config.mediaTypesRequiringUserActionForPlayback = []
        // Revyl's player takes Safari's playback path only for a Safari user agent; without it
        // Android's stream never shows its first frame.
        config.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        web = WKWebView(frame: .zero, configuration: config)
        panel = WebPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = web
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        pane.onKey = { [unowned self] in key($0) }
        pane.onResize = { [unowned self] in redraw() }
        pane.start()
        pane.status("working", "Opening \(title)")
        for s in [SIGINT, SIGTERM, SIGHUP] {
            signal(s, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: s, queue: .main)
            source.setEventHandler { [unowned self] in quit() }
            source.resume()
            signals.append(source)
        }
        rex?.onChange = { [unowned self] in follow() }
        rex?.start()
        rex?.setLabel(title)
        Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [unowned self] _ in follow() }
        web.load(URLRequest(url: url))
        redraw()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let signIn = stream == nil ? "Sign in to Revyl in this pane, once." : "Sign in to Revyl in this pane once, or press s for the stream only."
        state = webView.url?.path.hasPrefix("/login") == true ? signIn : "ready"
        pane.status(state == "ready" ? "idle" : "attention", title)
        redraw()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        state = "failed: \(error.localizedDescription)"
        redraw()
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let target = navigationAction.request.url {
            if stream != nil, target.scheme == "https" { NSWorkspace.shared.open(target) } else { webView.load(URLRequest(url: target)) }
        }
        return nil
    }

    func key(_ k: Pane.Key) {
        if case .interrupt = k { return quit() }
        guard case .char(let c) = k else { return }
        switch c {
        case "q": quit()
        case "r": web.reload()
        case "b": web.goBack()
        case "o": if let current = web.url { NSWorkspace.shared.open(Self.dashboardURL(current)) }
        case "s": if stream != nil { switchToStream() }
        default: break
        }
    }

    /// The dashboard page behind a workspace page, which is its chromeless copy.
    static func dashboardURL(_ url: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.path.hasPrefix("/workspace/") else { return url }
        parts.path.removeFirst("/workspace".count)
        return parts.url ?? url
    }

    func switchToStream() {
        guard let stream else { return }
        panel.orderOut(nil)
        rex?.stop()
        pane.restore()
        setenv("REVYL_REX_VIEW", "stream", 1)
        let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
        var cargs = ([path] + stream).map { strdup($0) } + [nil]
        execv(path, &cargs)
        fail("could not switch to the stream view")
    }

    func redraw() {
        let lines = state == "ready" ? [] : ["", title, "", state == "loading" ? "Loading…" : state]
        let keys = stream == nil ? "r reload · b back · o open in browser · q quit" : "s stream only · r reload · b back · o open in browser · q quit"
        pane.draw(lines: lines, status: "\(title) · \(keys)")
    }

    func follow() {
        guard let rex, rex.placement.shown, let window = rex.window() else {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        var body = rex.body(in: window.bounds)
        if pane.rows > 2 { body.size.height -= 2 * body.height / CGFloat(pane.rows) }
        guard body.width > 40, body.height > 40 else { panel.orderOut(nil); return }
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let frame = NSRect(x: body.minX.rounded(), y: (primary - body.maxY).rounded(), width: body.width.rounded(), height: body.height.rounded())
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid || panel.isKeyWindow {
            panel.level = .floating
            if !panel.isVisible { panel.orderFrontRegardless() }
        } else {
            panel.level = .normal
            panel.order(.above, relativeTo: window.number)
        }
    }

    func quit() {
        guard !quitting else { return }
        quitting = true
        panel.orderOut(nil)
        rex?.stop()
        pane.restore()
        exit(0)
    }
}

