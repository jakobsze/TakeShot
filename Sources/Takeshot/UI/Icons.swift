import SwiftUI
import AppKit

/// The app's icons are Tabler (tabler.io, MIT, Resources/Tabler). Call sites name an SF Symbol;
/// Resources/Tabler/map.json gives the Tabler icon for each, and a name missing there falls back
/// to the SF Symbol. TAKESHOT_ICONS=sf shows Apple's, for comparisons.
enum IconSet {
    static let tabler = ProcessInfo.processInfo.environment["TAKESHOT_ICONS"] != "sf"
}

/// An icon by its SF Symbol name. With Tabler, `size` is the icon's box in points (SF Symbols
/// follow the font instead); the image is a template, so it takes the foreground colour.
func symbolImage(_ name: String, size: CGFloat = 16) -> Image {
    if IconSet.tabler, let image = TablerIcons.image(for: name, size: size) {
        // Explicit: menu buttons draw a plain image in black otherwise.
        return Image(nsImage: image).renderingMode(.template)
    }
    return Image(systemName: name)
}

/// `NSImage` version for AppKit (menus, status item).
func symbolNSImage(_ name: String, size: CGFloat = 16) -> NSImage? {
    if IconSet.tabler, let image = TablerIcons.image(for: name, size: size) { return image }
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)
}

/// For menus with `.menuStyle(.borderlessButton)`: AppKit draws their label's image itself and
/// ignores the template flag of a plain image, so a Tabler icon gets its colour baked in
/// (`NSColor` system colours still follow light and dark).
func symbolImage(_ name: String, size: CGFloat = 16, baked color: NSColor) -> Image {
    guard IconSet.tabler, let image = TablerIcons.image(for: name, size: size) else { return Image(systemName: name) }
    let tinted = NSImage(size: image.size, flipped: false) { rect in
        image.draw(in: rect)
        color.set()
        rect.fill(using: .sourceAtop)
        return true
    }
    return Image(nsImage: tinted)
}

extension Label where Title == Text, Icon == Image {
    init<S: StringProtocol>(_ title: S, symbol: String, size: CGFloat = 16, baked color: NSColor) {
        self.init { Text(title) } icon: { symbolImage(symbol, size: size, baked: color) }
    }

    /// Like `Label(_:systemImage:)`, through `symbolImage`.
    init<S: StringProtocol>(_ title: S, symbol: String, size: CGFloat = 16) {
        self.init { Text(title) } icon: { symbolImage(symbol, size: size) }
    }
}

enum TablerIcons {
    private struct Icon { let paths: [CGPath]; let filled: Bool }

    private static let folder = Bundle.main.resourceURL?.appendingPathComponent("Tabler")
    private static let map: [String: String] = {
        guard let url = folder?.appendingPathComponent("map.json"), let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }()
    private static var icons: [String: Icon] = [:]
    private static var images: [String: NSImage] = [:]
    private static let lock = NSLock()

    /// Stroke width on Tabler's 24-unit grid (Tabler's own default is 2).
    static let strokeWidth: CGFloat = 1.75

    /// SF Symbol names that have a Tabler icon, sorted (for tests).
    static var mappedSymbols: [String] { map.keys.sorted() }

