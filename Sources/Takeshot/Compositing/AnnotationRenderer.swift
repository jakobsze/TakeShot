import Foundation
import AppKit
import CoreImage
import ImageIO

/// Maps annotation positions to canvas pixels (top-left origin) at one moment. Shared by the
/// renderer and the handles on the editor's preview, so they always agree.
struct AnnotationSpace {
    let canvas: CGSize
    let unit: CGFloat
    let crop: CGRect
    /// The recording's place without any zoom, and now.
    let restContent: CGRect
    let content: CGRect
    let viewport: CGRect

    /// How much bigger the recording is than without a zoom.
    var zoom: CGFloat { content.width / max(0.0001, viewport.width) / max(1, restContent.width) }
    func scale(_ a: Annotation) -> CGFloat { a.followsRecording ? zoom : 1 }

    func point(_ x: Double, _ y: Double, follows: Bool, resting: Bool = false) -> CGPoint {
        guard follows else { return CGPoint(x: CGFloat(x) * canvas.width, y: CGFloat(y) * canvas.height) }
        let area = resting ? restContent : content
        let view = resting ? CGRect(x: 0, y: 0, width: 1, height: 1) : viewport
        let cx = (CGFloat(x) - crop.minX) / max(0.0001, crop.width), cy = (CGFloat(y) - crop.minY) / max(0.0001, crop.height)
        return CGPoint(x: area.minX + (cx - view.minX) / max(0.0001, view.width) * area.width,
                       y: area.minY + (cy - view.minY) / max(0.0001, view.height) * area.height)
    }

    /// Inverse of `point`.
    func position(of p: CGPoint, follows: Bool, resting: Bool = false) -> CGPoint {
        guard follows else { return CGPoint(x: p.x / max(1, canvas.width), y: p.y / max(1, canvas.height)) }
        let area = resting ? restContent : content
        let view = resting ? CGRect(x: 0, y: 0, width: 1, height: 1) : viewport
        let cx = view.minX + (p.x - area.minX) / max(1, area.width) * view.width
        let cy = view.minY + (p.y - area.minY) / max(1, area.height) * view.height
        return CGPoint(x: crop.minX + cx * crop.width, y: crop.minY + cy * crop.height)
    }

    /// Switches between sticking to the recording and to the video, keeping the unzoomed place.
    func setFollows(_ follows: Bool, _ a: inout Annotation) {
        guard a.followsRecording != follows else { return }
        let p = position(of: point(a.x, a.y, follows: a.followsRecording, resting: true), follows: follows, resting: true)
        let q = position(of: point(a.tailX, a.tailY, follows: a.followsRecording, resting: true), follows: follows, resting: true)
        a.x = p.x; a.y = p.y; a.tailX = q.x; a.tailY = q.y
        a.followsRecording = follows
    }
}

extension RenderState {
    /// The same camera move as `FrameRenderer.render`.
    func annotationSpace(at t: Double, canvas: CGSize) -> AnnotationSpace {
        let style = project.style
        let normal = geometry(canvas: canvas)
        var content = normal.content
        let side = project.hasCameraVideo ? layoutAmount(.sideBySide, at: t) : 0
        if side > 0 { content = content.lerp(to: geometry(canvas: canvas, sideBySide: true).content, CGFloat(side)) }
        let (scale, focal) = viewport.state(at: t)
        var view = ViewportTrack.viewportRect(scale: scale, focal: focal)
        if style.zoomWholeScene, scale > 1.0001 {
            let s = CGFloat(scale)
            let focus = CGPoint(x: content.minX + view.midX * content.width, y: content.minY + view.midY * content.height)
            let w = canvas.width / s, h = canvas.height / s
            let ox = min(max(focus.x - w / 2, 0), canvas.width - w), oy = min(max(focus.y - h / 2, 0), canvas.height - h)
            content = CGRect(x: (content.minX - ox) * s, y: (content.minY - oy) * s, width: content.width * s, height: content.height * s)
            view = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        return AnnotationSpace(canvas: canvas, unit: normal.unit, crop: style.cropRect, restContent: normal.content, content: content, viewport: view)
    }
}

/// Draws text, arrows and pictures.
final class AnnotationRenderer: @unchecked Sendable {
    static let shared = AnnotationRenderer()

    private final class Box { let image: CGImage; init(_ i: CGImage) { image = i } }
    /// Drawn texts, arrows and picture frames, at most ~300 MB.
    private let cache: NSCache<NSString, Box> = { let c = NSCache<NSString, Box>(); c.totalCostLimit = 300 << 20; return c }()
    private let lock = NSLock()
    private var pictures: [String: Picture] = [:]

