import AppKit

/// The hardware drawn around the stream, so the pane reads as the device itself.
enum DeviceStyle: Equatable {
    case iphone, android, mac, plain

    init(platform: String) {
        switch platform.lowercased() {
        case "ios": self = .iphone
        case "android": self = .android
        case "macos", "mac": self = .mac
        default: self = .plain
        }
    }
}

/// Where the screen and the hardware around it go inside the overlay, for one video size.
struct DeviceLayout: Equatable {
    var outer = CGRect.zero
    var screen = CGRect.zero
    var outerRadius: CGFloat = 0
    var screenRadius: CGFloat = 0
    var titleBar: CGFloat = 0

    /// Space kept above the device for the live badge.
    static let badgeRoom: CGFloat = 26

    init() {}

    init(style: DeviceStyle, video: CGSize, in bounds: CGRect) {
        guard video.width > 0, video.height > 0 else { return }
        let area = CGRect(x: bounds.minX + 6, y: bounds.minY + 6, width: bounds.width - 12, height: bounds.height - 12 - Self.badgeRoom)
        guard area.width > 20, area.height > 20 else { return }
        switch style {
        case .iphone, .android:
            let bezel: CGFloat = style == .iphone ? 0.045 : 0.035
            let radius: CGFloat = style == .iphone ? 0.145 : 0.075
            let scale = min(area.width / (video.width * (1 + 2 * bezel)), area.height / (video.height + 2 * bezel * video.width))
            let w = video.width * scale, h = video.height * scale, b = (bezel * w).rounded()
            outer = CGRect(x: area.midX - (w + 2 * b) / 2, y: area.midY - (h + 2 * b) / 2, width: w + 2 * b, height: h + 2 * b).integral
            screen = outer.insetBy(dx: b, dy: b)
            screenRadius = (radius * w).rounded()
            outerRadius = screenRadius + b
        case .mac:
            let bar: CGFloat = 26
            let scale = min((area.width - 2) / video.width, (area.height - bar - 1) / video.height)
            let w = (video.width * scale).rounded(), h = (video.height * scale).rounded()
            outer = CGRect(x: (area.midX - (w + 2) / 2).rounded(), y: (area.midY - (h + bar + 1) / 2).rounded(), width: w + 2, height: h + bar + 1)
            screen = CGRect(x: outer.minX + 1, y: outer.minY + 1, width: w, height: h)
            titleBar = bar
            outerRadius = 10
            screenRadius = 0
        case .plain:
            let scale = min(area.width / video.width, area.height / video.height)
            let w = video.width * scale, h = video.height * scale
            screen = CGRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h).integral
            outer = screen
        }
    }
}

/// Draws the bezel, the Mac window chrome and the live badge.
final class FrameView: NSView {
    private let body = CAShapeLayer()
    private let edge = CAShapeLayer()
    private let buttons = CAShapeLayer()
    private let lights = CALayer()
    private let caption = CATextLayer()
    private let badge = CALayer()
    private let dot = CALayer()
    private let label = CATextLayer()
    private(set) var layout = DeviceLayout()
    private var style = DeviceStyle.plain
    var title = "" { didSet { caption.string = title } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(buttons)
        layer?.addSublayer(body)
        layer?.addSublayer(edge)
        layer?.addSublayer(lights)
        layer?.addSublayer(caption)
        layer?.addSublayer(badge)
        badge.addSublayer(dot)
        badge.addSublayer(label)

        edge.fillColor = nil
        edge.lineWidth = 1
        buttons.fillColor = NSColor(white: 0.16, alpha: 1).cgColor

        for (i, color) in [NSColor(srgbRed: 1, green: 0.37, blue: 0.34, alpha: 1), NSColor(srgbRed: 1, green: 0.74, blue: 0.18, alpha: 1), NSColor(srgbRed: 0.16, green: 0.78, blue: 0.25, alpha: 1)].enumerated() {
            let light = CALayer()
            light.backgroundColor = color.cgColor
            light.cornerRadius = 6
            light.frame = CGRect(x: CGFloat(i) * 20, y: 0, width: 12, height: 12)
            lights.addSublayer(light)
        }
        caption.fontSize = 12
        caption.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        caption.foregroundColor = NSColor(white: 0.35, alpha: 1).cgColor
        caption.alignmentMode = .center
        caption.truncationMode = .end

        badge.backgroundColor = NSColor(white: 0.08, alpha: 0.78).cgColor
        badge.cornerRadius = 9
        dot.backgroundColor = NSColor(srgbRed: 1, green: 0.27, blue: 0.23, alpha: 1).cgColor
        dot.cornerRadius = 3.5
        label.string = "LIVE"
        label.fontSize = 10.5
        label.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        label.foregroundColor = NSColor.white.cgColor
        label.alignmentMode = .left
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.25
        pulse.duration = 0.9
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        dot.add(pulse, forKey: "pulse")
        badge.isHidden = true
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        for l in [caption, label] { l.contentsScale = scale }
    }

