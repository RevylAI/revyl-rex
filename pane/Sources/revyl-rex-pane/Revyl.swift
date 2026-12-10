import Foundation

/// Revyl's REST API, with the same credentials the revyl CLI uses.
struct RevylAPI {
    let base: URL
    let token: String
    static let client = "revyl-rex-pane/" + version

    enum Failure: Error, CustomStringConvertible {
        case noCredentials
        case http(Int, String)
        var description: String {
            switch self {
            case .noCredentials: return "no Revyl credentials: set REVYL_API_KEY or run 'revyl auth login'"
            case .http(let code, let path): return "Revyl answered \(code) for \(path)"
            }
        }
    }

    static func load() throws -> RevylAPI {
        let env = ProcessInfo.processInfo.environment
        let base = URL(string: env["REVYL_BACKEND_URL"].flatMap { $0.isEmpty ? nil : $0 } ?? "https://backend.revyl.ai")!
        if let key = env["REVYL_API_KEY"], !key.isEmpty { return RevylAPI(base: base, token: key) }
        let home = env["HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
        let file = home.appendingPathComponent(".revyl/credentials.json")
        if let data = try? Data(contentsOf: file),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let key = json["api_key"] as? String, !key.isEmpty { return RevylAPI(base: base, token: key) }
            if let token = json["access_token"] as? String, !token.isEmpty { return RevylAPI(base: base, token: token) }
        }
        throw Failure.noCredentials
    }

    private func request(_ method: String, _ path: String, body: Any? = nil, timeout: TimeInterval = 20) -> URLRequest {
        var request = URLRequest(url: URL(string: path, relativeTo: base)!)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.client, forHTTPHeaderField: "X-Revyl-Client")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    func json(_ method: String, _ path: String, body: Any? = nil, timeout: TimeInterval = 20) async throws -> [String: Any] {
        let (data, response) = try await URLSession.shared.data(for: request(method, path, body: body, timeout: timeout))
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            debug("\(method) \(path.components(separatedBy: "?")[0]) -> \(code) \(String(decoding: data.prefix(300), as: UTF8.self))")
            throw Failure.http(code, path.components(separatedBy: "?")[0])
        }
        debug("\(method) \(path.components(separatedBy: "?")[0]) -> \(code)")
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// ICE servers with TURN relays for this organization's stream viewers.
    func iceServers() async -> [[String: Any]] {
        let fallback: [[String: Any]] = [["urls": "stun:stun.cloudflare.com:3478"]]
        guard let body = try? await json("GET", "/api/v1/execution/streaming/viewer-ice-servers"),
              let servers = body["ice_servers"] as? [[String: Any]], !servers.isEmpty else { return fallback }
        return servers
    }

    /// Posts a WHEP offer and returns the answer. The URL is the stream's own capability URL.
    static func whep(_ url: URL, offer: String) async throws -> String {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/sdp", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(offer.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw Failure.http(code, "the stream") }
        return String(decoding: data, as: UTF8.self)
    }
}

/// A running cloud device or cloud Mac: where its video comes from and where its input goes.
final class Target {
    enum Kind { case device, computer }

    let kind: Kind
    let id: String
    let api: RevylAPI
    private(set) var whep: URL?
    private(set) var runID: String?
    private(set) var platform = ""
    private(set) var title = ""
    private(set) var status = ""
    /// The input coordinate space: iOS points, Android pixels, or a Mac's screenshot pixels.
    private(set) var inputSize = CGSize.zero
    private var lastTap: CGPoint?

    init(kind: Kind, id: String, api: RevylAPI) {
        self.kind = kind
        self.id = id
        self.api = api
    }

    var isEnded: Bool { ["completed", "failed", "cancelled", "canceled", "stopped", "terminated", "ended", "timed_out"].contains(status) }