    private func cached(_ key: String, _ make: () -> CGImage?) -> CGImage? {
        if let hit = cache.object(forKey: key as NSString) { return hit.image }
        guard let image = make() else { return nil }
        cache.setObject(Box(image), forKey: key as NSString, cost: image.bytesPerRow * image.height)
        return image
    }

    // MARK: Frame

    /// Everything visible at source time `t`, over `output`. `screenAlpha`: how visible the
    /// recording is (it goes away in a camera-only layout, and so does what is attached to it).
    func draw(over output: CIImage, state: RenderState, t: Double, outputTime: Double, canvas: CGSize, screenAlpha: Double) -> CIImage {
        let visible = state.project.annotations.filter { t >= $0.start && t <= $0.end }
        guard !visible.isEmpty else { return output }
        let space = state.annotationSpace(at: t, canvas: canvas)
        var result = output
        for a in visible {
            // Animations run in the finished video's time, whatever the clip's speed.
            let begin = state.clipMap.outputTimeClamped(atSource: a.start), finish = state.clipMap.outputTimeClamped(atSource: a.end)
            var look = Self.look(a, elapsed: outputTime - begin, length: max(0.01, finish - begin))
            if a.followsRecording { look.alpha *= screenAlpha * edgeFade(a, space) }
            guard look.alpha > 0.003, let image = layer(a, folder: state.folder, space: space, look: look, elapsed: outputTime - begin) else { continue }
            result = Self.alpha(image, look.alpha).composited(over: result)
        }
        return result
    }

    /// Attached to the recording and zoomed out of view: fades near the recording's edge instead
    /// of floating over the background.
    private func edgeFade(_ a: Annotation, _ s: AnnotationSpace) -> Double {
        func outside(_ p: CGPoint, _ r: CGRect) -> CGFloat { max(0, r.minX - p.x, p.x - r.maxX, r.minY - p.y, p.y - r.maxY) }
        let now = outside(s.point(a.x, a.y, follows: true), s.content)
        let rest = outside(s.point(a.x, a.y, follows: true, resting: true), s.restContent) * max(1, s.zoom)
        return Double(1 - min(1, max(0, now - rest) / (40 * s.unit)))
    }

    struct Look { var alpha = 1.0, dx = 0.0, dy = 0.0, scale = 1.0, reveal = 1.0 }

    static func look(_ a: Annotation, elapsed e: Double, length: Double) -> Look {
        var l = Look()
        guard a.animation != .none else { return l }
        let entrance = max(0.001, a.entrance(length: length))
        let p = min(1, max(0, e / entrance)), ease = 1 - pow(1 - p, 3)
        switch a.animation {
        case .none: break
        case .fade: l.alpha = p
        case .rise: l.alpha = p; l.dy = 46 * (1 - ease)
        case .slide: l.alpha = p; l.dx = -140 * (1 - ease)
        case .pop:
            l.alpha = min(1, p * 2.5)
            let q = p - 1
            l.scale = 0.5 + 0.5 * (1 + 2.7 * q * q * q + 1.7 * q * q)
        case .typewriter: l.reveal = a.kind == .arrow ? ease : p
        case .pulse:
            l.alpha = p
            l.scale = 1 + 0.05 * sin(2 * .pi * e / 1.2)
        }
        l.alpha *= min(1, max(0, (length - e) / min(0.25, length / 3)))
        return l
    }

