import Foundation
import CoreGraphics

/// Where everything sits on the output canvas, in top-left-origin pixel
/// space. Shared by the renderer and by editor overlays (mask/zoom-target
/// handles on the preview) so they always agree.
struct FrameGeometry {
    let canvas: CGSize
    /// Scale factor relative to a 1080p canvas (for px-based style values).
    let unit: CGFloat
    /// The padded area the card is fitted into.
    let available: CGRect
    /// The rounded "window" card including frame chrome/border.
    let card: CGRect
    /// Where the (zoomed) recording pixels are drawn.
    let content: CGRect
    let titleBarHeight: CGFloat
    let border: CGFloat
    let cornerRadius: CGFloat
    /// Device drawn around the card (`DeviceChrome`).
    var device: DeviceFrame = .none
    /// For a device with artwork (`DeviceArt`): the art and where the whole
    /// device sits. The card is then the art's screen and the recording is
    /// fitted inside it on black.
    var deviceArt: DeviceArt?
    var deviceRect: CGRect = .null

    init(style: StyleConfig, sourceSize: CGSize, canvas: CGSize, sideBySide: Bool = false) {
        self.canvas = canvas
        let short = min(canvas.width, canvas.height)
        unit = short / 1080
        let pad = CGFloat(style.padding) * short
        var avail = CGRect(x: pad, y: pad, width: max(10, canvas.width - pad * 2), height: max(10, canvas.height - pad * 2))
        if sideBySide {
            let gap = max(pad * 0.5, 24 * unit)
            if canvas.width >= canvas.height {
                avail.size.width = (avail.width - gap) * 0.64
            } else {
                avail.size.height = (avail.height - gap) * 0.64
            }
        }
        // Room for a device frame: its bezel all round, plus a laptop's base or
        // a display's stand below.
        device = sideBySide ? .none : style.deviceFrame
        let ar = sourceSize.height > 0 ? sourceSize.width / sourceSize.height : 16.0 / 9
        let art = DeviceArt.spec(device, sourceAspect: ar, customName: style.customFrameName)
        // A loaded frame that is gone (removed, or a project from another Mac): no frame.
        if device == .custom, art == nil { device = .none }
        deviceArt = art
        switch device {
        case _ where art != nil: break
        case .none, .custom: break
        case .phone, .tablet: avail = avail.insetBy(dx: avail.width * 0.04, dy: avail.height * 0.04)
        case .laptop, .display:
            avail = avail.insetBy(dx: avail.width * 0.07, dy: avail.height * 0.03)
            avail.size.height -= avail.height * (device == .laptop ? 0.06 : 0.16)
        }
        available = avail

        if let art {
            // The whole device, at its own proportions, fitted in the padded area.
            let size = art.layoutSize
            let fit = avail.insetBy(dx: avail.width * 0.02, dy: avail.height * 0.02)
            let s = min(fit.width / size.width, fit.height / size.height)
            let dr = CGRect(x: fit.midX - size.width * s / 2, y: fit.midY - size.height * s / 2,
                            width: size.width * s, height: size.height * s)
            deviceRect = dr
            let sc = art.layoutScreen
            card = CGRect(x: dr.minX + sc.minX * s, y: dr.minY + sc.minY * s, width: sc.width * s, height: sc.height * s)
            // The recording fitted in the screen; black around it.
            let cw = min(card.width, card.height * ar), ch = cw / ar
            content = CGRect(x: card.midX - cw / 2, y: card.midY - ch / 2, width: cw, height: ch)
            titleBarHeight = 0
            border = 0
            cornerRadius = art.screenRadius * s
            return
        }

        switch style.windowFrame {
        case .macLight, .macDark: titleBarHeight = 30 * unit
        default: titleBarHeight = 0
        }
        border = style.windowFrame == .glass ? 12 * unit : CGFloat(style.insetPadding) * unit
        var radius = CGFloat(style.cornerRadius) * unit

        let w = max(2, min(avail.width - 2 * border, (avail.height - 2 * border - titleBarHeight) * ar))
        let h = w / ar
        // A phone's screen has large rounded corners.
        if device == .phone { radius = max(radius, min(w, h) * 0.09) }
        cornerRadius = radius
        let cardSize = CGSize(width: w + 2 * border, height: h + 2 * border + titleBarHeight)
        card = CGRect(x: avail.midX - cardSize.width / 2, y: avail.midY - cardSize.height / 2, width: cardSize.width, height: cardSize.height)
        content = CGRect(x: card.minX + border, y: card.minY + border + titleBarHeight, width: w, height: h)
    }

