import AppKit

/// Where this pane is on screen, from Rex's layout API and the Rex window's frame.
///
/// Rex draws its own panes, so nothing reports a pane's place in points. The layout gives the
/// pane's share of its window, and Rex's appearance settings give the chrome around the panes.
/// The chrome model follows rexweb (MIT, Copyright (c) 2026 Jordan Coeyman); the layout reading
/// follows duorex (MIT, Copyright (c) 2026 Tornike Gomareli).
final class RexHost {
    struct Placement: Equatable {
        var rect = CGRect(x: 0, y: 0, width: 1, height: 1)
        var floating = false
        var shown = false
        var label = ""
    }

    let rex: String
    let session: String
    let block: String
    var onChange: (() -> Void)?
    private(set) var placement = Placement()
    private var events: Process?
    private var refreshing = false
    private var stale = false

    init?() {
        let env = ProcessInfo.processInfo.environment
        guard let block = env["REX_BLOCK"], !block.isEmpty else { return nil }
        let rex = env["REX_BIN_DIR"].map { $0 + "/rex" } ?? Self.which("rex") ?? "/opt/homebrew/bin/rex"
        guard let session = env["REX_SESSION"].flatMap({ $0.isEmpty ? nil : $0 }) ?? Self.sessionOf(block: block, rex: rex) else { return nil }
        self.rex = rex
        self.session = session
        self.block = block
    }