    private static func alpha(_ image: CIImage, _ a: Double) -> CIImage {
        guard a < 0.999 else { return image }
        let v = CGFloat(a)
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: v, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: v, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: v, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: v),
        ])
    }

    // MARK: Layers

    private func layer(_ a: Annotation, folder: URL, space: AnnotationSpace, look: Look, elapsed: Double) -> CIImage? {
        let zoom = space.scale(a)
        // Drawn at a whole multiple of the unzoomed size and scaled down, so a running zoom
        // neither redraws it on every frame nor shows it blurry.
        let raster = min(4, max(1, ceil(zoom - 0.01)))
        let tip = space.point(a.x, a.y, follows: a.followsRecording)
        let image: CGImage?
        var shown: CGFloat // image pixels → canvas pixels
        var angle: CGFloat = 0
        var center = tip
        /// The point of the image that sits at `center`, in image pixels (y up).
        var anchor = CGPoint.zero
        switch a.kind {
        case .text:
            image = text(a, space: space, raster: raster, characters: look.reveal >= 1 ? nil : Int((Double(a.text.count) * look.reveal).rounded(.down)))
            shown = zoom / raster
            if let image { anchor = CGPoint(x: CGFloat(image.width) / 2, y: CGFloat(image.height) / 2) }
        case .arrow:
            let tail = space.point(a.tailX, a.tailY, follows: a.followsRecording)
            let length = hypot(tip.x - tail.x, tip.y - tail.y) / max(0.001, zoom)
            let thick = Self.arrowThickness(a, unit: space.unit)
            image = arrow(length: (length * raster).rounded(), progress: look.reveal, thickness: thick * raster, colorHex: a.colorHex)
            shown = zoom / raster
            angle = atan2(tail.y - tip.y, tip.x - tail.x)
            center = CGPoint(x: (tip.x + tail.x) / 2, y: (tip.y + tail.y) / 2)
            if let image { anchor = CGPoint(x: CGFloat(image.width) / 2, y: CGFloat(image.height) / 2) }
        case .image:
            guard let file = a.imageFile else { return nil }
            image = picture(folder.appendingPathComponent(Annotation.imageFolder).appendingPathComponent(file), at: elapsed)
            guard let image else { return nil }
            shown = CGFloat(a.imageWidth) * space.canvas.width * zoom / CGFloat(max(1, image.width))
            anchor = CGPoint(x: CGFloat(image.width) / 2, y: CGFloat(image.height) / 2)
        }
        guard let image else { return nil }
        shown *= CGFloat(look.scale)
        let x = center.x + CGFloat(look.dx) * space.unit * zoom, y = space.canvas.height - center.y - CGFloat(look.dy) * space.unit * zoom
        let transform = CGAffineTransform(translationX: -anchor.x, y: -anchor.y)
            .concatenating(CGAffineTransform(scaleX: shown, y: shown))
            .concatenating(CGAffineTransform(rotationAngle: angle))
            .concatenating(CGAffineTransform(translationX: x, y: y))
        return CIImage(cgImage: image).transformed(by: transform, highQualityDownsample: true)
    }

    /// Size on an unzoomed canvas, for the selection box (nil for arrows).
    func boxSize(_ a: Annotation, folder: URL, space: AnnotationSpace) -> CGSize? {
        switch a.kind {
        case .arrow: return nil
        case .text: return text(a, space: space, raster: 1, characters: nil).map { CGSize(width: $0.width, height: $0.height) }
        case .image:
            let w = CGFloat(a.imageWidth) * space.canvas.width
            guard let file = a.imageFile,
                  let image = picture(folder.appendingPathComponent(Annotation.imageFolder).appendingPathComponent(file), at: 0)
            else { return CGSize(width: w, height: w * 0.6) }
            return CGSize(width: w, height: w * CGFloat(image.height) / CGFloat(max(1, image.width)))
        }
    }

    static func arrowThickness(_ a: Annotation, unit: CGFloat) -> CGFloat { 11 * unit * CGFloat(a.size) }

    // MARK: Text

    /// `characters`: only the first ones are visible (typewriter); the rest keeps its place.
    private func text(_ a: Annotation, space: AnnotationSpace, raster: CGFloat, characters: Int?) -> CGImage? {
        guard !a.text.isEmpty else { return nil }
        let font = 46 * space.unit * CGFloat(a.size) * raster
        let wrap = space.canvas.width * 0.86 * raster
        let key = "t|\(a.text)|\(Int(font * 10))|\(Int(wrap))|\(a.colorHex)|\(a.background.rawValue)|\(characters ?? -1)"
        return cached(key) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            let string = NSMutableAttributedString(string: a.text, attributes: [
                .font: NSFont.systemFont(ofSize: font, weight: .semibold),
                .foregroundColor: NSColor(cgColor: CGColor.fromHex(a.colorHex)) ?? .white,
                .paragraphStyle: paragraph,
            ])
            if let characters {
                let seen = a.text.prefix(characters).utf16.count
                string.addAttribute(.foregroundColor, value: NSColor.clear, range: NSRange(location: seen, length: string.length - seen))
            }
            let setter = CTFramesetterCreateWithAttributedString(string)
            let padX = font * 0.6, padY = font * 0.36
            let size = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil, CGSize(width: max(10, wrap - padX * 2), height: .greatestFiniteMagnitude), nil)
            let w = Int(ceil(size.width + padX * 2)), h = Int(ceil(size.height + padY * 2))
            guard let ctx = Self.context(w, h) else { return nil }
            if a.background != .none {
                ctx.addPath(ContinuousCorners.path(in: CGRect(x: 0, y: 0, width: w, height: h), radius: min(CGFloat(h) / 2, font * 0.42)))
                ctx.setFillColor(a.background == .dark ? CGColor(gray: 0.06, alpha: 0.82) : CGColor(gray: 1, alpha: 0.94))
                ctx.fillPath()
            } else {
                // Keeps it readable over any picture.
                ctx.setShadow(offset: CGSize(width: 0, height: -font * 0.03), blur: font * 0.2, color: CGColor(gray: 0, alpha: 0.6))
            }
            let path = CGPath(rect: CGRect(x: padX, y: padY, width: ceil(size.width) + 1, height: ceil(size.height)), transform: nil)
            CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), path, nil), ctx)
            return ctx.makeImage()
        }
    }

    private static func context(_ w: Int, _ h: Int) -> CGContext? {
        guard w > 0, h > 0, w <= 16384, h <= 16384 else { return nil }
        return CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    // MARK: Arrow

    /// Points right, in the middle of the image. `progress` < 1: drawn only that far from its tail.
    private func arrow(length: CGFloat, progress: Double, thickness t: CGFloat, colorHex: String) -> CGImage? {
        guard length >= 2, t > 0.2, progress > 0.01 else { return nil }
        let key = "a|\(Int(length))|\(Int(progress * 200))|\(Int(t * 10))|\(colorHex)"
        return cached(key) {
            let pad = t * 2, headFull = t * 4.2
            let w = Int(ceil(length + pad * 2)), h = Int(ceil(t * 5 + pad * 2))
            guard let ctx = Self.context(w, h) else { return nil }
            let now = length * CGFloat(progress), y = CGFloat(h) / 2
            // Short arrows (or the start of drawing one) get a smaller head.
            let head = min(headFull, now * 0.75), half = head * 0.52
            let tip = pad + now, round = min(t * 0.5, head * 0.12)
            let shaft = CGMutablePath()
            shaft.move(to: CGPoint(x: pad + t / 2, y: y))
            shaft.addLine(to: CGPoint(x: max(pad + t / 2 + 0.1, tip - head * 0.7), y: y))
            let triangle = CGMutablePath()
            triangle.move(to: CGPoint(x: tip - round, y: y))
            triangle.addLine(to: CGPoint(x: tip - head + round, y: y + half - round))
            triangle.addLine(to: CGPoint(x: tip - head * 0.82 + round, y: y))
            triangle.addLine(to: CGPoint(x: tip - head + round, y: y - half + round))
            triangle.closeSubpath()
            // One shadow for the whole arrow, not one per part.
            ctx.setShadow(offset: CGSize(width: 0, height: -t * 0.15), blur: t * 0.9, color: CGColor(gray: 0, alpha: 0.45))
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.setFillColor(CGColor.fromHex(colorHex))
            ctx.setStrokeColor(CGColor.fromHex(colorHex))
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.setLineWidth(t)
            ctx.addPath(shaft)
            ctx.strokePath()
            ctx.setLineWidth(round * 2)
            ctx.addPath(triangle)
            ctx.drawPath(using: .fillStroke)
            ctx.endTransparencyLayer()
            return ctx.makeImage()
        }
    }

    // MARK: Pictures

    private struct Picture { let source: CGImageSource; let ends: [Double]; let maxSide: Int }

    /// The picture, or the frame of an animated GIF/PNG shown `elapsed` seconds after it appeared (it loops).
    private func picture(_ url: URL, at elapsed: Double) -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        let path = url.path
        if pictures[path] == nil {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { return nil }
            let ends = Self.frameEnds(source)
            pictures[path] = Picture(source: source, ends: ends, maxSide: ends.count > 1 ? 1280 : 3840)
        }
        guard let p = pictures[path] else { return nil }
        var index = 0
        if let total = p.ends.last, p.ends.count > 1, total > 0 {
            let t = max(0, elapsed).truncatingRemainder(dividingBy: total)
            index = p.ends.firstIndex { t < $0 } ?? 0
        }
        return cached("i|\(path)|\(index)") {
            CGImageSourceCreateThumbnailAtIndex(p.source, index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: p.maxSide,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary)
        }
    }

    /// When each frame ends, in seconds; a single value for a still picture.
    private static func frameEnds(_ source: CGImageSource) -> [Double] {
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return [0] }
        var t = 0.0, ends: [Double] = []
        for i in 0..<count {
            let all = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
            let gif = all?[kCGImagePropertyGIFDictionary] as? [CFString: Any], png = all?[kCGImagePropertyPNGDictionary] as? [CFString: Any]
            // Several pictures in one file that aren't an animation (a HEIC, a TIFF): the first one.
            guard gif != nil || png != nil else { return [0] }
            let delay = [gif?[kCGImagePropertyGIFUnclampedDelayTime], gif?[kCGImagePropertyGIFDelayTime],
                         png?[kCGImagePropertyAPNGUnclampedDelayTime], png?[kCGImagePropertyAPNGDelayTime]]
                .compactMap { ($0 as? NSNumber)?.doubleValue }.first { $0 > 0 } ?? 0.1
            t += delay < 0.011 ? 0.1 : delay // as browsers do
            ends.append(t)
        }
        return ends
    }

    static func canRead(_ url: URL) -> Bool {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(s) > 0 else { return false }
        return CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 32] as CFDictionary) != nil
    }
}