    /// Reads the session. True once it has a stream to play.
    func refresh() async throws -> Bool {
        let body = try await api.json("GET", "/api/v1/execution/device-sessions/\(id)?include_computers=true")
        status = (body["status"] as? String ?? "").lowercased()
        platform = body["platform"] as? String ?? (kind == .computer ? "macos" : "")
        runID = body["workflow_run_id"] as? String
        let model = body["device_model"] as? String ?? ""
        let os = body["os_version"] as? String ?? ""
        title = kind == .computer ? "Cloud Mac" : [model, os].filter { !$0.isEmpty }.joined(separator: " · ")
        if let w = (body["screen_width"] as? NSNumber)?.doubleValue, let h = (body["screen_height"] as? NSNumber)?.doubleValue, w > 0, h > 0 {
            inputSize = inputSpace(CGSize(width: w, height: h))
        }
        whep = (body["whep_url"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        return whep != nil && status == "running" || whep != nil && kind == .computer && !isEnded
    }

    /// Uses the video's own size as the input space when the session reports none.
    func adoptVideoSize(_ size: CGSize) {
        if inputSize.width < 2 { inputSize = inputSpace(size) }
    }

    /// A Mac takes points in its screenshot space: the screen scaled down to fit 1280x800.
    private func inputSpace(_ screen: CGSize) -> CGSize {
        guard kind == .computer else { return screen }
        let scale = min(1, 1280 / screen.width, 800 / screen.height)
        return CGSize(width: (screen.width * scale).rounded(.down), height: (screen.height * scale).rounded(.down))
    }

    // MARK: Input

    func tap(_ p: CGPoint) async throws {
        switch kind {
        case .device: try await device("tap", ["x": Int(p.x), "y": Int(p.y)]); lastTap = p
        case .computer: try await computer(["action": "click", "x": Int(p.x), "y": Int(p.y), "button": "left", "count": 1])
        }
    }

    func drag(from a: CGPoint, to b: CGPoint) async throws {
        switch kind {
        case .device:
            try await device("swipe", ["x": Int(a.x), "y": Int(a.y), "direction": Self.direction(from: a, to: b), "duration_ms": 300])
        case .computer:
            try await computer(["action": "drag", "start_x": Int(a.x), "start_y": Int(a.y), "end_x": Int(b.x), "end_y": Int(b.y)])
        }
    }

    /// Scrolls the content so more of it shows in `direction` ("up" or "down").
    func scroll(at p: CGPoint, direction: String, steps: Int) async throws {
        switch kind {
        case .device:
            let swipe = direction == "down" ? "up" : "down"
            try await device("swipe", ["x": Int(p.x), "y": Int(p.y), "direction": swipe, "duration_ms": 300])
        case .computer:
            try await computer(["action": "scroll", "x": Int(p.x), "y": Int(p.y), "direction": direction, "amount": min(20, max(1, steps * 2))])
        }
    }

    func type(_ text: String) async throws {
        switch kind {
        case .device:
            do { try await device("input", ["text": text, "clear_first": false]) }
            catch RevylAPI.Failure.http(let code, let path) where code == 409 || code == 422 || code == 400 {
                guard let p = lastTap else { throw RevylAPI.Failure.http(code, path) }
                try await device("input", ["x": Int(p.x), "y": Int(p.y), "text": text, "clear_first": false])
            }
        case .computer: try await computer(["action": "type", "text": text])
        }
    }

    /// `key` is enter, backspace, tab or escape.
    func press(_ key: String) async throws {
        switch kind {
        case .device: try await device("key", ["key": key.uppercased()])
        case .computer: try await computer(["action": "key", "keys": key])
        }
    }

    func home() async throws {
        switch kind {
        case .device: try await device("go_home", nil)
        case .computer: try await computer(["action": "key", "keys": "cmd+shift+h"])
        }
    }

    private func device(_ action: String, _ body: [String: Any]?) async throws {
        guard let runID else { throw RevylAPI.Failure.http(0, "device-proxy (no run yet)") }
        _ = try await api.json("POST", "/api/v1/execution/device-proxy/\(runID)/\(action)", body: body ?? [:], timeout: 30)
    }

    private func computer(_ action: [String: Any]) async throws {
        _ = try await api.json("POST", "/api/v1/computer-runs/\(id)/screen/actions", body: ["action": action, "screenshot": false, "via": "api"], timeout: 30)
    }

    static func direction(from a: CGPoint, to b: CGPoint) -> String {
        let dx = b.x - a.x, dy = b.y - a.y
        if abs(dx) > abs(dy) { return dx > 0 ? "right" : "left" }
        return dy > 0 ? "down" : "up"
    }
}
