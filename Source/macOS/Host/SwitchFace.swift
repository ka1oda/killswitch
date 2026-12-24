import AppKit
import CoreText

enum SwitchFace {
    static let background = NSColor(srgbRed: 0.055, green: 0.065, blue: 0.061, alpha: 1)
    static let mint = NSColor(srgbRed: 0.63, green: 0.96, blue: 0.75, alpha: 1)

}

/// ASCII power symbol drawn as live text, so the characters stay sharp at any size and on Retina.
/// The 3D model (an extruded open ring and a stem) is projected once into 64 frames of character cells;
/// a timer steps through the frames. Same geometry as scripts/render-power.py.
final class RockerButton: NSButton {
    private struct Row {
        let row: Int
        let firstColumn: Int
        let glyphs: [(Character, CGFloat)?]
    }

    /// Layout of the model in a 480 × 480 square: 11 × 15 point cells (same look as the Dock icon).
    private static let canvas: CGFloat = 480
    private static let cellWidth: CGFloat = 11
    private static let cellHeight: CGFloat = 15
    private static let fontSize: CGFloat = 15
    private static let frames: [[Row]] = buildFrames()

    private var frameIndex = 0
    private var position: SwitchPosition?
    /// Protection is on but the apps are paused: the symbol turns orange like the "Apps paused" title.
    private var paused = false
    private var color = NSColor.systemOrange
    private var timer: Timer?
    private var appearanceObserver: NSObjectProtocol?
    private var occlusionObserver: NSObjectProtocol?
    /// Typeset rows of each frame for the current size and colour: building ~1500 glyph runs per
    /// frame is the expensive part, so each frame is laid out once and then only drawn.
    private var lineCache: [Int: [(line: CTLine, x: CGFloat, baseline: CGFloat)]] = [:]
    private var cacheKey = ""

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    func display(_ newPosition: SwitchPosition, paused newPaused: Bool = false) {
        if appearanceObserver == nil {
            appearanceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.restartTimer() }
                }
        }
        guard position != newPosition || paused != newPaused else { return }
        position = newPosition
        paused = newPaused
        switch newPosition {
        case _ where newPaused: color = .systemOrange
        case .on: color = SwitchFace.mint
        case .off: color = NSColor(srgbRed: 1, green: 0.43, blue: 0.43, alpha: 1)
        case .checking: color = NSColor(srgbRed: 1, green: 0.71, blue: 0.27, alpha: 1)
        }
        lineCache = [:]
        restartTimer()
        needsDisplay = true
    }

    /// One turn is 64 frames: off — 8 s, on — 5 s, checking — 2.5 s.
    private func restartTimer() {
        timer?.invalidate()
        timer = nil
        // Animate only while the window is actually on screen: a closed, minimised or covered
        // window costs nothing.
        guard let window, position != nil, window.occlusionState.contains(.visible),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let turn: TimeInterval = position == .checking || paused ? 2.5 : (position == .on ? 5 : 8)
        let tick = Timer(timeInterval: turn / 64, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                // Another tab is open: the button is hidden, nothing to animate.
                guard let self, !self.isHiddenOrHasHiddenAncestor else { return }
                self.frameIndex = (self.frameIndex + 1) % Self.frames.count
                self.needsDisplay = true
            }
        }
        RunLoop.main.add(tick, forMode: .common)
        timer = tick
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
        occlusionObserver = nil
        if let window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.restartTimer() }
                }
        }
        restartTimer()
    }

    override func draw(_ dirtyRect: NSRect) {
        let side = min(bounds.width, bounds.height)
        guard side > 0, !Self.frames.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        let ink = isHighlighted ? color.withAlphaComponent(0.7) : color
        let key = "\(side)|\(ink)"
        if key != cacheKey { lineCache = [:]; cacheKey = key }
        let lines = lineCache[frameIndex] ?? typeset(frame: frameIndex, side: side, ink: ink)
        lineCache[frameIndex] = lines
        context.saveGState()
        // The view is flipped (y down); flip the text so glyphs stay upright.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for item in lines {
            context.textPosition = CGPoint(x: item.x, y: item.baseline)
            CTLineDraw(item.line, context)
        }
        context.restoreGState()
    }

    private func typeset(frame: Int, side: CGFloat, ink: NSColor) -> [(line: CTLine, x: CGFloat, baseline: CGFloat)] {
        let scale = side / Self.canvas
        let originX = bounds.midX - side / 2
        let originY = bounds.midY - side / 2
        let font = NSFont(name: "Menlo-Bold", size: Self.fontSize * scale)
            ?? .monospacedSystemFont(ofSize: Self.fontSize * scale, weight: .bold)
        let advance = ("M" as NSString).size(withAttributes: [.font: font]).width
        let pitch = Self.cellWidth * scale
        let lineHeight = font.ascender - font.descender
        let kern = pitch - advance
        let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        var result: [(line: CTLine, x: CGFloat, baseline: CGFloat)] = []
        for row in Self.frames[frame] {
            let text = NSMutableAttributedString()
            for cell in row.glyphs {
                let character = cell.map { String($0.0) } ?? " "
                let alpha = cell?.1 ?? 0
                text.append(NSAttributedString(string: character, attributes: [
                    .font: font, .kern: kern, colorKey: ink.withAlphaComponent(alpha).cgColor]))
            }
            // Cell centres sit at (column × cellWidth, row × cellHeight) of the 480 square.
            let x = originX + CGFloat(row.firstColumn) * pitch - advance / 2
            let top = originY + CGFloat(row.row) * Self.cellHeight * scale - lineHeight / 2
            result.append((CTLineCreateWithAttributedString(text), x, top + font.ascender))
        }
        return result
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        lineCache = [:]
    }

    private static func buildFrames() -> [[Row]] {
        typealias Point = (x: Double, y: Double, z: Double, nx: Double, ny: Double, nz: Double)
        var points: [Point] = []
        func sample(_ x: Double, _ y: Double, _ z: Double, _ nx: Double, _ ny: Double, _ nz: Double) {
            points.append((x, y, z, nx, ny, nz))
        }
        let rad = Double.pi / 180
        for i in 0...320 {
            let a = (36 + 288 * Double(i) / 320) * rad
            for r in stride(from: 64.0, to: 84, by: 2) {
                for side in [-1.0, 1.0] { sample(r * sin(a), r * cos(a), side * 24, 0, 0, side) }
                if i == 0 || i == 320 {
                    let sign = i == 0 ? -1.0 : 1.0
                    for z in stride(from: -24.0, through: 24, by: 2) {
                        sample(r * sin(a), r * cos(a), z, sign * cos(a), -sign * sin(a), 0)
                    }
                }
            }
            for z in stride(from: -24.0, through: 24, by: 2) {
                for (r, sign) in [(64.0, -1.0), (83.0, 1.0)] {
                    sample(r * sin(a), r * cos(a), z, sign * sin(a), sign * cos(a), 0)
                }
            }
        }
        for x in stride(from: -11.0, through: 11, by: 2) {
            for y in stride(from: 12.0, to: 94, by: 2) {
                for side in [-1.0, 1.0] { sample(x, y, side * 24, 0, 0, side) }
                for z in stride(from: -24.0, through: 24, by: 2) {
                    if abs(x) == 11 { sample(x, y, z, x / 11, 0, 0) }
                    if y == 12 || y == 92 { sample(x, y, z, 0, y == 92 ? 1 : -1, 0) }
                }
            }
        }
        let bright = Array("@#%="), dim = Array(":+x*")
        var result: [[Row]] = []
        for frame in 0..<64 {
            let yaw = -23 * rad + 2 * Double.pi * Double(frame) / 64
            let co = cos(yaw), si = sin(yaw)
            var cells: [Int: (depth: Double, light: Double)] = [:]
            for p in points {
                let tx = p.x * co + p.z * si
                let depth = p.z * co - p.x * si
                let column = Int(((240 + tx * 2.38) / Double(cellWidth)).rounded())
                let row = Int(((240 - p.y * 2.38) / Double(cellHeight)).rounded())
                let key = row * 1000 + column
                if let existing = cells[key], existing.depth >= depth { continue }
                let light = max(0, -(p.nx * co + p.nz * si) * 0.35 + p.ny * 0.38 + (p.nz * co - p.nx * si) * 0.70)
                cells[key] = (depth, light)
            }
            var byRow: [Int: [Int: (Character, CGFloat)]] = [:]
            for (key, value) in cells {
                let row = key / 1000, column = key % 1000
                let set = value.light > 0.35 ? bright : dim
                let glyph = set[((column * 3 + row) % 4 + 4) % 4]
                let alpha = CGFloat(min(255, Int(132 + 180 * value.light))) / 255
                byRow[row, default: [:]][column] = (glyph, alpha)
            }
            var rows: [Row] = []
            for row in byRow.keys.sorted() {
                guard let line = byRow[row], let first = line.keys.min(), let last = line.keys.max() else { continue }
                rows.append(Row(row: row, firstColumn: first, glyphs: (first...last).map { line[$0] }))
            }
            result.append(rows)
        }
        return result
    }

    deinit {
        if let appearanceObserver { NSWorkspace.shared.notificationCenter.removeObserver(appearanceObserver) }
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
    }
}

