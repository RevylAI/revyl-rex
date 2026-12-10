import AppKit
import WebKit

/// A borderless window that lies over the Rex pane and plays the device's live stream.
/// Clicks on it go to the device; the Rex pane keeps the keyboard.
final class Overlay: NSObject, WKScriptMessageHandlerWithReply, WKScriptMessageHandler, WKNavigationDelegate {
    let panel: NSPanel
    let web: WKWebView
    let input: InputView
    let frameView = FrameView()
    let cutout = NSView()
    var style = DeviceStyle.plain
    var title = "" { didSet { frameView.title = title } }
    var live = false { didSet { frameView.live = live } }
    var whepURL: URL?
    var iceServers: [[String: Any]] = []
    var onVideo: ((CGSize) -> Void)?
    var onState: ((String) -> Void)?
    var onFrames: ((Int) -> Void)?
    private(set) var videoSize = CGSize.zero
    private var loaded = false
    private var playWhenLoaded = false
    private var layout = DeviceLayout()
    private var shape = ""

    override init() {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.suppressesIncrementalRendering = false
        web = WKWebView(frame: .zero, configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        input = InputView()
        panel = OverlayPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 600), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        config.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "whep")
        config.userContentController.add(self, name: "status")
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        cutout.wantsLayer = true
        cutout.layer?.backgroundColor = NSColor.black.cgColor
        cutout.isHidden = true
        root.addSubview(frameView)
        root.addSubview(web)
        root.addSubview(cutout)
        root.addSubview(input)
        panel.contentView = root
        input.contentRect = { [weak self] in self?.contentRect ?? .zero }
        web.navigationDelegate = self
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        debug("page loaded")
        applyShape()
        if playWhenLoaded { playWhenLoaded = false; play() }
    }

    func load() {
        web.loadHTMLString(Self.page, baseURL: URL(string: "https://revyl-rex.localhost/"))
    }

    func play() {
        guard loaded else { playWhenLoaded = true; return }
        debug("starting the stream")
        guard let data = try? JSONSerialization.data(withJSONObject: iceServers),
              let ice = String(data: data, encoding: .utf8) else { return }
        web.evaluateJavaScript("start(\(ice))", completionHandler: nil)
    }

    func stopStream() {
        web.evaluateJavaScript("stop()", completionHandler: nil)
    }

    func place(_ frame: NSRect) {
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        let bounds = panel.contentView?.bounds ?? .zero
        layout = DeviceLayout(style: style, video: videoSize, in: bounds)
        frameView.frame = bounds
        frameView.apply(layout, style: style)
        let screen = layout.screen.isEmpty ? bounds : layout.screen
        if web.frame != screen { web.frame = screen }
        input.frame = bounds
        placeCutout()
        let r = layout.screenRadius
        let radius = style == .mac ? "0 0 9px 9px" : "\(Int(r))px"
        let next = layout.screen.isEmpty ? "contain|0" : "cover|\(radius)"
        if next != shape { shape = next; applyShape() }
    }

    /// The Dynamic Island or punch-hole camera, drawn over the top of the stream as on the device.
    private func placeCutout() {
        let s = layout.screen
        let w = s.width
        guard !s.isEmpty, videoSize.height / max(videoSize.width, 1) > 2 else { cutout.isHidden = true; return }
        let rect: CGRect
        switch style {
        case .iphone:
            let size = CGSize(width: (0.29 * w).rounded(), height: (0.087 * w).rounded())
            rect = CGRect(x: (s.midX - size.width / 2).rounded(), y: (s.maxY - 0.026 * w - size.height).rounded(), width: size.width, height: size.height)
        case .android:
            let d = (0.034 * w).rounded()
            rect = CGRect(x: (s.midX - d / 2).rounded(), y: (s.maxY - 0.03 * w - d).rounded(), width: d, height: d)
        case .mac, .plain:
            cutout.isHidden = true
            return
        }
        if cutout.frame != rect {
            cutout.frame = rect
            cutout.layer?.cornerRadius = rect.height / 2
        }
        cutout.isHidden = false
    }

    private func applyShape() {
        guard loaded, !shape.isEmpty else { return }
        let parts = shape.split(separator: "|").map(String.init)
        web.evaluateJavaScript("shape('\(parts[0])', '\(parts[1])')", completionHandler: nil)
    }

    /// Where the video is drawn in the input view, in view points from the bottom left.
    var contentRect: CGRect {
        if !layout.screen.isEmpty { return layout.screen }
        let bounds = input.bounds
        guard videoSize.width > 0, videoSize.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        let size = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
        return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.name == "whep", let offer = message.body as? String, let url = whepURL else {
            replyHandler(nil, "no stream")
            return
        }
        Task {
            do { replyHandler(try await RevylAPI.whep(url, offer: offer), nil); debug("whep answered") }
            catch { debug("whep failed: \(error)"); replyHandler(nil, String(describing: error)) }
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if body["frames"] == nil { debug("page: \(body)") }
        if let v = body["video"] as? [NSNumber], v.count == 2, v[0].doubleValue > 0 {
            videoSize = CGSize(width: v[0].doubleValue, height: v[1].doubleValue)
            onVideo?(videoSize)
        }
        if let state = body["state"] as? String { onState?(state) }
        if let error = body["error"] as? String { onState?("error: " + error) }
        if let frames = body["frames"] as? NSNumber { onFrames?(frames.intValue) }
    }

    static let page = """
    <!doctype html><html><head><meta charset="utf-8"><style>
    html,body{margin:0;height:100%;background:transparent;overflow:hidden;-webkit-user-select:none}
    video{width:100%;height:100%;object-fit:contain;display:block;background:transparent}
    </style></head><body><video id="v" autoplay muted playsinline></video><script>
    const v = document.getElementById('v');
    let pc = null;
    function post(m){ try { window.webkit.messageHandlers.status.postMessage(m) } catch(e) {} }
    function shape(fit, r){ v.style.objectFit = fit; v.style.borderRadius = r }
    function size(){ if (v.videoWidth) post({video:[v.videoWidth, v.videoHeight]}) }
    v.addEventListener('loadedmetadata', size);
    v.addEventListener('resize', size);
    function stop(){ if (pc) { pc.close(); pc = null } v.srcObject = null }
    async function start(ice){
      try {
        stop();
        pc = new RTCPeerConnection({iceServers: ice, bundlePolicy: 'max-bundle'});
        const t = pc.addTransceiver('video', {direction: 'recvonly'});
        try {
          const caps = RTCRtpReceiver.getCapabilities && RTCRtpReceiver.getCapabilities('video');
          if (caps && t.setCodecPreferences) {
            const h = caps.codecs.filter(c => c.mimeType.toLowerCase() === 'video/h264');
            const o = caps.codecs.filter(c => c.mimeType.toLowerCase() !== 'video/h264');
            t.setCodecPreferences([...h, ...o]);
          }
        } catch (e) {}
        pc.ontrack = e => {
          if (e.receiver && 'jitterBufferTarget' in e.receiver) e.receiver.jitterBufferTarget = 0;
          v.srcObject = (e.streams && e.streams[0]) || new MediaStream([e.track]);
          v.play().catch(() => {});
        };
        const mine = pc;
        pc.onconnectionstatechange = () => { if (mine === pc) post({state: pc.connectionState}) };
        const offer = await pc.createOffer();
        await pc.setLocalDescription(offer);
        let answer = await window.webkit.messageHandlers.whep.postMessage(offer.sdp);
        answer = answer.replace(/a=rtcp-fb:\\d+ goog-remb\\r?\\n/g, '');
        if (!answer.includes('b=AS:')) answer = answer.replace(/(c=IN\\s+\\S+\\s+\\S+\\r?\\n)/, '$1b=AS:15000\\r\\n');
        if (mine !== pc) return;
        await pc.setRemoteDescription({type: 'answer', sdp: answer});
      } catch (e) { post({error: String(e && e.message || e)}) }
    }
    setInterval(() => {
      if (!pc) return;
      pc.getStats().then(s => { let f = 0; s.forEach(r => { if (r.type === 'inbound-rtp' && r.kind === 'video') f = r.framesDecoded || 0 }); post({frames: f}) });
    }, 2000);
    </script></body></html>
    """
}