    /// The canvas the camera occupies in side-by-side layout.
    func sideCameraRect(style: StyleConfig) -> CGRect {
        let short = min(canvas.width, canvas.height)
        let pad = CGFloat(style.padding) * short
        let gap = max(pad * 0.5, 24 * unit)
        if canvas.width >= canvas.height {
            let x = available.maxX + gap
            let w = canvas.width - pad - x
            // Same height as the card and level with it, unless that would be too tall for the slot.
            let h = min(card.height, w * 1.25)
            return CGRect(x: x, y: card.midY - h / 2, width: w, height: h)
        } else {
            let y = available.maxY + gap
            let h = canvas.height - pad - y
            let w = min(card.width, h * 1.25)
            return CGRect(x: card.midX - w / 2, y: y, width: w, height: h)
        }
    }

    /// Output canvas size for a given export short side.
    static func canvasSize(style: StyleConfig, sourceSize: CGSize, shortSide: CGFloat) -> CGSize {
        let ratio: Double
        if style.aspectRatio == .custom {
            ratio = Double(style.customWidth) / Double(max(1, style.customHeight))
        } else {
            ratio = style.aspectRatio.ratio ?? (sourceSize.height > 0 ? Double(sourceSize.width / sourceSize.height) : 16.0 / 9)
        }
        var w: CGFloat
        var h: CGFloat
        if ratio >= 1 {
            h = shortSide
            w = shortSide * CGFloat(ratio)
        } else {
            w = shortSide
            h = shortSide / CGFloat(ratio)
        }
        // Encoders want even dimensions; cap the long edge at 8K-ish.
        let cap: CGFloat = 7680
        if max(w, h) > cap {
            let s = cap / max(w, h)
            w *= s
            h *= s
        }
        return CGSize(width: CGFloat(Int(w / 2) * 2), height: CGFloat(Int(h / 2) * 2))
    }

    /// The size of an exported file: the custom size exactly (rounded up to even), otherwise
    /// the aspect ratio at the chosen resolution.
    static func exportCanvasSize(style: StyleConfig, sourceSize: CGSize, shortSide: CGFloat) -> CGSize {
        guard style.aspectRatio == .custom else { return canvasSize(style: style, sourceSize: sourceSize, shortSide: shortSide) }
        let range = StyleConfig.customSizeRange
        func even(_ v: Int) -> CGFloat { let c = min(max(v, range.lowerBound), range.upperBound); return CGFloat(c + c % 2) }
        return CGSize(width: even(style.customWidth), height: even(style.customHeight))
    }

    /// Maps a normalized recording-space point (top-left origin) to canvas
    /// pixels (top-left origin) for a given viewport (normalized within the crop).
    func canvasPoint(forRecordingPoint p: CGPoint, crop: CGRect, viewport: CGRect) -> CGPoint {
        let cx = (p.x - crop.minX) / max(0.0001, crop.width)
        let cy = (p.y - crop.minY) / max(0.0001, crop.height)
        let vx = (cx - viewport.minX) / max(0.0001, viewport.width)
        let vy = (cy - viewport.minY) / max(0.0001, viewport.height)
        return CGPoint(x: content.minX + vx * content.width, y: content.minY + vy * content.height)
    }

    func recordingPoint(forCanvasPoint p: CGPoint, crop: CGRect, viewport: CGRect) -> CGPoint {
        let vx = (p.x - content.minX) / max(0.0001, content.width)
        let vy = (p.y - content.minY) / max(0.0001, content.height)
        let cx = viewport.minX + vx * viewport.width
        let cy = viewport.minY + vy * viewport.height
        return CGPoint(x: crop.minX + cx * crop.width, y: crop.minY + cy * crop.height)
    }

    func canvasRect(forRecordingRect r: CGRect, crop: CGRect, viewport: CGRect) -> CGRect {
        let a = canvasPoint(forRecordingPoint: CGPoint(x: r.minX, y: r.minY), crop: crop, viewport: viewport)
        let b = canvasPoint(forRecordingPoint: CGPoint(x: r.maxX, y: r.maxY), crop: crop, viewport: viewport)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }
}

extension CGRect {
    func lerp(to other: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: minX + (other.minX - minX) * t, y: minY + (other.minY - minY) * t,
               width: width + (other.width - width) * t, height: height + (other.height - height) * t)
    }
}

extension FrameGeometry {
    /// The same layout seen through a camera that zooms `scale`× into the
    /// canvas window starting at `origin` (top-left canvas coordinates): rects
    /// move and grow, and pixel sizes (corners, border, unit) grow with them.
    init(zooming other: FrameGeometry, scale s: CGFloat, origin o: CGPoint) {
        func z(_ r: CGRect) -> CGRect {
            CGRect(x: (r.minX - o.x) * s, y: (r.minY - o.y) * s, width: r.width * s, height: r.height * s)
        }
        canvas = other.canvas
        unit = other.unit * s
        available = z(other.available)
        card = z(other.card)
        content = z(other.content)
        titleBarHeight = other.titleBarHeight * s
        border = other.border * s
        cornerRadius = other.cornerRadius * s
        device = other.device
        deviceArt = other.deviceArt
        deviceRect = other.deviceRect.isNull ? .null : z(other.deviceRect)
    }
}
