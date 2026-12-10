import Darwin
import Foundation

/// The Rex terminal pane this program runs in. The overlay covers its body; the pane keeps the
/// keyboard and shows one status line under the device.
final class Pane {
    enum Key { case char(Character), enter, backspace, tab, escape, interrupt }

    var onKey: ((Key) -> Void)?
    var onResize: (() -> Void)?
    private(set) var rows = 0, columns = 0
    private var original = termios()
    private var reads: DispatchSourceRead?
    private var resizes: DispatchSourceSignal?
    private var pending: [UInt8] = []
    private var restored = false

    init() throws {
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1, tcgetattr(STDIN_FILENO, &original) == 0 else {
            throw NSError(domain: "revyl-rex", code: 1, userInfo: [NSLocalizedDescriptionKey: "revyl-rex-pane draws over a terminal pane. Run it inside Rex."])
        }
    }

    func start() {
        var raw = original
        cfmakeraw(&raw)
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw)
        write("\u{1B}[?1049h\u{1B}[?25l\u{1B}[2J")
        _ = fcntl(STDIN_FILENO, F_SETFL, fcntl(STDIN_FILENO, F_GETFL) | O_NONBLOCK)
        let reads = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: .main)
        reads.setEventHandler { [weak self] in self?.readInput() }
        reads.resume()
        self.reads = reads
        signal(SIGWINCH, SIG_IGN)
        let resizes = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .main)
        resizes.setEventHandler { [weak self] in self?.measure(); self?.onResize?() }
        resizes.resume()
        self.resizes = resizes
        measure()
    }

    func restore() {
        guard !restored else { return }
        restored = true
        reads?.cancel()
        status("clear")
        write("\u{1B}[?25h\u{1B}[?1049l")
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &original)
    }

    func write(_ text: String) {
        var bytes = Array(text.utf8)[...]
        while !bytes.isEmpty {
            let n = bytes.withUnsafeBytes { Darwin.write(STDOUT_FILENO, $0.baseAddress, $0.count) }
            if n <= 0 { if errno == EAGAIN || errno == EINTR { usleep(1000); continue }; return }
            bytes = bytes.dropFirst(n)
        }
    }

    /// Clears the pane and writes lines from the top, then a status line on the last row.
    func draw(lines: [String], status line: String, accent: Bool = false) {
        var out = "\u{1B}[2J\u{1B}[H"
        for (i, l) in lines.enumerated() where i < max(0, rows - 1) { out += "\u{1B}[\(i + 1);2H" + String(l.prefix(max(0, columns - 2))) }
        if rows > 0 {
            let text = String(line.prefix(max(0, columns - 2)))
            let col = max(1, (columns - text.count) / 2 + 1)
            out += "\u{1B}[\(rows);\(col)H" + (accent ? "\u{1B}[38;2;150;120;255m" : "\u{1B}[2m") + text + "\u{1B}[0m"
        }
        write(out)
    }

    /// Reports state to Rex with the Program Status Protocol (OSC 7501).
    func status(_ state: String, _ message: String? = nil) {
        var body = "state=\(state)"
        if state != "clear" { body += ":app=revyl" }
        if let message, let b64 = message.data(using: .utf8)?.base64EncodedString() { body += ":msg=\(b64)" }
        write("\u{1B}]7501;\(body)\u{1B}\\")
    }

    private func measure() {
        var w = winsize()
        guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &w) == 0 else { return }
        rows = Int(w.ws_row)
        columns = Int(w.ws_col)
    }

    private func readInput() {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(STDIN_FILENO, &chunk, chunk.count)
            guard n > 0 else { break }
            pending.append(contentsOf: chunk[..<n])
        }
        var i = 0
        var keys: [Key] = []
        while i < pending.count {
            let b = pending[i]
            if b == 0x1B {
                guard i + 1 < pending.count else {
                    keys.append(.escape)
                    i += 1
                    continue
                }
                let next = pending[i + 1]
                if next == UInt8(ascii: "[") || next == UInt8(ascii: "O") {
                    var j = i + 2
                    while j < pending.count, !(0x40...0x7E).contains(pending[j]) { j += 1 }
                    if j >= pending.count { break }
                    i = j + 1
                } else {
                    keys.append(.escape)
                    i += 1
                }
                continue
            }
            if b >= 0xC0 {
                let len = b >= 0xF0 ? 4 : b >= 0xE0 ? 3 : 2
                if i + len > pending.count { break }
                if let s = String(bytes: pending[i..<(i + len)], encoding: .utf8), let c = s.first { keys.append(.char(c)) }
                i += len
                continue
            }
            switch b {
            case 0x03, 0x04: keys.append(.interrupt)
            case 0x0D, 0x0A: keys.append(.enter)
            case 0x7F, 0x08: keys.append(.backspace)
            case 0x09: keys.append(.tab)
            case 0x20..<0x80: keys.append(.char(Character(UnicodeScalar(b))))
            default: break
            }
            i += 1
        }
        pending.removeFirst(min(i, pending.count))
        for k in keys { onKey?(k) }
    }
}