/// Takes clicks, drags and scrolls over the video and turns them into device input.
final class InputView: NSView {
    enum Gesture { case tap(CGPoint), drag(CGPoint, CGPoint), scroll(CGPoint, String, Int) }

    var contentRect: () -> CGRect = { .zero }
    /// Maps a point in the view to a fraction of the video, 0...1 from its top left, or nil off the video.
    var onGesture: ((Gesture) -> Void)?
    var onPress: (() -> Void)?
    private var down: CGPoint?
    private var wheel: (point: CGPoint, total: CGFloat, timer: Timer?)?

    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    func fraction(_ p: CGPoint) -> CGPoint? {
        let r = contentRect()
        guard r.width > 0, r.contains(p) else { return nil }
        return CGPoint(x: (p.x - r.minX) / r.width, y: (r.maxY - p.y) / r.height)
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        down = fraction(p) == nil ? nil : p
        onPress?()
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = down else { return }
        down = nil
        let end = convert(event.locationInWindow, from: nil)
        guard let a = fraction(start) else { return }
        if hypot(end.x - start.x, end.y - start.y) < 6 {
            ripple(at: start)
            onGesture?(.tap(a))
        } else {
            let r = contentRect()
            let clamped = CGPoint(x: min(max(end.x, r.minX), r.maxX - 1), y: min(max(end.y, r.minY + 1), r.maxY))
            guard let b = fraction(clamped) else { return }
            trail(from: start, to: clamped)
            onGesture?(.drag(a, b))
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard fraction(p) != nil, event.scrollingDeltaY != 0 else { return }
        wheel?.timer?.invalidate()
        let total = (wheel?.total ?? 0) + event.scrollingDeltaY
        let timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: false) { [weak self] _ in self?.flushWheel() }
        wheel = (wheel?.point ?? p, total, timer)
    }