    var live = false {
        didSet { badge.isHidden = !live || layout.outer.isEmpty }
    }

    func apply(_ layout: DeviceLayout, style: DeviceStyle) {
        guard layout != self.layout || style != self.style else { return }
        self.layout = layout
        self.style = style
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let hidden = layout.outer.isEmpty || style == .plain
        for l in [body, edge, buttons, lights, caption] { l.isHidden = hidden }
        badge.isHidden = !live || layout.outer.isEmpty
        guard !layout.outer.isEmpty else { return }

        let o = layout.outer
        badge.frame = CGRect(x: o.minX + (style == .mac ? 0 : 4), y: o.maxY + 6, width: 52, height: 18)
        dot.frame = CGRect(x: 8, y: 5.5, width: 7, height: 7)
        label.frame = CGRect(x: 20, y: 2.5, width: 30, height: 14)
        guard style != .plain else { return }

        let outerPath = CGPath(roundedRect: o, cornerWidth: layout.outerRadius, cornerHeight: layout.outerRadius, transform: nil)
        body.path = outerPath
        edge.path = CGPath(roundedRect: o.insetBy(dx: 0.5, dy: 0.5), cornerWidth: layout.outerRadius, cornerHeight: layout.outerRadius, transform: nil)
        lights.isHidden = style != .mac
        caption.isHidden = style != .mac
        switch style {
        case .iphone, .android:
            body.fillColor = NSColor(white: 0.07, alpha: 1).cgColor
            edge.strokeColor = NSColor(white: style == .iphone ? 0.42 : 0.3, alpha: 1).cgColor
            let path = CGMutablePath()
            let side = max(2, (o.width * 0.008).rounded())
            if style == .iphone {
                path.addRoundedRect(in: CGRect(x: o.minX - side, y: o.maxY - o.height * 0.19, width: side + 1, height: o.height * 0.035), cornerWidth: 1, cornerHeight: 1)
                path.addRoundedRect(in: CGRect(x: o.minX - side, y: o.maxY - o.height * 0.27, width: side + 1, height: o.height * 0.06), cornerWidth: 1, cornerHeight: 1)
                path.addRoundedRect(in: CGRect(x: o.minX - side, y: o.maxY - o.height * 0.35, width: side + 1, height: o.height * 0.06), cornerWidth: 1, cornerHeight: 1)
                path.addRoundedRect(in: CGRect(x: o.maxX - 1, y: o.maxY - o.height * 0.33, width: side + 1, height: o.height * 0.1), cornerWidth: 1, cornerHeight: 1)
            } else {
                path.addRoundedRect(in: CGRect(x: o.maxX - 1, y: o.maxY - o.height * 0.3, width: side + 1, height: o.height * 0.09), cornerWidth: 1, cornerHeight: 1)
                path.addRoundedRect(in: CGRect(x: o.maxX - 1, y: o.maxY - o.height * 0.47, width: side + 1, height: o.height * 0.13), cornerWidth: 1, cornerHeight: 1)
            }
            buttons.path = path
        case .mac:
            body.fillColor = NSColor(white: 0.93, alpha: 1).cgColor
            edge.strokeColor = NSColor(white: 0.72, alpha: 1).cgColor
            buttons.path = nil
            lights.frame = CGRect(x: o.minX + 12, y: o.maxY - layout.titleBar / 2 - 6, width: 52, height: 12)
            caption.frame = CGRect(x: o.minX + 70, y: o.maxY - layout.titleBar / 2 - 8, width: max(0, o.width - 140), height: 16)
        case .plain:
            break
        }
    }
}