    static func image(for symbol: String, size: CGFloat) -> NSImage? {
        guard let name = map[symbol] else { return nil }
        let key = "\(name)@\(size)"
        lock.lock(); defer { lock.unlock() }
        if let cached = images[key] { return cached }
        guard let icon = load(name) else { return nil }
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            guard let cg = NSGraphicsContext.current?.cgContext else { return false }
            cg.scaleBy(x: rect.width / 24, y: rect.height / 24)
            cg.setStrokeColor(NSColor.black.cgColor)
            cg.setFillColor(NSColor.black.cgColor)
            cg.setLineWidth(strokeWidth)
            cg.setLineCap(.round)
            cg.setLineJoin(.round)
            for path in icon.paths {
                cg.addPath(path)
                if icon.filled { cg.fillPath() } else { cg.strokePath() }
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = name
        images[key] = image
        return image
    }

    private static func load(_ name: String) -> Icon? {
        if let icon = icons[name] { return icon }
        guard let url = folder?.appendingPathComponent("\(name).svg"),
              let svg = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let filled = svg.contains("fill=\"currentColor\"")
        var paths: [CGPath] = []
        var rest = svg[...]
        while let start = rest.range(of: " d=\"") {
            let tail = rest[start.upperBound...]
            guard let end = tail.firstIndex(of: "\"") else { break }
            if let path = SVGPath.parse(String(tail[..<end])) { paths.append(path) }
            rest = tail[end...]
        }
        guard !paths.isEmpty else { return nil }
        let icon = Icon(paths: paths, filled: filled)
        icons[name] = icon
        return icon
    }
}

/// SVG path data → CGPath. All commands, absolute and relative; arcs become Bézier curves.
enum SVGPath {
    static func parse(_ d: String) -> CGPath? {
        var scanner = Tokens(Array(d.utf8))
        let path = CGMutablePath()
        var current = CGPoint.zero, start = CGPoint.zero
        var lastControl: CGPoint? = nil, lastQuad: CGPoint? = nil
        var command: UInt8 = 0
        while let next = scanner.command(repeating: command) {
            command = next
            let relative = command >= 97
            let base = relative ? current : .zero
            func pt() -> CGPoint? {
                guard let x = scanner.number(), let y = scanner.number() else { return nil }
                return CGPoint(x: base.x + x, y: base.y + y)
            }
            var control: CGPoint? = nil, quad: CGPoint? = nil
            switch command | 32 {
            case 109: // m
                guard let p = pt() else { return nil }
                path.move(to: p); current = p; start = p
                command = relative ? 108 : 76 // following pairs are line-tos
            case 108: guard let p = pt() else { return nil }; path.addLine(to: p); current = p
            case 104: guard let x = scanner.number() else { return nil }
                current = CGPoint(x: base.x + x, y: current.y); path.addLine(to: current)
            case 118: guard let y = scanner.number() else { return nil }
                current = CGPoint(x: current.x, y: base.y + y); path.addLine(to: current)
            case 99:
                guard let c1 = pt(), let c2 = pt(), let p = pt() else { return nil }
                path.addCurve(to: p, control1: c1, control2: c2); control = c2; current = p
            case 115:
                let c1 = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                guard let c2 = pt(), let p = pt() else { return nil }
                path.addCurve(to: p, control1: c1, control2: c2); control = c2; current = p
            case 113:
                guard let c = pt(), let p = pt() else { return nil }
                path.addQuadCurve(to: p, control: c); quad = c; current = p
            case 116:
                let c = lastQuad.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                guard let p = pt() else { return nil }
                path.addQuadCurve(to: p, control: c); quad = c; current = p
            case 97:
                guard let rx = scanner.number(), let ry = scanner.number(), let angle = scanner.number(),
                      let large = scanner.flag(), let sweep = scanner.flag(), let p = pt() else { return nil }
                addArc(path, from: current, to: p, rx: rx, ry: ry, angle: angle, large: large, sweep: sweep)
                current = p
            case 122:
                path.closeSubpath(); current = start
            default: return nil
            }
            lastControl = control; lastQuad = quad
        }
        return path
    }

