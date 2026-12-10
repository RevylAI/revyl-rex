import AppKit

let version = "0.1.3"

let usage = """
usage: revyl-rex-pane --session SESSION_ID     a cloud iPhone or Android device session
       revyl-rex-pane --computer COMPUTER_ID   a cloud Mac
       revyl-rex-pane --url URL [--title TITLE] a Revyl web page, such as a session replay or Atlas

Shows the session in Revyl's own workspace view over this Rex pane: the live device and its
controls, and the recording once the session ends. Sign in to Revyl in the pane once. In the
pane: s switches to the bare stream (no sign-in), r reconnects, b goes back, o opens the page
in your browser, q quits. REVYL_REX_VIEW=stream starts with the bare stream, where a click
taps, a drag swipes, i types (Esc stops), h goes home and r reconnects. The device keeps
running after you quit; stop it with 'revyl-rex stop'.
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("revyl-rex-pane: \(message)\n".utf8))
    exit(1)
}

func runWeb(_ url: URL, title: String, stream: [String]? = nil) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = MainActor.assumeIsolated { () -> WebApp in
        do { return try WebApp(url: url, title: title, stream: stream) } catch { fail(error.localizedDescription) }
    }
    app.delegate = delegate
    app.run()
    exit(0)
}

var arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "--version" || arguments.first == "version" { print(version); exit(0) }
if arguments.first == "--url" {
    guard arguments.count == 2 || (arguments.count == 4 && arguments[2] == "--title"),
          let url = URL(string: arguments[1]), url.scheme == "https" else { print(usage); exit(2) }
    runWeb(url, title: arguments.count == 4 ? arguments[3] : "Revyl")
}
if arguments.count == 2, ["--session", "--computer"].contains(arguments[0]),
   ProcessInfo.processInfo.environment["REVYL_REX_VIEW"] != "stream" {
    guard let id = UUID(uuidString: arguments[1]) else { fail("not a session ID: \(arguments[1])") }
    let configured = ProcessInfo.processInfo.environment["REVYL_APP_URL"].flatMap { URL(string: $0) }
    let base = configured?.scheme == "https" ? configured! : URL(string: "https://app.revyl.ai")!
    let url = base.appendingPathComponent("workspace/sessions/\(id.uuidString.lowercased())")
    runWeb(url, title: arguments[0] == "--computer" ? "Revyl Mac" : "Revyl", stream: arguments)
}
guard arguments.count == 2, ["--session", "--computer"].contains(arguments[0]) else { print(usage); exit(arguments.first == "--help" ? 0 : 2) }
let kind: Target.Kind = arguments[0] == "--computer" ? .computer : .device
let api: RevylAPI
do { api = try RevylAPI.load() } catch { fail(String(describing: error)) }

@MainActor
final class App: NSObject, NSApplicationDelegate {
    let pane: Pane
    let rex: RexHost?
    let overlay = Overlay()
    let target: Target
    var typing = false
    var typed = ""
    var typeTimer: Timer?
    var streamState = "connecting"
    var lastFrames = 0
    var stalledSince: Date?
    var note: (String, Date)?
    var quitting = false
    var reconnects = Int(ProcessInfo.processInfo.environment["REVYL_REX_RECONNECTS"] ?? "") ?? 0
    var retryPending = false
    var gaveUp = false

    init(target: Target) throws {
        self.target = target
        pane = try Pane()
        rex = RexHost()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        pane.onKey = { [unowned self] in key($0) }
        pane.onResize = { [unowned self] in redraw() }
        pane.start()
        pane.status("working", "Connecting to the cloud device")
        redraw()
        for s in [SIGINT, SIGTERM, SIGHUP] {
            signal(s, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: s, queue: .main)
            source.setEventHandler { [unowned self] in quit() }
            source.resume()
            signals.append(source)
        }
        overlay.load()
        overlay.input.onPress = { [unowned self] in rex?.focusPane() }
        overlay.input.onGesture = { [unowned self] in gesture($0) }
        overlay.onVideo = { [unowned self] size in target.adoptVideoSize(size); redraw() }
        overlay.onState = { [unowned self] state in
            streamState = state
            overlay.live = state == "connected"
            if state == "connected" {
                pane.status("idle", "Live: \(target.title)")
                if reconnects > 0 { paneLog("stream live after \(reconnects) reconnect(s)") }
                reconnects = 0
                setenv("REVYL_REX_RECONNECTS", "0", 1)
            }
            if state == "failed" || state == "disconnected" || state.hasPrefix("error") { retry(because: state) }
            redraw()
        }
        overlay.onFrames = { [unowned self] frames in
            if frames > lastFrames { stalledSince = nil } else if streamState == "connected" { stalledSince = stalledSince ?? Date() }
            lastFrames = frames
            if let since = stalledSince, Date().timeIntervalSince(since) > 8 { stalledSince = nil; retry(because: "no frames for 8 s") }
        }
        rex?.onChange = { [unowned self] in follow() }
        rex?.start()
        rex?.setLabel(target.kind == .computer ? "Revyl Mac" : "Revyl")
        Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [unowned self] _ in follow() }
        Task { await connect() }
    }

    var signals: [DispatchSourceSignal] = []

    func connect() async {
        let started = Date()
        while !quitting {
            do {
                if try await target.refresh() { break }
                if target.isEnded { return ended() }
            } catch {
                note = ("waiting: \(error)", Date())
            }
            redraw()
            if Date().timeIntervalSince(started) > 600 { fail("the session did not start streaming in 10 minutes") }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        overlay.whepURL = target.whep
        overlay.iceServers = await api.iceServers()
        await MainActor.run {
            overlay.style = DeviceStyle(platform: target.platform)
            overlay.title = target.title
            overlay.play()
            redraw()
        }
        Task { await watch() }
    }

    /// Notices the session ending, so the pane says so instead of showing a frozen picture.
    func watch() async {
        while !quitting {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if (try? await target.refresh()) != nil, target.isEnded { await MainActor.run { ended() }; return }
        }
    }

    func ended() {
        overlay.stopStream()
        overlay.live = false
        overlay.panel.orderOut(nil)
        streamState = "ended"
        pane.status("done", "The cloud device session ended")
        redraw()
    }

    /// A failed stream can keep failing on the connection it used, so each retry relaunches the
    /// pane, which opens new connections, with a growing delay and a bounded number of attempts.
    func retry(because reason: String) {
        guard !retryPending, !gaveUp, !quitting, streamState != "ended" else { return }
        guard reconnects < 5 else {
            gaveUp = true
            paneLog("stream gave up after \(reconnects) reconnect(s): \(reason)")
            overlay.stopStream()
            overlay.panel.orderOut(nil)
            pane.status("error", "Couldn't connect to the screen")
            redraw()
            return
        }
        retryPending = true
        let delay = min(16.0, pow(2.0, Double(reconnects)))
        paneLog("stream reconnect \(reconnects + 1)/5 in \(Int(delay))s: \(reason)")
        note = ("reconnecting (\(reconnects + 1) of 5)", Date().addingTimeInterval(delay))
        redraw()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !quitting, streamState != "ended" else { return }
            relaunch(reconnects: reconnects + 1)
        }
    }

    func relaunch(reconnects count: Int) {
        overlay.stopStream()
        overlay.panel.orderOut(nil)
        rex?.stop()
        pane.restore()
        setenv("REVYL_REX_VIEW", "stream", 1)
        setenv("REVYL_REX_RECONNECTS", String(count), 1)
        let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
        var cargs = ([path] + Array(CommandLine.arguments.dropFirst())).map { strdup($0) } + [nil]
        execv(path, &cargs)
        fail("could not relaunch the pane")
    }

    // MARK: Placement

    func follow() {
        guard let rex, rex.placement.shown, streamState != "ended", !gaveUp, let window = rex.window() else {
            if overlay.panel.isVisible { overlay.panel.orderOut(nil) }
            return
        }
        var body = rex.body(in: window.bounds)
        if pane.rows > 2 { body.size.height -= 2 * body.height / CGFloat(pane.rows) }
        guard body.width > 40, body.height > 40 else { overlay.panel.orderOut(nil); return }
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let frame = NSRect(x: body.minX.rounded(), y: (primary - body.maxY).rounded(), width: body.width.rounded(), height: body.height.rounded())
        overlay.place(frame)
        let rexFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid
        if rexFront {
            overlay.panel.level = .floating
            if !overlay.panel.isVisible { overlay.panel.orderFrontRegardless() }
        } else {
            overlay.panel.level = .normal
            overlay.panel.order(.above, relativeTo: window.number)
        }
    }

    // MARK: Input

    func gesture(_ g: InputView.Gesture) {
        let size = target.inputSize
        guard size.width > 0 else { return }
        func point(_ f: CGPoint) -> CGPoint { CGPoint(x: f.x * size.width, y: f.y * size.height) }
        perform {
            switch g {
            case .tap(let f): try await self.target.tap(point(f)); return "tap"
            case .drag(let a, let b): try await self.target.drag(from: point(a), to: point(b)); return "swipe \(Target.direction(from: a, to: b))"
            case .scroll(let f, let dir, let steps): try await self.target.scroll(at: point(f), direction: dir, steps: steps); return "scroll \(dir)"
            }
        }
    }

    private var queue: [() async throws -> String] = []
    private var running = false

    func perform(_ action: @escaping () async throws -> String) {
        guard queue.count < 16 else { return }
        queue.append(action)
        guard !running else { return }
        running = true
        Task {
            while let next = await MainActor.run(body: { self.queue.isEmpty ? nil : self.queue.removeFirst() }) {
                do { let what = try await next(); await MainActor.run { self.note = (what, Date()); self.redraw() } }
                catch { debug("action failed: \(error)"); await MainActor.run { self.note = ("failed: \(error)", Date()); self.redraw() } }
            }
            await MainActor.run { self.running = false }
        }
    }

    func key(_ k: Pane.Key) {
        debug("key \(k)")
        if case .interrupt = k { return quit() }
        if typing {
            switch k {
            case .escape: flushTyped(); typing = false
            case .enter: flushTyped(); perform { try await self.target.press("enter"); return "enter" }
            case .backspace:
                if !typed.isEmpty { typed.removeLast() } else { perform { try await self.target.press("backspace"); return "backspace" } }
            case .tab: flushTyped(); perform { try await self.target.press("tab"); return "tab" }
            case .char(let c):
                typed.append(c)
                typeTimer?.invalidate()
                typeTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in self?.flushTyped() }
            case .interrupt: break
            }
            redraw()
            return
        }
        guard case .char(let c) = k else { return }
        switch c {
        case "q": quit()
        case "i": typing = true
        case "h": perform { try await self.target.home(); return "home" }
        case "r": paneLog("r pressed"); relaunch(reconnects: 0)
        default: break
        }
        redraw()
    }

    func flushTyped() {
        typeTimer?.invalidate()
        guard !typed.isEmpty else { return }
        let text = typed
        typed = ""
        perform { try await self.target.type(text); return "typed \(text.count) characters" }
    }

    func redraw() {
        var lines: [String] = []
        if streamState == "ended" {
            lines = ["", "The cloud device session ended.", "", "Start another with revyl-rex ios, android or mac.", "Press q to close this pane."]
        } else if gaveUp {
            lines = ["", "Couldn't connect to the screen after \(reconnects) attempts.", "", "Press r to retry with a new connection, or q to close this pane."]
        } else if overlay.videoSize == .zero {
            lines = ["", "Revyl", "", target.title.isEmpty ? "Waiting for the cloud device…" : target.title, "Stream: \(streamState)"]
            if let note { lines.append(note.0) }
        }
        let status: String
        if typing {
            status = "typing: \(typed)▏  Esc stops"
        } else if let note, Date().timeIntervalSince(note.1) < 3 {
            status = "\(target.title) · \(note.0)"
        } else {
            status = "\(target.title.isEmpty ? "Revyl" : target.title) · i type · h home · r reconnect · q quit"
        }
        pane.draw(lines: lines, status: status, accent: typing)
    }

    func quit() {
        guard !quitting else { return }
        quitting = true
        overlay.stopStream()
        overlay.panel.orderOut(nil)
        rex?.stop()
        pane.restore()
        exit(0)
    }
}

let target = Target(kind: kind, id: arguments[1], api: api)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MainActor.assumeIsolated { () -> App in
    do { return try App(target: target) } catch { fail(error.localizedDescription) }
}
app.delegate = delegate
app.run()