final class DashboardGrid: NSView {
    private lazy var wallpaper = Bundle.main.image(forResource: "Aurora")
    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        bounds.clip()
        SwitchFace.background.setFill()
        bounds.fill()
        guard let wallpaper, bounds.width > 0, bounds.height > 0 else { return }
        let scale = max(bounds.width / wallpaper.size.width, bounds.height / wallpaper.size.height)
        let size = NSSize(width: wallpaper.size.width * scale, height: wallpaper.size.height * scale)
        wallpaper.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                                  width: size.width, height: size.height))
    }
}

final class GlassPanel: NSView {
    private let rimMask = CAShapeLayer()
    private var rimLayer: CAGradientLayer?
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        rimLayer?.frame = bounds
        rimMask.frame = bounds
        rimMask.path = CGPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), cornerWidth: 13,
                              cornerHeight: 13, transform: nil)
        rimMask.fillColor = nil
        rimMask.strokeColor = NSColor.white.cgColor
        rimMask.lineWidth = 1.7
    }

    init() {
        super.init(frame: .zero)
        let surface: NSView
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .clear
            glass.cornerRadius = 14
            glass.tintColor = NSColor(srgbRed: 0.12, green: 0.24, blue: 0.20, alpha: 0.06)
            surface = glass
        } else {
            let glass = NSVisualEffectView()
            glass.material = .underWindowBackground
            glass.blendingMode = .withinWindow
            glass.state = .active
            surface = glass
        }
        surface.alphaValue = 0.63
        surface.frame = bounds
        surface.autoresizingMask = [.width, .height]
        addSubview(surface)
        // A graded rim keeps the bevel visible even on the dark portions of the wallpaper.
        let bevel = CAGradientLayer()
        bevel.colors = [NSColor.white.withAlphaComponent(0.74).cgColor,
                        NSColor.white.withAlphaComponent(0.05).cgColor,
                        SwitchFace.mint.withAlphaComponent(0.44).cgColor]
        bevel.startPoint = CGPoint(x: 0.16, y: 1)
        bevel.endPoint = CGPoint(x: 0.88, y: 0)
        bevel.mask = rimMask
        wantsLayer = true
        layer?.addSublayer(bevel)
        rimLayer = bevel
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.borderWidth = 0.8
        layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        layer?.masksToBounds = true
    }
    override func draw(_ dirtyRect: NSRect) {
        let rim = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.6, dy: 0.6), xRadius: 14, yRadius: 14)
        NSGradient(colors: [NSColor(srgbRed: 0.58, green: 0.80, blue: 0.71, alpha: 0.085),
                            NSColor(white: 0.12, alpha: 0.045),
                            NSColor(srgbRed: 0.22, green: 0.41, blue: 0.34, alpha: 0.075)])?
            .draw(in: rim, angle: -75)
        NSColor.white.withAlphaComponent(0.22).setStroke()
        rim.lineWidth = 0.7
        rim.stroke()
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// Shared glass layout for every page (statistics, settings, applications), so they look the same.
extension GlassPanel {
    /// A glass card with a title and content. `alignment` is `.width` for full-width rows,
    /// `.leading` for buttons and checkboxes that keep their own size.
    static func card(_ title: String, _ content: [NSView],
                     alignment: NSLayoutConstraint.Attribute = .width, spacing: CGFloat = 7) -> GlassPanel {
        let panel = GlassPanel()
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.alignment = .left
        let body = NSStackView(views: [heading] + content)
        body.orientation = .vertical
        body.alignment = alignment
        body.spacing = spacing
        body.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 14),
            body.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -14),
            body.topAnchor.constraint(equalTo: panel.topAnchor, constant: 11),
            body.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -13),
        ])
        // `.width` alone does not stretch the rows: they kept their own width and slid to the right edge,
        // title included. Pin every row (and always the title) to the card's full width.
        let stretched = alignment == .width ? body.arrangedSubviews : [heading]
        for view in stretched {
            view.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        }
        return panel
    }

    /// Lets a wrapping label inside a `.leading` card use the card's full width.
    func fitToWidth(_ label: NSView) {
        label.widthAnchor.constraint(equalTo: widthAnchor, constant: -28).isActive = true
    }

    /// The translucent rounded row used inside cards (statistics lines, leak checks, apps).
    static func styleRow(_ row: NSView) {
        row.wantsLayer = true
        row.layer?.cornerRadius = 8
        row.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.034).cgColor
        row.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        row.layer?.borderWidth = 0.65
    }
}