    /// Endpoint arc (SVG spec F.6) → centre form → Bézier segments of at most 90°.
    private static func addArc(_ path: CGMutablePath, from p0: CGPoint, to p1: CGPoint, rx: CGFloat, ry: CGFloat,
                               angle: CGFloat, large: Bool, sweep: Bool) {
        var rx = abs(rx), ry = abs(ry)
        guard rx > 0, ry > 0, p0 != p1 else { path.addLine(to: p1); return }
        let phi = angle * .pi / 180, cosP = cos(phi), sinP = sin(phi)
        let dx = (p0.x - p1.x) / 2, dy = (p0.y - p1.y) / 2
        let x1 = cosP * dx + sinP * dy, y1 = -sinP * dx + cosP * dy
        let scale = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if scale > 1 { rx *= sqrt(scale); ry *= sqrt(scale) }
        let num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
        let den = rx * rx * y1 * y1 + ry * ry * x1 * x1
        var k = sqrt(max(0, num / den)); if large == sweep { k = -k }
        let cx1 = k * rx * y1 / ry, cy1 = -k * ry * x1 / rx
        let cx = cosP * cx1 - sinP * cy1 + (p0.x + p1.x) / 2
        let cy = sinP * cx1 + cosP * cy1 + (p0.y + p1.y) / 2
        func ang(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat { atan2(ux * vy - uy * vx, ux * vx + uy * vy) }
        let t1 = ang(1, 0, (x1 - cx1) / rx, (y1 - cy1) / ry)
        var dt = ang((x1 - cx1) / rx, (y1 - cy1) / ry, (-x1 - cx1) / rx, (-y1 - cy1) / ry)
        if !sweep && dt > 0 { dt -= 2 * .pi } else if sweep && dt < 0 { dt += 2 * .pi }
        let segments = max(1, Int(ceil(abs(dt) / (.pi / 2))))
        let step = dt / CGFloat(segments), alpha = 4 / 3 * tan(step / 4)
        func point(_ t: CGFloat) -> (CGPoint, CGPoint) {
            let ex = rx * cos(t), ey = ry * sin(t), tx = -rx * sin(t), ty = ry * cos(t)
            return (CGPoint(x: cx + cosP * ex - sinP * ey, y: cy + sinP * ex + cosP * ey),
                    CGPoint(x: cosP * tx - sinP * ty, y: sinP * tx + cosP * ty))
        }
        var t = t1
        for i in 0..<segments {
            let (a, da) = point(t), (b, db) = point(t + step)
            let end = i == segments - 1 ? p1 : b
            path.addCurve(to: end, control1: CGPoint(x: a.x + alpha * da.x, y: a.y + alpha * da.y),
                          control2: CGPoint(x: b.x - alpha * db.x, y: b.y - alpha * db.y))
            t += step
        }
    }

    private struct Tokens {
        let s: [UInt8]; var i = 0
        init(_ s: [UInt8]) { self.s = s }
        mutating func skip() { while i < s.count, s[i] == 32 || s[i] == 44 || s[i] == 10 || s[i] == 9 || s[i] == 13 { i += 1 } }
        /// The next command letter, or the previous one again when numbers follow (implicit repeat).
        mutating func command(repeating last: UInt8) -> UInt8? {
            skip(); guard i < s.count else { return nil }
            let c = s[i]
            if (65...90).contains(c) || (97...122).contains(c) { i += 1; return c }
            return last == 0 || last | 32 == 122 ? nil : last
        }
        mutating func flag() -> Bool? {
            skip(); guard i < s.count, s[i] == 48 || s[i] == 49 else { return nil }
            defer { i += 1 }; return s[i] == 49
        }
        mutating func number() -> CGFloat? {
            skip(); let begin = i
            if i < s.count, s[i] == 45 || s[i] == 43 { i += 1 }
            var dot = false
            while i < s.count {
                let c = s[i]
                if c >= 48 && c <= 57 { i += 1 }
                else if c == 46 && !dot { dot = true; i += 1 }
                else if (c == 101 || c == 69), i + 1 < s.count { i += 1; if s[i] == 45 || s[i] == 43 { i += 1 } }
                else { break }
            }
            guard i > begin, let v = Double(String(decoding: s[begin..<i], as: UTF8.self)) else { i = begin; return nil }
            return CGFloat(v)
        }
    }
}

/// The 28 pt record / stop button: a disc with a dot or a square, in two colours.
struct RecordGlyph: View {
    var stop: Bool
    var outer: Color
    var inner: Color

    var body: some View {
        if IconSet.tabler {
            ZStack {
                Circle().fill(outer)
                symbolImage(stop ? "stop.circle.fill" : "record.circle.fill", size: stop ? 14 : 20).foregroundStyle(inner)
            }
            .frame(width: 28, height: 28)
        } else {
            Image(systemName: stop ? "stop.circle.fill" : "record.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(inner, outer)
                .font(.system(size: 28))
        }
    }
}
