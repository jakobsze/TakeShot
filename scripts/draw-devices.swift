// Draws Takeshot's own device frames (laptop, phone, tablet) as transparent PNGs.
// Original generic designs: no logos, no notch or island, no copied artwork.
//
//   swift scripts/draw-devices.swift Resources/Devices
//
// Sizes and screen rects here must match `DeviceArt` in Compositing/DeviceChrome.swift.
import SwiftUI
import ImageIO
import UniformTypeIdentifiers

let scale: CGFloat = 4
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
func gray(_ v: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: v * 0.985, green: v * 0.993, blue: min(1, v * 1.015), alpha: a) }
func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath { RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: r).cgPath }
func rounded(_ r: CGRect, top: CGFloat, bottom: CGFloat) -> CGPath {
    UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom, bottomTrailingRadius: bottom,
                           topTrailingRadius: top, style: .continuous).path(in: r).cgPath
}

extension CGContext {
    func fill(_ path: CGPath, _ color: CGColor) { addPath(path); setFillColor(color); fillPath() }
    /// Gradient across the path's box, top to bottom or (`across`) left to right.
    func fill(_ path: CGPath, _ stops: [(CGFloat, CGColor)], across: Bool = false) {
        saveGState(); addPath(path); clip()
        let b = path.boundingBox
        let g = CGGradient(colorsSpace: srgb, colors: stops.map { $0.1 } as CFArray, locations: stops.map { $0.0 })!
        drawLinearGradient(g, start: CGPoint(x: b.minX, y: b.minY),
                           end: across ? CGPoint(x: b.maxX, y: b.minY) : CGPoint(x: b.minX, y: b.maxY), options: [])
        restoreGState()
    }
    func stroke(_ path: CGPath, _ color: CGColor, _ width: CGFloat) {
        addPath(path); setStrokeColor(color); setLineWidth(width); strokePath()
    }
    func punch(_ path: CGPath) { saveGState(); setBlendMode(.clear); addPath(path); fillPath(); restoreGState() }
    func lens(_ c: CGPoint, _ r: CGFloat) {
        func dot(_ r: CGFloat, _ col: CGColor, _ dx: CGFloat = 0, _ dy: CGFloat = 0) {
            setFillColor(col); fillEllipse(in: CGRect(x: c.x + dx - r, y: c.y + dy - r, width: r * 2, height: r * 2))
        }
        dot(r, gray(0.15)); dot(r * 0.74, gray(0.04))
        dot(r * 0.46, CGColor(srgbRed: 0.10, green: 0.15, blue: 0.27, alpha: 1))
        dot(r * 0.16, gray(0.85, 0.8), -r * 0.2, -r * 0.22)
    }
}

/// `body` draws in points with a top-left origin.
func draw(_ name: String, _ size: CGSize, _ body: (CGContext) -> Void) {
    let w = Int(size.width * scale), h = Int(size.height * scale)
    let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.translateBy(x: 0, y: CGFloat(h)); c.scaleBy(x: scale, y: -scale)
    body(c)
    let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(name + ".png")
    let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, c.makeImage()!, nil)
    guard CGImageDestinationFinalize(d) else { fatalError("could not write \(url.path)") }
    print("\(name).png \(w)x\(h)")
}

/// A metal shell with a black glass front, for the phone and the tablet.
func slab(_ c: CGContext, _ r: CGRect, radius: CGFloat, rim: CGFloat) {
    let shell = rounded(r, radius)
    c.fill(shell, [(0, gray(0.66)), (0.06, gray(0.46)), (0.5, gray(0.38)), (0.94, gray(0.42)), (1, gray(0.26))])
    c.stroke(rounded(r.insetBy(dx: 0.5, dy: 0.5), radius - 0.5), gray(0.82, 0.55), 0.8)
    c.fill(rounded(r.insetBy(dx: rim - 0.9, dy: rim - 0.9), radius - rim + 0.9), gray(0.13))
    c.fill(rounded(r.insetBy(dx: rim, dy: rim), radius - rim), gray(0.018))
}

// MARK: Laptop: 16:10 screen, camera in the top bezel, hinge bar, slim flat base.
draw("laptop", CGSize(width: 1216, height: 694)) { c in
    let lid = CGRect(x: 114, y: 2, width: 988, height: 646)
    let screen = CGRect(x: 130, y: 26, width: 956, height: 597.5)
    c.fill(rounded(lid, top: 20, bottom: 5), [(0, gray(0.80)), (0.03, gray(0.62)), (1, gray(0.50))])
    c.stroke(rounded(lid.insetBy(dx: 0.5, dy: 0.5), top: 19.5, bottom: 4.5), gray(0.95, 0.5), 0.8)
    c.fill(rounded(lid.insetBy(dx: 3, dy: 3), top: 17, bottom: 3), gray(0.02))
    c.lens(CGPoint(x: 608, y: 15.5), 3.4)
    c.punch(rounded(screen, 6))
    // Hinge bar.
    let hinge = CGRect(x: 190, y: 645, width: 836, height: 13)
    c.fill(rounded(hinge, 3), [(0, gray(0.10)), (0.35, gray(0.30)), (1, gray(0.07))])
    // Base: shading along its length, then light from above, then the edge details.
    let base = CGRect(x: 6, y: 655, width: 1204, height: 31)
    // Feet, behind the base.
    for x in [120.0, 1006.0] { c.fill(rounded(CGRect(x: x, y: 682, width: 90, height: 9), 4), gray(0.10)) }
    let shape = rounded(base, top: 5, bottom: 19)
    c.fill(shape, [(0, gray(0.50)), (0.012, gray(0.78)), (0.05, gray(0.70)), (0.5, gray(0.77)),
                   (0.95, gray(0.70)), (0.988, gray(0.78)), (1, gray(0.50))], across: true)
    c.fill(shape, [(0, gray(1, 0.55)), (0.07, gray(1, 0.12)), (0.36, gray(1, 0)), (0.40, gray(0, 0.16)),
                   (0.46, gray(1, 0.14)), (0.6, gray(0, 0.05)), (1, gray(0, 0.50))])
}

// MARK: Phone: camera and speaker in the bezel, so nothing covers the recording.
draw("phone", CGSize(width: 432, height: 906)) { c in
    // Volume and power, both on the right.
    for (y, h) in [(196.0, 104.0), (334.0, 62.0)] {
        c.fill(rounded(CGRect(x: 423, y: y, width: 7, height: h), 2.4), [(0, gray(0.62)), (0.1, gray(0.42)), (0.9, gray(0.36)), (1, gray(0.2))])
    }
    slab(c, CGRect(x: 4, y: 2, width: 422, height: 902), radius: 50, rim: 4)
    c.fill(rounded(CGRect(x: 185, y: 13.2, width: 60, height: 4), 2), gray(0.13))
    c.lens(CGPoint(x: 262, y: 15.2), 4)
    c.punch(rounded(CGRect(x: 18, y: 26, width: 394, height: 854), 34))
}

// MARK: Tablet: landscape, 16:10, camera in the middle of the long side.
draw("tablet", CGSize(width: 1120, height: 724)) { c in
    for (x, w) in [(92.0, 52.0), (164.0, 104.0)] {
        c.fill(rounded(CGRect(x: x, y: 1, width: w, height: 7), 2.4), [(0, gray(0.72)), (1, gray(0.4))])
    }
    slab(c, CGRect(x: 2, y: 4, width: 1116, height: 718), radius: 38, rim: 4)
    c.lens(CGPoint(x: 560, y: 19), 4.2)
    c.punch(rounded(CGRect(x: 32, y: 33, width: 1056, height: 660), 12))
}
