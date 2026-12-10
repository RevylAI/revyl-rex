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
final class WebApp: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    static let store = UUID(uuidString: "7D3F2A9E-0B6C-4E1A-9C55-2F4E8B1D6A30")!
    static let maxReconnects = 5
    static let stallSeconds = 20.0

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
    /// How many times this pane has relaunched to reach the screen since it last showed it.
    var reconnects = Int(ProcessInfo.processInfo.environment["REVYL_REX_RECONNECTS"] ?? "") ?? 0
    var connectingSince: Date?
    var reconnecting = false
    var gaveUp = false
    var shownLive = false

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
        config.userContentController.add(self, name: "revylRex")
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
        if stream != nil {
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [unowned self] _ in checkScreen() }
        }
        redraw()
    }

    /// What the workspace page shows for a cloud Mac's screen.
    static let screenProbe = """
    (() => {
      if ([...document.querySelectorAll('video')].some(v => v.videoWidth > 0 && v.readyState >= 2)) return 'live';
      const text = document.body ? document.body.innerText : '';
      if (text.includes('Screen not connected')) return /can't play|stopped sharing/.test(text) ? 'other' : 'failed';
      return text.includes('Connecting to screen') ? 'connecting' : 'other';
    })()
    """

    /// A cloud Mac's screen can fail to connect on one network connection and connect at once on
    /// a new one (Revyl's realtime bridge), and a reload reuses the connection. So when the page
    /// stalls on "Connecting to screen" or gives up, the pane relaunches itself, which opens new
    /// connections, with a growing delay and a bounded number of attempts.
    func checkScreen() {
        guard !reconnecting, !gaveUp, state == "ready" else { return }
        web.evaluateJavaScript(Self.screenProbe) { [weak self] result, _ in
            guard let self, let screen = result as? String else { return }
            switch screen {
            case "live":
                connectingSince = nil
                if !shownLive {
                    shownLive = true
                    paneLog("screen live after \(reconnects) reconnect(s)")
                }
                if reconnects > 0 {
                    reconnects = 0
                    setenv("REVYL_REX_RECONNECTS", "0", 1)
                    pane.status("idle", title)
                }
            case "connecting":
                let since = connectingSince ?? Date()
                connectingSince = since
                if Date().timeIntervalSince(since) > Self.stallSeconds { reconnect(because: "stalled on Connecting to screen") }
            case "failed":
                reconnect(because: "Screen not connected")
            default:
                connectingSince = nil
            }
        }
    }

    func reconnect(because reason: String) {
        guard reconnects < Self.maxReconnects else { return giveUp(reason) }
        reconnecting = true
        let delay = min(16.0, pow(2.0, Double(reconnects)))
        paneLog("reconnect \(reconnects + 1)/\(Self.maxReconnects) in \(Int(delay))s: \(reason)")
        pane.status("working", "Reconnecting to the screen (\(reconnects + 1) of \(Self.maxReconnects))")
        state = "Reconnecting to the screen, attempt \(reconnects + 1) of \(Self.maxReconnects)…"
        redraw()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !quitting else { return }
            relaunch(reconnects: reconnects + 1)
        }
    }

    func giveUp(_ reason: String) {
        gaveUp = true
        paneLog("gave up after \(reconnects) reconnect(s): \(reason)")
        pane.status("error", "Couldn't connect to the screen")
        state = "Couldn't connect to the screen after \(reconnects) reconnects. Press r or click Retry."
        let message = "Couldn't connect to the cloud Mac's screen after \(reconnects) attempts."
        web.evaluateJavaScript("""
        (() => {
          document.getElementById('revyl-rex-retry')?.remove();
          const box = document.createElement('div');
          box.id = 'revyl-rex-retry';
          box.style.cssText = 'position:fixed;inset:0;z-index:2147483647;display:flex;flex-direction:column;gap:14px;align-items:center;justify-content:center;background:rgba(250,250,251,.96);font:15px -apple-system,system-ui,sans-serif;color:#16131F;text-align:center;padding:24px';
          const text = document.createElement('div');
          text.textContent = \(Self.jsString(message));
          const hint = document.createElement('div');
          hint.textContent = 'Revyl could not open a connection to it. Retry opens a new one.';
          hint.style.color = '#6E6A80';
          const button = document.createElement('button');
          button.textContent = 'Retry';
          button.style.cssText = 'font:600 15px -apple-system,system-ui,sans-serif;padding:9px 22px;border-radius:8px;border:0;background:#16131F;color:#fff;cursor:pointer';
          button.onclick = () => window.webkit.messageHandlers.revylRex.postMessage('retry');
          box.append(text, hint, button);
          document.body.append(box);
        })()
        """)
        redraw()
    }

    static func jsString(_ s: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [s])
        return data.flatMap { String(data: $0, encoding: .utf8) }.map { String($0.dropFirst().dropLast()) } ?? "''"
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.body as? String == "retry" { paneLog("retry pressed"); relaunch(reconnects: 0) }
    }

    /// Starts this pane again in place, so its page gets new network connections.
    func relaunch(reconnects count: Int) {
        guard let stream else { return }
        panel.orderOut(nil)
        rex?.stop()
        pane.restore()
        setenv("REVYL_REX_RECONNECTS", String(count), 1)
        let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
        var cargs = ([path] + stream).map { strdup($0) } + [nil]
        execv(path, &cargs)
        fail("could not relaunch the pane")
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
        case "r": if stream != nil { paneLog("r pressed"); relaunch(reconnects: 0) } else { web.reload() }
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
        let keys = stream == nil ? "r reload · b back · o open in browser · q quit" : "s stream only · r reconnect · b back · o open in browser · q quit"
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


/// One line per reconnect event in revyl-rex's state directory, so a stuck screen can be traced.
func paneLog(_ line: String) {
    debug(line)
    let env = ProcessInfo.processInfo.environment
    let dir = env["XDG_STATE_HOME"].map { $0 + "/revyl-rex" } ?? NSHomeDirectory() + "/.local/state/revyl-rex"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = dir + "/pane.log"
    if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int, size > 256_000 {
        try? FileManager.default.removeItem(atPath: path)
    }
    let id = CommandLine.arguments.dropFirst().last.map { String($0.prefix(8)) } ?? "-"
    let oneLine = line.replacingOccurrences(of: #"https?://\S+"#, with: "<url>", options: .regularExpression)
        .split(whereSeparator: \.isNewline).joined(separator: " ").prefix(160)
    let text = "\(ISO8601DateFormatter().string(from: Date())) \(id) \(oneLine)\n"
    if let handle = FileHandle(forWritingAtPath: path) {
        handle.seekToEndOfFile(); handle.write(Data(text.utf8)); try? handle.close()
    } else {
        FileManager.default.createFile(atPath: path, contents: Data(text.utf8))
    }
}