    private func flushWheel() {
        guard let w = wheel, let f = fraction(w.point) else { wheel = nil; return }
        wheel = nil
        let steps = max(1, Int(abs(w.total) / 30))
        onGesture?(.scroll(f, w.total < 0 ? "down" : "up", steps))
    }

    /// A soft ring that spreads out from where a tap landed, like a touch on the device.
    private func ripple(at p: CGPoint) {
        wantsLayer = true
        let ring = CAShapeLayer()
        let r: CGFloat = 22
        ring.frame = CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)
        ring.path = CGPath(ellipseIn: ring.bounds, transform: nil)
        ring.fillColor = NSColor(white: 0.5, alpha: 0.3).cgColor
        ring.strokeColor = NSColor(white: 1, alpha: 0.9).cgColor
        ring.lineWidth = 1.5
        ring.shadowColor = NSColor.black.cgColor
        ring.shadowOpacity = 0.35
        ring.shadowRadius = 1.5
        ring.shadowOffset = .zero
        layer?.addSublayer(ring)
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.25
        grow.toValue = 1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [grow, fade]
        group.duration = 0.45
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.opacity = 0
        ring.add(group, forKey: "ripple")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { ring.removeFromSuperlayer() }
    }

    private func trail(from a: CGPoint, to b: CGPoint) {
        wantsLayer = true
        let line = CAShapeLayer()
        let path = CGMutablePath()
        path.move(to: a)
        path.addLine(to: b)
        line.path = path
        line.strokeColor = NSColor(calibratedRed: 0.55, green: 0.45, blue: 1, alpha: 0.8).cgColor
        line.lineWidth = 6
        line.lineCap = .round
        fade(line)
    }

    private func fade(_ shape: CAShapeLayer) {
        layer?.addSublayer(shape)
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 1
        anim.toValue = 0
        anim.duration = 0.8
        shape.opacity = 0
        shape.add(anim, forKey: "fade")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { shape.removeFromSuperlayer() }
    }
}

/// Writes a line to stderr when REVYL_REX_DEBUG is set.
func debug(_ line: String) {
    guard ProcessInfo.processInfo.environment["REVYL_REX_DEBUG"] != nil else { return }
    FileHandle.standardError.write(Data("\(Date()) \(line)\n".utf8))
}

/// Never takes the keyboard: keys stay with the Rex pane.
final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