    func start() {
        refresh()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: rex)
        p.arguments = ["events", "--session", session, "--json"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            if handle.availableData.isEmpty { return }
            DispatchQueue.main.async { self?.refresh() }
        }
        try? p.run()
        events = p
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.refresh() }
    }

    func stop() { events?.terminate() }

    /// Puts Rex's keyboard focus on this pane, so typed keys reach this program.
    func focusPane() {
        DispatchQueue.global().async { [rex, session, block] in
            _ = Self.run(rex, ["api", "call", "--session", session, "session.focus_block", "{\"block_id\":\"\(block)\"}"])
        }
    }

    func setLabel(_ label: String) {
        DispatchQueue.global().async { [rex, session, block] in
            _ = Self.run(rex, ["api", "call", "--session", session, "session.set_block_label", "{\"block_id\":\"\(block)\",\"label\":\"\(label)\"}"])
        }
    }

    private func refresh() {
        guard !refreshing else { stale = true; return }
        refreshing = true
        DispatchQueue.global().async { [rex, session, block] in
            let data = Self.run(rex, ["api", "call", "--session", session, "session.view"])
            let view = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            DispatchQueue.main.async {
                self.refreshing = false
                if let view {
                    var next = Self.placement(of: block, in: view) ?? Placement()
                    next.label = view["label"] as? String ?? ""
                    if next != self.placement {
                        self.placement = next
                        self.onChange?()
                    }
                }
                if self.stale { self.stale = false; self.refresh() }
            }
        }
    }

    static func placement(of id: String, in view: [String: Any]) -> Placement? {
        guard let active = view["active_window_id"] as? String,
              let windows = view["windows"] as? [[String: Any]],
              let win = windows.first(where: { w in
                  (w["layers"] as? [[String: Any]] ?? []).contains { find(id, in: $0["layout"]) != nil }
              }) else { return nil }
        let shown = win["window_id"] as? String == active
        if let zoomed = win["zoomed_block_id"] as? String, !zoomed.isEmpty {
            return zoomed == id ? Placement(rect: CGRect(x: 0, y: 0, width: 1, height: 1), floating: false, shown: shown) : nil
        }
        let layers = win["layers"] as? [[String: Any]] ?? []
        for (index, layer) in layers.enumerated() {
            guard let leaf = find(id, in: layer["layout"]) else { continue }
            let floating = layer["kind"] as? String != "tiled"
            if floating, layer["state"] as? String == "minimized" { return nil }
            var area = leaf
            if floating, let bounds = rect(layer["bounds"]) {
                area = CGRect(x: bounds.minX + leaf.minX * bounds.width, y: bounds.minY + leaf.minY * bounds.height,
                              width: leaf.width * bounds.width, height: leaf.height * bounds.height)
            }
            let covered = layers[(index + 1)...].contains { l in
                l["state"] as? String != "minimized" && (Self.rect(l["bounds"]).map { $0.intersects(area) } ?? false)
            }
            return Placement(rect: area, floating: floating, shown: shown && !covered)
        }
        return nil
    }

    static func rect(_ any: Any?) -> CGRect? {
        guard let a = any as? [NSNumber], a.count == 4 else { return nil }
        return CGRect(x: a[0].doubleValue, y: a[1].doubleValue, width: a[2].doubleValue, height: a[3].doubleValue)
    }

    static func find(_ id: String, in node: Any?) -> CGRect? {
        if let d = node as? [String: Any] {
            if d["block_id"] as? String == id { return rect(d["rect"]) }
            for (_, v) in d { if let r = find(id, in: v) { return r } }
        } else if let a = node as? [Any] {
            for v in a { if let r = find(id, in: v) { return r } }
        }
        return nil
    }

    // MARK: The Rex window and its chrome

    struct Window { let number: Int; let pid: pid_t; let name: String; let bounds: CGRect }

    /// Rex's on-screen windows, front to back, in Quartz coordinates.
    static func rexWindows() -> [Window] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { w in
            let owner = w[kCGWindowOwnerName as String] as? String ?? ""
            guard w[kCGWindowLayer as String] as? Int == 0, owner == "Rex" || owner.hasPrefix("Rex "),
                  let n = w[kCGWindowNumber as String] as? Int, let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  let bd = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: bd),
                  r.width > 200, r.height > 200 else { return nil }
            return Window(number: n, pid: pid, name: w[kCGWindowName as String] as? String ?? "", bounds: r)
        }
    }

    /// The window that shows this session: one named for it, else the frontmost Rex window.
    func window() -> Window? {
        let windows = Self.rexWindows()
        let label = placement.label
        if !label.isEmpty, let named = windows.first(where: { $0.name == label || $0.name.hasSuffix(" - \(label)") }) { return named }
        return windows.first
    }

    struct Insets { var top, left, right, bottom, gap, header: Double; var floatTop = 38.0, floatLeft = 0.0, floatRight = 0.0, floatHeader = 36.0 }

    /// Rex's chrome around the panes, from its appearance settings.
    static func insets() -> Insets {
        let domain = "com.superlogical.rex" as CFString
        CFPreferencesAppSynchronize(domain)
        func value(_ key: String) -> Any? { CFPreferencesCopyAppValue("Workspace.\(key)" as CFString, domain) }
        let compact = value("paneDensity") as? String == "compact"
        let e = compact ? 0.0 : 8.0
        var i = compact
            ? Insets(top: 41, left: e, right: e, bottom: e, gap: 2, header: 35)
            : Insets(top: 46, left: e, right: e, bottom: e, gap: 8, header: 36)
        let headers = value("paneHeaderVisibility") as? String
            ?? (((value("showsPaneHeaders") as? NSNumber)?.boolValue ?? true) ? "always" : "never")
        if headers != "always" { i.header = 0; i.floatHeader = 0 }
        let toolbar = value("toolbarBehavior") as? String ?? "alwaysShow"
        i.floatTop = i.top - e
        if value("tabStyle") as? String != "vertical", toolbar != "alwaysShow" { i.top = e; i.floatTop = 0 }
        if value("tabStyle") as? String == "vertical" {
            i.top = e
            i.floatTop = 38
            if !((value("sidebarCollapsed") as? NSNumber)?.boolValue ?? false) {
                let w = (value("sidebarWidth") as? NSNumber)?.doubleValue ?? 0
                if value("sidebarPosition") as? String == "right" { i.right = w; i.floatRight = w } else { i.left = w; i.floatLeft = w; i.floatTop = 0 }
            }
        }
        let env = ProcessInfo.processInfo.environment
        func override(_ key: String) -> Double? { env["REVYL_REX_INSET_\(key)"].flatMap(Double.init) }
        if let v = override("TOP") { i.top = v }
        if let v = override("LEFT") { i.left = v }
        if let v = override("RIGHT") { i.right = v }
        if let v = override("BOTTOM") { i.bottom = v }
        if let v = override("HEADER") { i.header = v }
        return i
    }

    /// The pane's body, below its header, in Quartz coordinates.
    func body(in window: CGRect) -> CGRect {
        let ins = Self.insets()
        let frac = placement.rect
        let area = placement.floating
            ? CGRect(x: window.minX + ins.floatLeft, y: window.minY + ins.floatTop,
                     width: window.width - ins.floatLeft - ins.floatRight, height: window.height - ins.floatTop)
            : CGRect(x: window.minX + ins.left, y: window.minY + ins.top,
                     width: window.width - ins.left - ins.right, height: window.height - ins.top - ins.bottom)
        var card = CGRect(x: area.minX + frac.minX * area.width, y: area.minY + frac.minY * area.height,
                          width: frac.width * area.width, height: frac.height * area.height)
        var header = ins.header
        if placement.floating {
            card = card.insetBy(dx: 2, dy: 2)
            header = ins.floatHeader
        } else {
            let g = ins.gap / 2, eps = 0.001
            if frac.minX > eps { card.origin.x += g; card.size.width -= g }
            if frac.maxX < 1 - eps { card.size.width -= g }
            if frac.minY > eps { card.origin.y += g; card.size.height -= g }
            if frac.maxY < 1 - eps { card.size.height -= g }
        }
        return CGRect(x: card.minX, y: card.minY + header, width: card.width, height: max(0, card.height - header))
    }

    // MARK: Processes

    @discardableResult
    static func run(_ path: String, _ args: [String]) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? data : nil
    }

    static func sessionOf(block: String, rex: String) -> String? {
        guard let data = run(rex, ["block", "inspect", block, "--json"]),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["session_id"] as? String
    }

    static func which(_ name: String) -> String? {
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            let path = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }
}
