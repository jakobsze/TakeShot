import Foundation
import CoreImage
import AppKit
import AVFoundation

/// Immutable snapshot of everything needed to render any frame of a project:
/// the project itself plus precomputed motion tracks. Rebuilt (off the main
/// thread) whenever an edit changes the project.
final class RenderState: @unchecked Sendable {
    let project: Project
    let folder: URL
    let clipMap: ClipMap
    /// The captions without the words that were cut out.
    let captions: [CaptionSegment]
    let cursor: CursorTrack
    let viewport: ViewportTrack
    let keys: KeystrokeTrack
    let cursorImages: [Int: CursorImage]
    let defaultArrow: CursorImage
    /// Pixel size of screen.mov.
    let recordingSize: CGSize
    /// Recording pixels per display point.
    let pixelsPerPoint: CGFloat
    let maxZoomScale: Double

    init(project: Project, folder: URL, events: [InputEvent], cursorLog: CursorShapeLog?, cursorImages: [Int: CursorImage], defaultArrow: CursorImage, recordingSize: CGSize) {
        self.project = project
        self.folder = folder
        let map = project.clipMap
        self.clipMap = map
        self.captions = project.captions.compactMap { CaptionRenderer.shown($0, map: map) }
        let cursor = CursorTrack(events: events, shapes: cursorLog, project: project)
        self.cursor = cursor
        self.viewport = ViewportTrack(project: project, cursor: cursor.isEmpty ? nil : cursor)
        self.keys = KeystrokeTrack(events: events, offset: project.screenOffset)
        self.cursorImages = cursorImages
        self.defaultArrow = defaultArrow
        self.recordingSize = recordingSize
        self.pixelsPerPoint = project.displayFrameWidth > 0 ? recordingSize.width / CGFloat(project.displayFrameWidth) : 2
        self.maxZoomScale = max(project.style.defaultZoom, project.zoomRanges.map(\.scale).max() ?? 2)
    }

    var croppedSourceSize: CGSize {
        let c = project.style.cropRect
        return CGSize(width: recordingSize.width * c.width, height: recordingSize.height * c.height)
    }

    /// Zoom/pan blur strengths at source time `t`: those of the zoom whose
    /// transition is happening around `t` (its own setting or the project
    /// default), else the project defaults.
    func cameraBlur(at t: Double) -> (zoom: Double, pan: Double) {
        let style = project.style
        // Camera transitions run a little before a zoom starts and after it ends.
        let nearby = project.zoomRanges.filter { !$0.disabled && t >= $0.start - 1.2 && t <= $0.end + 1.5 }
        let zoom = nearby.min { a, b in
            func distance(_ z: ZoomRange) -> Double { t < z.start ? z.start - t : (t > z.end ? t - z.end : 0) }
            return distance(a) < distance(b)
        }
        return (zoom?.zoomBlur ?? style.motionBlurZoom, zoom?.motionBlur ?? style.motionBlurPan)
    }

    func canvasSize(shortSide: CGFloat) -> CGSize {
        FrameGeometry.canvasSize(style: project.style, sourceSize: croppedSourceSize, shortSide: shortSide)
    }

    /// Size of the exported file (exact for a custom size).
    func exportCanvasSize(shortSide: CGFloat) -> CGSize {
        FrameGeometry.exportCanvasSize(style: project.style, sourceSize: croppedSourceSize, shortSide: shortSide)
    }

    func geometry(canvas: CGSize, sideBySide: Bool = false) -> FrameGeometry {
        FrameGeometry(style: project.style, sourceSize: croppedSourceSize, canvas: canvas, sideBySide: sideBySide)
    }

    /// Fraction 0...1 that a layout of `kind` is in effect at source time t,
    /// with short eased transitions at range edges.
    /// `cameraFill` of the Camera-only layout shown at `t` (0 if none).
    func cameraOnlyFill(at t: Double) -> Double {
        project.layouts
            .filter { $0.kind == .cameraOnly && t >= $0.start - 0.001 && t <= $0.end + 0.001 }
            .map(\.cameraFill).max() ?? 0
    }

    /// Cursor size multiplier at source time t from `Project.cursorSizes`,
    /// eased in and out over a quarter second.
    func cursorSizeMultiplier(at t: Double) -> Double {
        var m = 1.0
        for r in project.cursorSizes where t >= r.start - 0.25 && t <= r.end + 0.25 {
            let ramp = 0.25
            let a = min(1, max(0, (t - (r.start - ramp)) / ramp))
            let b = min(1, max(0, ((r.end + ramp) - t) / ramp))
            let v = min(a, b)
            m *= 1 + (r.scale - 1) * v * v * (3 - 2 * v)
        }
        return m
    }

    func layoutAmount(_ kind: LayoutKind, at t: Double) -> Double {
        var amount = 0.0
        for r in project.layouts where r.kind == kind && t >= r.start - 0.001 && t <= r.end + 0.001 {
            let ramp = 0.35
            let a = min(1, max(0, (t - r.start) / ramp))
            let b = min(1, max(0, (r.end - t) / ramp))
            let v = min(a, b)
            amount = max(amount, v * v * (3 - 2 * v))
        }
        return amount
    }
}

/// Composites one output frame with Core Image (GPU): background, the
/// zoomed/panned recording in a rounded+shadowed card, cursor with click
/// effects and motion blur, camera, masks, annotations, keystrokes and captions.
final class FrameRenderer: @unchecked Sendable {
    static let shared = FrameRenderer()

    let context: CIContext
    private let lock = NSLock()
    private var backgroundCache: [String: CIImage] = [:]
    private var textCache: [String: CGImage] = [:]
    private var titleBarCache: [String: CGImage] = [:]
    private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    private init() {
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false, .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
        } else {
            context = CIContext(options: [.cacheIntermediates: false])
        }
    }

    // MARK: - Entry point

    func render(state: RenderState, outputTime: Double, screen: CIImage?, camera: CIImage?, cameraMask: CIImage?,
                backgroundFrame: CIImage? = nil, cardFrame: CIImage? = nil,
                cameraFocus: CGPoint? = nil, canvas: CGSize, highQuality: Bool, transparent: Bool = false) -> CIImage {
        let style = state.project.style
        let H = canvas.height
        let canvasRect = CGRect(origin: .zero, size: canvas)
        func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: H - r.maxY, width: r.width, height: r.height) }

        let t = state.clipMap.sourceTime(atOutput: outputTime)
        let clip = state.clipMap.clip(atOutput: outputTime)

        var output = transparent ? CIImage(color: .clear).cropped(to: canvasRect) : style.backgroundType == .video
            ? (backgroundFrame.map { videoBackground($0, style: style, canvas: canvas) } ?? background(style: style, canvas: canvas))
            : background(style: style, canvas: canvas)

        let cameraOnly = state.project.hasCameraVideo && camera != nil ? state.layoutAmount(.cameraOnly, at: t) : 0
        let screenOnly = state.layoutAmount(.screenOnly, at: t)
        let side = state.project.hasCameraVideo && camera != nil ? state.layoutAmount(.sideBySide, at: t) : 0

        let normal = state.geometry(canvas: canvas)
        var geo: FrameGeometry
        var cardRect = normal.card
        var contentRect = normal.content
        if side > 0 {
            let sideGeo = state.geometry(canvas: canvas, sideBySide: true)
            cardRect = normal.card.lerp(to: sideGeo.card, CGFloat(side))
            contentRect = normal.content.lerp(to: sideGeo.content, CGFloat(side))
            geo = side > 0.5 ? sideGeo : normal
        } else {
            geo = normal
        }

        let (scale, focal) = state.viewport.state(at: t)
        var viewport = ViewportTrack.viewportRect(scale: scale, focal: focal)
        /// Zoom applied inside the frame (1 when the whole scene is zoomed instead).
        var contentScale = scale
        let blur = state.cameraBlur(at: t)
        /// Set when the whole scene is zoomed: where the zoom centres on the canvas
        /// (top-left coordinates) and the frame's unzoomed content width.
        var sceneZoom: (focus: CGPoint, contentWidth: CGFloat)?
        /// The whole-scene zoom's camera move, in CI space (identity otherwise).
        var sceneTransform = CGAffineTransform.identity
        if style.zoomWholeScene, scale > 1.0001 {
            // Move a camera over the whole scene: the canvas window around the
            // zoom's focus (kept inside the canvas, so no empty edges) fills the
            // frame. The layout is enlarged rather than the finished image, so the
            // recording is still drawn straight from its full-resolution source.
            let s = CGFloat(scale)
            let focus = CGPoint(x: contentRect.minX + viewport.midX * contentRect.width,
                                y: contentRect.minY + viewport.midY * contentRect.height)
            let window = CGSize(width: canvas.width / s, height: canvas.height / s)
            let origin = CGPoint(x: min(max(focus.x - window.width / 2, 0), canvas.width - window.width),
                                 y: min(max(focus.y - window.height / 2, 0), canvas.height - window.height))
            func z(_ r: CGRect) -> CGRect {
                CGRect(x: (r.minX - origin.x) * s, y: (r.minY - origin.y) * s, width: r.width * s, height: r.height * s)
            }
            sceneZoom = (CGPoint(x: (focus.x - origin.x) * s, y: (focus.y - origin.y) * s), contentRect.width)
            cardRect = z(cardRect)
            contentRect = z(contentRect)
            geo = FrameGeometry(zooming: geo, scale: s, origin: origin)
            viewport = CGRect(x: 0, y: 0, width: 1, height: 1)
            contentScale = 1
            // Background: same camera move (CI space is y-up).
            let originUp = CGPoint(x: origin.x, y: H - origin.y - window.height)
            sceneTransform = CGAffineTransform(translationX: -originUp.x, y: -originUp.y)
                .concatenating(CGAffineTransform(scaleX: s, y: s))
            output = output.transformed(by: sceneTransform).cropped(to: canvasRect)
        }
        let crop = style.cropRect
        let screenAlpha = 1 - cameraOnly

        // Screen card
        if let screen, screenAlpha > 0.001 {
            var card = renderCard(state: state, screen: screen, t: t, viewport: viewport, scale: contentScale,
                                  blur: sceneZoom == nil ? blur : (0, 0),
                                  cardRect: cardRect, contentRect: contentRect, geo: geo, canvas: canvas, highQuality: highQuality)
            if side < 0.001, let layers = deviceArtLayers(normal, canvas: canvas) {
                let art = layers.art.transformed(by: sceneTransform)
                // Device artwork: drawn once at the unzoomed size and moved with the scene.
                output = applyAlpha(shadowLayer(of: art, style: style, unit: geo.unit), screenAlpha).composited(over: output)
                // Black just past the screen's edge, so no background shows in the
                // anti-aliased seam between the screen and the bezel.
                let seal: CIImage
                if let screen = layers.screen?.transformed(by: sceneTransform) {
                    // The user's own frame: cut to its screen's real shape.
                    seal = screen
                    card = card.applyingFilter("CIBlendWithAlphaMask", parameters: [
                        kCIInputBackgroundImageKey: CIImage.empty(),
                        kCIInputMaskImageKey: screen,
                    ])
                } else {
                    let pad = max(1.5, 2 * geo.unit)
                    seal = roundedRectMask(flip(cardRect).insetBy(dx: -pad, dy: -pad), radius: geo.cornerRadius + pad,
                                           color: CIColor(red: 0, green: 0, blue: 0))
                }
                output = applyAlpha(seal, screenAlpha).composited(over: output)
                output = applyAlpha(card, screenAlpha).composited(over: output)
                output = applyAlpha(art, screenAlpha).composited(over: output)
            } else {
                // A device frame is drawn once at the unzoomed size and moved with the scene.
                let device = side < 0.001 ? deviceLayer(normal, style: style, canvas: canvas)?.transformed(by: sceneTransform) : nil
                let bezel = device == nil ? 0 : DeviceChrome.bezel(geo.device, card: flip(cardRect))
                let shadow = shadowLayer(rect: flip(cardRect).insetBy(dx: -bezel, dy: -bezel), radius: geo.cornerRadius + bezel, style: style, unit: geo.unit)
                output = applyAlpha(shadow, screenAlpha).composited(over: output)
                if let device { output = applyAlpha(device, screenAlpha).composited(over: output) }
                output = applyAlpha(card, screenAlpha).composited(over: output)
                if device != nil, geo.device == .phone {
                    output = applyAlpha(DeviceChrome.phoneIsland(card: flip(cardRect)), screenAlpha).composited(over: output)
                }
            }

            // Cursor + click effects, mapped through the same viewport.
            let hideCursor = style.hideCursor || (clip?.hideCursor ?? false)
            if !hideCursor, let pos = state.cursor.position(at: t) {
                let px = pointIn(contentRect: contentRect, recordingPoint: pos, crop: crop, viewport: viewport)
                let inside = contentRect.insetBy(dx: -4, dy: -4).contains(px)
                if inside {
                    let canvasPerSourcePx = contentRect.width / max(1, viewport.width * state.croppedSourceSize.width)
                    if style.clickEffect.ripple, let ripple = state.cursor.activeRipple(at: t) {
                        let rp = pointIn(contentRect: contentRect, recordingPoint: ripple.position, crop: crop, viewport: viewport)
                        output = rippleLayer(at: CGPoint(x: rp.x, y: H - rp.y), progress: ripple.progress,
                                             size: 46 * state.pixelsPerPoint * canvasPerSourcePx * CGFloat(style.cursorSize) / 1.5,
                                             colorHex: style.rippleColorHex, alpha: screenAlpha).composited(over: output)
                    }
                    if let cursor = cursorLayer(state: state, t: t, at: CGPoint(x: px.x, y: H - px.y),
                                                canvasPerSourcePx: canvasPerSourcePx, viewportWidth: viewport.width,
                                                contentWidth: contentRect.width) {
                        output = applyAlpha(cursor, screenAlpha * state.cursor.opacity(at: t)).composited(over: output)
                    }
                }
            }
        }

        // Whole-scene zoom: the camera moves over everything drawn so far, so the
        // motion blur applies to the whole scene (background included).
        if let sceneZoom {
            output = sceneMotionBlur(output, state: state, t: t, scale: scale, focus: sceneZoom.focus,
                                     contentWidth: sceneZoom.contentWidth, blur: blur, canvas: canvas)
        }

        // Camera
        if let camera, !style.hideCamera, state.project.hasCameraVideo {
            let cameraAlpha = 1 - screenOnly
            if cameraAlpha > 0.001 {
                output = cameraLayer(state: state, camera: camera, mask: cameraMask, focus: cameraFocus, t: t, scale: scale,
                                     geo: normal, cameraOnly: cameraOnly, side: side, canvas: canvas,
                                     alpha: cameraAlpha).composited(over: output)
            }
        }

        // Text, arrows and pictures
        output = AnnotationRenderer.shared.draw(over: output, state: state, t: t, outputTime: outputTime, canvas: canvas, screenAlpha: screenAlpha)

        // Keystrokes
        var bottomOffset: CGFloat = 0.065 * H
        var keysOnScreen = false
        if style.showShortcuts, let label = state.keys.label(at: t, includeTyping: style.shortcutsSingleLetters) {
            let fontSize = 30 * normal.unit * CGFloat(style.shortcutsSize)
            if let pill = cachedText(label.text, fontSize: fontSize, maxWidth: canvas.width * 0.8, bg: CGColor(gray: 0.08, alpha: 0.78)) {
                let img = CIImage(cgImage: pill)
                let x = canvas.width / 2 - img.extent.width / 2
                output = applyAlpha(img.transformed(by: CGAffineTransform(translationX: x, y: bottomOffset)), label.opacity).composited(over: output)
                bottomOffset += img.extent.height + 12 * normal.unit
                keysOnScreen = true
            }
        }

        // Captions
        if style.showCaptions, let caption = state.captions.first(where: { t >= $0.start && t <= $0.end }) {
            output = CaptionRenderer.shared.draw(over: output, caption: caption, style: style, t: t, unit: normal.unit, canvas: canvas,
                                                 bottomInset: keysOnScreen ? bottomOffset : 0)
        }

        // Brand: logo in a corner, then the intro/outro title cards over everything.
        if let logo = brandLogo(style.logoPath), style.logoOpacity > 0.001 {
            output = logoLayer(logo, style: style, canvas: canvas, unit: normal.unit).composited(over: output)
        }
        let total = state.clipMap.outputDuration
        let fade = 0.4
        for kind in TitleCardKind.allCases {
            guard let r = style.cardRange(kind, total: total), outputTime >= r.start, outputTime <= r.end else { continue }
            let alpha = min(1, max(0, kind == .intro ? (r.end - outputTime) / fade : (outputTime - r.start) / fade))
            let videoBack = style.titleCardVideo != nil
            guard let card = titleCard(kind, style: style, canvas: canvas, clear: videoBack && cardFrame != nil) else { break }
            var layer = CIImage(cgImage: card)
            if videoBack, let cardFrame {
                let fill = CIImage(color: CIColor(cgColor: CGColor.fromHex(style.titleCardColorHex))).cropped(to: canvasRect)
                layer = layer.composited(over: aspectFilled(cardFrame, canvas: canvas).composited(over: fill))
            }
            output = applyAlpha(layer, alpha).composited(over: output)
            break
        }

        return output.cropped(to: canvasRect)
    }

    // MARK: - Device frame and brand

    private var deviceCache: [String: CGImage] = [:]
    private var logoCache: [String: CGImage] = [:]
    private var titleCardCache: [String: CGImage] = [:]

    private var deviceArtCache: [String: (art: CGImage, screen: CGImage?)] = [:]

    /// Device artwork for the unzoomed layout, in CI space. Goes over the screen.
    /// `screen` is the screen's shape, only for the user's own frame.
    private func deviceArtLayers(_ geo: FrameGeometry, canvas: CGSize) -> (art: CIImage, screen: CIImage?)? {
        guard let art = geo.deviceArt, !geo.deviceRect.isNull else { return nil }
        let r = geo.deviceRect
        let rect = CGRect(x: r.minX, y: canvas.height - r.maxY, width: r.width, height: r.height)
        let px = CGSize(width: rect.width.rounded(), height: rect.height.rounded())
        let key = "\(art.file)|\(art.rotated)|\(Int(px.width))x\(Int(px.height))"
        lock.lock()
        var cached = deviceArtCache[key]
        lock.unlock()
        if cached == nil {
            cached = art.rendered(pixelSize: px).map { ($0, art.renderedScreen(pixelSize: px)) }
            lock.lock()
            if deviceArtCache.count > 8 { deviceArtCache.removeAll() }
            deviceArtCache[key] = cached
            lock.unlock()
        }
        guard let cached else { return nil }
        func place(_ i: CGImage) -> CIImage {
            CIImage(cgImage: i).transformed(by: CGAffineTransform(scaleX: rect.width / CGFloat(i.width), y: rect.height / CGFloat(i.height))
                .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
        }
        return (place(cached.art), cached.screen.map(place))
    }

    /// The device frame for the unzoomed layout, in CI space.
    private func deviceLayer(_ geo: FrameGeometry, style: StyleConfig, canvas: CGSize) -> CIImage? {
        guard geo.device != .none else { return nil }
        let card = CGRect(x: geo.card.minX, y: canvas.height - geo.card.maxY, width: geo.card.width, height: geo.card.height)
        let local = CGRect(origin: .zero, size: card.size)
        let key = "\(geo.device.rawValue)|\(Int(card.width))x\(Int(card.height))|\(Int(geo.cornerRadius))|\(style.deviceColorHex)"
        lock.lock()
        var cached = deviceCache[key]
        lock.unlock()
        var origin = CGPoint.zero
        if cached == nil {
            guard let (image, o) = DeviceChrome.image(geo.device, card: local, screenRadius: geo.cornerRadius, colorHex: style.deviceColorHex) else { return nil }
            cached = image
            lock.lock()
            if deviceCache.count > 16 { deviceCache.removeAll() }
            deviceCache[key] = image
            deviceOrigins[key] = o
            lock.unlock()
        }
        lock.lock()
        origin = deviceOrigins[key] ?? .zero
        lock.unlock()
        guard let cached else { return nil }
        return CIImage(cgImage: cached).transformed(by: CGAffineTransform(translationX: card.minX + origin.x, y: card.minY + origin.y))
    }
    private var deviceOrigins: [String: CGPoint] = [:]

    private func brandLogo(_ path: String?) -> CGImage? {
        guard let path, !path.isEmpty else { return nil }
        lock.lock()
        if let cached = logoCache[path] { lock.unlock(); return cached }
        lock.unlock()
        let url = URL(fileURLWithPath: path)
        let decoded: CGImage? = {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                  kCGImageSourceThumbnailMaxPixelSize: 1600,
                                                                  kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        }()
        // ImageIO can't read SVG (or PDF); AppKit draws those as vectors.
        guard let image = decoded ?? Self.drawVectorImage(url, maxSide: 1600) else { return nil }
        lock.lock()
        logoCache[path] = image
        lock.unlock()
        return image
    }

    /// Draws an SVG/PDF file to a transparent bitmap whose longer side is `maxSide` pixels.
    static func drawVectorImage(_ url: URL, maxSide: CGFloat) -> CGImage? {
        guard let ns = NSImage(contentsOf: url), ns.size.width > 0, ns.size.height > 0 else { return nil }
        let scale = maxSide / max(ns.size.width, ns.size.height)
        let w = max(1, Int((ns.size.width * scale).rounded())), h = max(1, Int((ns.size.height * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ns.draw(in: NSRect(x: 0, y: 0, width: w, height: h), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    private func logoLayer(_ logo: CGImage, style: StyleConfig, canvas: CGSize, unit: CGFloat) -> CIImage {
        let short = min(canvas.width, canvas.height)
        let w = short * CGFloat(style.logoSize)
        let s = w / CGFloat(max(1, logo.width))
        let h = CGFloat(logo.height) * s
        let margin = 36 * unit
        let x: CGFloat, y: CGFloat
        switch style.logoCorner {
        case .topLeft: x = margin; y = canvas.height - margin - h
        case .bottomLeft: x = margin; y = margin
        case .bottomRight: x = canvas.width - margin - w; y = margin
        case .topRight, .custom: x = canvas.width - margin - w; y = canvas.height - margin - h
        }
        let image = CIImage(cgImage: logo).transformed(by: CGAffineTransform(scaleX: s, y: s)
            .concatenating(CGAffineTransform(translationX: x, y: y)), highQualityDownsample: true)
        return applyAlpha(image, style.logoOpacity)
    }

    /// The logo as drawn on title cards (nil when cards don't show it).
    func cardLogo(_ style: StyleConfig) -> CGImage? { style.titleCardShowsLogo ? brandLogo(style.logoPath) : nil }

    private func titleCard(_ kind: TitleCardKind, style: StyleConfig, canvas: CGSize, clear: Bool) -> CGImage? {
        let title = style.cardTitle(kind), subtitle = style.cardSubtitle(kind)
        let logo = cardLogo(style)
        let image = style.titleCardBackground == .image && !clear ? cardImage(style.titleCardImagePath) : nil
        let place = [style.titleCardLogoPlacement, style.titleCardTitlePlacement, style.titleCardSubtitlePlacement]
            .map { $0.map { "\($0.x),\($0.y),\($0.scale)" } ?? "-" }.joined(separator: ";")
        let key = [title, subtitle, style.titleCardColorHex, style.titleCardTextHex, logo == nil ? "" : style.logoPath ?? "",
                   style.brandFontName, image == nil ? "" : style.titleCardImagePath ?? "", clear ? "clear" : "", place,
                   "\(Int(canvas.width))x\(Int(canvas.height))"].joined(separator: "|")
        lock.lock()
        if let cached = titleCardCache[key] { lock.unlock(); return cached }
        lock.unlock()
        let card = RenderAssets.titleCard(size: canvas, title: title, subtitle: subtitle, style: style, logo: logo,
                                          backgroundImage: image, clear: clear)
        lock.lock()
        if titleCardCache.count > 8 { titleCardCache.removeAll() }
        titleCardCache[key] = card
        lock.unlock()
        return card
    }

    private var cardImageCache: [String: CGImage] = [:]

    /// A card's background picture, at most 3840 px on its longer side.
    private func cardImage(_ path: String?) -> CGImage? {
        guard let path, !path.isEmpty else { return nil }
        lock.lock()
        if let cached = cardImageCache[path] { lock.unlock(); return cached }
        lock.unlock()
        let url = URL(fileURLWithPath: path)
        let decoded: CGImage? = {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                  kCGImageSourceThumbnailMaxPixelSize: 3840,
                                                                  kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        }()
        guard let image = decoded ?? Self.drawVectorImage(url, maxSide: 3840) else { return nil }
        lock.lock()
        if cardImageCache.count > 4 { cardImageCache.removeAll() }
        cardImageCache[path] = image
        lock.unlock()
        return image
    }

    private func aspectFilled(_ frame: CIImage, canvas: CGSize) -> CIImage {
        let rect = CGRect(origin: .zero, size: canvas)
        let e = frame.extent
        guard e.width > 0, e.height > 0 else { return CIImage(color: .black).cropped(to: rect) }
        let fill = max(canvas.width / e.width, canvas.height / e.height)
        return frame.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: fill, y: fill))
            .concatenating(CGAffineTransform(translationX: (canvas.width - e.width * fill) / 2, y: (canvas.height - e.height * fill) / 2)))
            .cropped(to: rect)
    }

    /// Camera motion blur for a whole-scene zoom. Same strength as the in-frame
    /// zoom's blur: measured against the unzoomed content width, so a zoom
    /// level of s doesn't make it s² times stronger.
    private func sceneMotionBlur(_ image: CIImage, state: RenderState, t: Double, scale: Double, focus: CGPoint,
                                 contentWidth: CGFloat, blur: (zoom: Double, pan: Double), canvas: CGSize) -> CIImage {
        let rect = CGRect(origin: .zero, size: canvas)
        let (dScale, dFocal) = state.viewport.derivative(at: t)
        let shutter = 0.5 / 60
        var img = image
        let panLength = hypot(dFocal.dx, dFocal.dy) * Double(contentWidth) * scale * shutter * blur.pan
        if panLength > 1.5 {
            img = img.clampedToExtent()
                .applyingFilter("CIMotionBlur", parameters: [kCIInputRadiusKey: min(panLength, 24), kCIInputAngleKey: atan2(dFocal.dy, -dFocal.dx)])
                .cropped(to: rect)
        }
        let zoomLength = abs(dScale) / max(1, scale) * shutter * Double(contentWidth) * 0.25 * blur.zoom
        if zoomLength > 1.0 {
            img = img.clampedToExtent()
                .applyingFilter("CIZoomBlur", parameters: [kCIInputCenterKey: CIVector(x: focus.x, y: canvas.height - focus.y), "inputAmount": min(zoomLength, 8)])
                .cropped(to: rect)
        }
        return img
    }

    private func pointIn(contentRect: CGRect, recordingPoint p: CGPoint, crop: CGRect, viewport: CGRect) -> CGPoint {
        let cx = (p.x - crop.minX) / max(0.0001, crop.width)
        let cy = (p.y - crop.minY) / max(0.0001, crop.height)
        let vx = (cx - viewport.minX) / max(0.0001, viewport.width)
        let vy = (cy - viewport.minY) / max(0.0001, viewport.height)
        return CGPoint(x: contentRect.minX + vx * contentRect.width, y: contentRect.minY + vy * contentRect.height)
    }

    // MARK: - Screen card

    private func renderCard(state: RenderState, screen: CIImage, t: Double, viewport: CGRect, scale: Double,
                            blur: (zoom: Double, pan: Double),
                            cardRect: CGRect, contentRect: CGRect, geo: FrameGeometry, canvas: CGSize, highQuality: Bool) -> CIImage {
        let style = state.project.style
        let H = canvas.height
        func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: H - r.maxY, width: r.width, height: r.height) }

        let W = screen.extent.width, SH = screen.extent.height
        let crop = style.cropRect
        let cropPx = CGRect(x: crop.minX * W, y: (1 - crop.maxY) * SH, width: crop.width * W, height: crop.height * SH)
        let vpPx = CGRect(x: cropPx.minX + viewport.minX * cropPx.width,
                          y: cropPx.minY + (1 - viewport.maxY) * cropPx.height,
                          width: viewport.width * cropPx.width,
                          height: viewport.height * cropPx.height)
        let content = flip(contentRect)
        let sx = content.width / max(1, vpPx.width)
        let sy = content.height / max(1, vpPx.height)

        var img = screen.cropped(to: vpPx).transformed(by: CGAffineTransform(translationX: -vpPx.minX, y: -vpPx.minY))
        if highQuality && sx < 0.75, let lanczos = CIFilter(name: "CILanczosScaleTransform") {
            lanczos.setValue(img, forKey: kCIInputImageKey)
            lanczos.setValue(sy, forKey: kCIInputScaleKey)
            lanczos.setValue(sx / max(0.0001, sy), forKey: kCIInputAspectRatioKey)
            img = lanczos.outputImage ?? img.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        } else {
            img = img.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        }
        img = img.transformed(by: CGAffineTransform(translationX: content.minX, y: content.minY)).cropped(to: content)

        // Solid covers go under the motion blur: it would smear what they hide past their edges.
        for mask in state.project.masks where mask.kind == .solid && t >= mask.start && t <= mask.end {
            let r = flip(rectIn(contentRect: contentRect, recordingRect: mask.rect, crop: crop, viewport: viewport)).intersection(content)
            guard !r.isNull, r.width > 0, r.height > 0 else { continue }
            // Whole pixels, outwards, so no edge pixel mixes with the picture below.
            img = CIImage(color: CIColor.fromHex(mask.colorHex ?? "000000")).cropped(to: r.integral.intersection(content)).composited(over: img)
        }

        // Motion blur from camera movement.
        let (dScale, dFocal) = state.viewport.derivative(at: t)
        // A half-frame "shutter" at 60fps keeps the blur subtle, like a
        // real camera, rather than smearing whole transitions.
        let shutter = 0.5 / 60
        let panSpeedPx = hypot(dFocal.dx, dFocal.dy) * Double(content.width) * scale
        let panLength = panSpeedPx * shutter * blur.pan
        if panLength > 1.5 {
            img = img.clampedToExtent()
                .applyingFilter("CIMotionBlur", parameters: [kCIInputRadiusKey: min(panLength, 24), kCIInputAngleKey: atan2(dFocal.dy, -dFocal.dx)])
                .cropped(to: content)
        }
        let zoomLength = abs(dScale) / max(1, scale) * shutter * Double(content.width) * 0.25 * blur.zoom
        if zoomLength > 1.0 {
            let centerTL = pointIn(contentRect: contentRect, recordingPoint: CGPoint(x: crop.minX + (viewport.midX) * crop.width, y: crop.minY + viewport.midY * crop.height), crop: crop, viewport: viewport)
            img = img.clampedToExtent()
                .applyingFilter("CIZoomBlur", parameters: [kCIInputCenterKey: CIVector(x: centerTL.x, y: H - centerTL.y), "inputAmount": min(zoomLength, 8)])
                .cropped(to: content)
        }

        // Masks (blur / pixelate / spotlight).
        for mask in state.project.masks where t >= mask.start && t <= mask.end {
            let r = rectIn(contentRect: contentRect, recordingRect: mask.rect, crop: crop, viewport: viewport)
            let maskRect = flip(r).intersection(content)
            guard !maskRect.isNull, maskRect.width > 1, maskRect.height > 1 else { continue }
            switch mask.kind {
            case .solid: break // drawn above
            case .blur:
                let sigma = (6 + 34 * mask.intensity) * Double(geo.unit) * scale
                let blurred = img.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: maskRect)
                img = blurred.composited(over: img)
            case .pixelate:
                let size = max(4, (8 + 44 * mask.intensity) * Double(geo.unit) * scale)
                let pix = img.clampedToExtent()
                    .applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: size, kCIInputCenterKey: CIVector(x: maskRect.minX, y: maskRect.minY)])
                    .cropped(to: maskRect)
                img = pix.composited(over: img)
            case .highlight:
                let dim = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.25 + 0.6 * mask.intensity)).cropped(to: content)
                let dimmed = dim.composited(over: img)
                let hole = roundedRectMask(maskRect, radius: 10 * geo.unit)
                img = img.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: dimmed, kCIInputMaskImageKey: hole])
                    .cropped(to: content)
            }
        }

        let card = flip(cardRect)
        var layer = img
        // A device's screen is black around a recording of a different shape.
        if geo.deviceArt != nil {
            layer = layer.composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: card))
        }
        if geo.border > 0 {
            let innerRadius = max(0, geo.cornerRadius - geo.border)
            layer = layer.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: CIImage.empty(),
                kCIInputMaskImageKey: roundedRectMask(content, radius: innerRadius),
            ])
            let borderColor: CIColor = style.windowFrame == .glass
                ? CIColor(red: 1, green: 1, blue: 1, alpha: 0.28)
                : CIColor.fromHex(style.insetColorHex, alpha: CGFloat(style.insetAlpha))
            let borderLayer: CIImage
            if style.windowFrame == .glass {
                borderLayer = CIImage(color: borderColor).cropped(to: card)
                    .composited(over: background(style: style, canvas: canvas).clampedToExtent().applyingGaussianBlur(sigma: 18 * Double(geo.unit)).cropped(to: card))
            } else {
                borderLayer = CIImage(color: borderColor).cropped(to: card)
            }
            layer = layer.composited(over: borderLayer)
        }
        if geo.titleBarHeight > 0 {
            let tbRect = CGRect(x: card.minX, y: card.maxY - geo.titleBarHeight, width: card.width, height: geo.titleBarHeight)
            if let bar = cachedTitleBar(width: Int(tbRect.width.rounded()), height: Int(tbRect.height.rounded()), dark: style.windowFrame == .macDark, unit: geo.unit) {
                let barImage = CIImage(cgImage: bar).transformed(by: CGAffineTransform(translationX: tbRect.minX, y: tbRect.minY))
                layer = barImage.composited(over: layer)
            }
            if geo.border == 0 {
                let fill = CIImage(color: style.windowFrame == .macDark ? CIColor(red: 0.1, green: 0.1, blue: 0.1) : CIColor(red: 1, green: 1, blue: 1)).cropped(to: card)
                layer = layer.composited(over: fill)
            }
        }
        return layer.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: roundedRectMask(card, radius: geo.cornerRadius),
        ]).cropped(to: card)
    }

    private func rectIn(contentRect: CGRect, recordingRect r: CGRect, crop: CGRect, viewport: CGRect) -> CGRect {
        let a = pointIn(contentRect: contentRect, recordingPoint: CGPoint(x: r.minX, y: r.minY), crop: crop, viewport: viewport)
        let b = pointIn(contentRect: contentRect, recordingPoint: CGPoint(x: r.maxX, y: r.maxY), crop: crop, viewport: viewport)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    // MARK: - Layers

    private func shadowLayer(rect: CGRect, radius: CGFloat, style: StyleConfig, unit: CGFloat) -> CIImage {
        guard style.shadowIntensity > 0.001 else { return CIImage.empty() }
        let angle = style.shadowAngle * .pi / 180
        let dist = CGFloat(style.shadowDistance) * unit
        let offset = CGAffineTransform(translationX: CGFloat(cos(angle)) * dist, y: -CGFloat(sin(angle)) * dist)
        let shape = roundedRectMask(rect, radius: radius, color: CIColor(red: 0, green: 0, blue: 0, alpha: CGFloat(min(1, style.shadowIntensity))))
        let sigma = max(0.5, style.shadowBlur * Double(unit) * 0.5)
        return shape.transformed(by: offset).applyingGaussianBlur(sigma: sigma)
    }

    /// A drop shadow in the shape of an image (device artwork).
    private func shadowLayer(of image: CIImage, style: StyleConfig, unit: CGFloat) -> CIImage {
        guard style.shadowIntensity > 0.001 else { return CIImage.empty() }
        let angle = style.shadowAngle * .pi / 180
        let dist = CGFloat(style.shadowDistance) * unit
        let offset = CGAffineTransform(translationX: CGFloat(cos(angle)) * dist, y: -CGFloat(sin(angle)) * dist)
        let a = CGFloat(min(1, style.shadowIntensity))
        let shape = image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: a),
        ])
        let sigma = max(0.5, style.shadowBlur * Double(unit) * 0.5)
        return shape.transformed(by: offset).applyingGaussianBlur(sigma: sigma)
    }

    /// A `color` rounded rectangle with Apple's continuous corners (see
    /// `ContinuousCorners`); circles and capsules stay perfectly round.
    private func roundedRectMask(_ rect: CGRect, radius: CGFloat, color: CIColor = CIColor(red: 1, green: 1, blue: 1)) -> CIImage {
        let solid = CIImage(color: color).cropped(to: rect)
        let r = max(0, min(radius, min(rect.width, rect.height) / 2))
        guard r >= 0.5, let mask = ContinuousCorners.mask(rect: rect, radius: r) else { return solid }
        // Whole pixels here: the mask has the part-pixel edges.
        return CIImage(color: color).cropped(to: rect.integral).applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: mask,
        ])
    }

    private func applyAlpha(_ image: CIImage, _ alpha: Double) -> CIImage {
        guard alpha < 0.999 else { return image }
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: CGFloat(alpha), y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: CGFloat(alpha), z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(alpha), w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(alpha)),
        ])
    }

    private func cursorLayer(state: RenderState, t: Double, at p: CGPoint, canvasPerSourcePx: CGFloat, viewportWidth: CGFloat, contentWidth: CGFloat) -> CIImage? {
        let style = state.project.style
        let cursor: CursorImage
        switch style.cursorStyle {
        case .touch:
            cursor = RenderAssets.touchCursor
        case .dot:
            cursor = dotCursor(style.cursorColorHex)
        case .arrow:
            cursor = state.defaultArrow
        case .recorded, .highlight:
            if let id = state.cursor.shapeID(at: t), let img = state.cursorImages[id] {
                cursor = img
            } else {
                cursor = state.defaultArrow
            }
        }
        let press = style.clickEffect.press ? state.cursor.pressAmount(at: t) : 0
        let sizeScale = CGFloat(style.cursorSize * state.cursorSizeMultiplier(at: t))
        let pointsToCanvas = state.pixelsPerPoint * canvasPerSourcePx * sizeScale * CGFloat(1 - 0.18 * press)
        let targetW = cursor.size.width * pointsToCanvas
        let imgW = CGFloat(cursor.image.width)
        guard imgW > 0, targetW > 0.5 else { return nil }
        let s = targetW / imgW
        let imgH = CGFloat(cursor.image.height)
        // Hotspot in image pixels, CI (bottom-left) space.
        let hx = cursor.hotSpot.x / cursor.size.width * imgW
        let hy = imgH - cursor.hotSpot.y / cursor.size.height * imgH
        var img = CIImage(cgImage: cursor.image)
        var transform = CGAffineTransform(translationX: -hx, y: -hy)
        transform = transform.concatenating(CGAffineTransform(scaleX: s, y: s))
        let tilt = style.cursorStyle == .touch || style.cursorStyle == .dot ? 0 : state.cursor.tiltDegrees(at: t)
        if abs(tilt) > 0.05 {
            transform = transform.concatenating(CGAffineTransform(rotationAngle: CGFloat(tilt * .pi / 180)))
        }
        transform = transform.concatenating(CGAffineTransform(translationX: p.x, y: p.y))
        img = img.transformed(by: transform, highQualityDownsample: true)

        // Cursor motion blur.
        let v = state.cursor.velocity(at: t)
        let cropW = state.project.style.cropRect.width
        let canvasPerNorm = contentWidth / max(0.0001, viewportWidth * cropW)
        let speed = hypot(v.dx, v.dy) * Double(canvasPerNorm)
        let length = speed * (0.5 / 60) * style.motionBlurCursor
        if length > 2 {
            img = img.applyingFilter("CIMotionBlur", parameters: [kCIInputRadiusKey: min(length, 30), kCIInputAngleKey: atan2(-v.dy, v.dx)])
        }
        if style.cursorStyle == .highlight {
            // A soft glow centred on the hotspot.
            let (r, g, b) = hexComponents(style.cursorColorHex)
            let radius = max(8, targetW * 1.5)
            let glow = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(cgPoint: p),
                "inputRadius0": radius * 0.15,
                "inputRadius1": radius,
                "inputColor0": CIColor(red: r, green: g, blue: b, alpha: 0.55),
                "inputColor1": CIColor(red: r, green: g, blue: b, alpha: 0),
            ])?.outputImage?.cropped(to: CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
            if let glow { img = img.composited(over: glow) }
        }
        return img
    }

    private var dotCache: [String: CursorImage] = [:]

    /// A solid dot with a thin white rim, in the cursor colour.
    private func dotCursor(_ hex: String) -> CursorImage {
        lock.lock()
        if let cached = dotCache[hex] { lock.unlock(); return cached }
        lock.unlock()
        let px = 96
        let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let rect = CGRect(x: 6, y: 6, width: px - 12, height: px - 12)
        ctx.setFillColor(CGColor.fromHex(hex))
        ctx.fillEllipse(in: rect)
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.95))
        ctx.setLineWidth(5)
        ctx.strokeEllipse(in: rect.insetBy(dx: 2.5, dy: 2.5))
        let dot = CursorImage(image: ctx.makeImage()!, hotSpot: CGPoint(x: 8, y: 8), size: CGSize(width: 16, height: 16))
        lock.lock()
        dotCache[hex] = dot
        lock.unlock()
        return dot
    }

    private func rippleLayer(at p: CGPoint, progress: Double, size: CGFloat, colorHex: String, alpha: Double) -> CIImage {
        let eased = 1 - pow(1 - progress, 3)
        let diameter = size * CGFloat(0.35 + 0.9 * eased)
        let ring = CIImage(cgImage: RenderAssets.rippleRing)
        let s = diameter / ring.extent.width
        let (r, g, b) = hexComponents(colorHex)
        let a = CGFloat((1 - progress) * 0.85 * alpha)
        return ring
            .transformed(by: CGAffineTransform(scaleX: s, y: s).concatenating(CGAffineTransform(translationX: p.x - diameter / 2, y: p.y - diameter / 2)))
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: r * a, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: g * a, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: b * a, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: a),
            ])
    }

    private func cameraLayer(state: RenderState, camera: CIImage, mask: CIImage?, focus: CGPoint?, t: Double, scale: Double,
                             geo: FrameGeometry, cameraOnly: Double, side: Double, canvas: CGSize, alpha: Double) -> CIImage {
        let style = state.project.style
        let H = canvas.height
        let short = min(canvas.width, canvas.height)
        func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: H - r.maxY, width: r.width, height: r.height) }

        var cam = camera
        let removed = mask != nil && style.cameraRemoveBackground
        if !style.cameraRemoveBackground, style.cameraBackgroundBlur > 0.001 {
            cam = blurredSurroundings(cam, person: mask, strength: style.cameraBackgroundBlur)
        } else if let mask {
            let scaled = mask.transformed(by: CGAffineTransform(scaleX: cam.extent.width / mask.extent.width, y: cam.extent.height / mask.extent.height))
                .transformed(by: CGAffineTransform(translationX: cam.extent.minX, y: cam.extent.minY))
            cam = cam.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: scaled])
                .cropped(to: camera.extent)
        }
        if style.mirrorCamera {
            cam = cam.transformed(by: CGAffineTransform(scaleX: -1, y: 1).concatenating(CGAffineTransform(translationX: camera.extent.maxX + camera.extent.minX, y: 0)))
        }

        // Bubble rect (top-left space).
        let aspect: CGFloat
        switch style.cameraAspect {
        case .square: aspect = 1
        case .original: aspect = camera.extent.height > 0 ? camera.extent.width / camera.extent.height : 1
        case .landscape: aspect = 16.0 / 9
        case .portrait: aspect = 9.0 / 16
        }
        let zoomProgress = min(1, max(0, (scale - 1) / max(0.01, state.maxZoomScale - 1)))
        let sizeFactor = style.cameraResizesWithZoom ? 1 + (style.cameraScaleDuringZoom - 1) * zoomProgress : 1
        let base = CGFloat(style.cameraSize * sizeFactor) * short
        let bw = base * sqrt(aspect), bh = base / sqrt(aspect)
        let margin = 0.035 * short
        var center: CGPoint
        switch style.cameraCorner {
        case .topLeft: center = CGPoint(x: margin + bw / 2, y: margin + bh / 2)
        case .topRight: center = CGPoint(x: canvas.width - margin - bw / 2, y: margin + bh / 2)
        case .bottomLeft: center = CGPoint(x: margin + bw / 2, y: H - margin - bh / 2)
        case .bottomRight: center = CGPoint(x: canvas.width - margin - bw / 2, y: H - margin - bh / 2)
        case .custom: center = CGPoint(x: CGFloat(style.cameraCustomX) * canvas.width, y: CGFloat(style.cameraCustomY) * H)
        }
        center.x = min(max(center.x, bw / 2), canvas.width - bw / 2)
        center.y = min(max(center.y, bh / 2), H - bh / 2)
        var rect = CGRect(x: center.x - bw / 2, y: center.y - bh / 2, width: bw, height: bh)
        var radius = CGFloat(style.cameraRoundness) * min(bw, bh) / 2

        if side > 0 {
            // The slot beside the shrunk card: from the side-by-side layout (`geo` is
            // the normal one, whose full-width area left the camera no room).
            let sideGeo = state.geometry(canvas: canvas, sideBySide: true)
            let sideRect = sideGeo.sideCameraRect(style: style)
            rect = rect.lerp(to: sideRect, CGFloat(side))
            radius += (sideGeo.cornerRadius - radius) * CGFloat(side)
        }
        if cameraOnly > 0 {
            // From the framed card (fill 0) up to the whole canvas, edge to edge (fill 1).
            let fill = CGFloat(min(1, max(0, state.cameraOnlyFill(at: t))))
            let goal = geo.available.lerp(to: CGRect(origin: .zero, size: canvas), fill)
            rect = rect.lerp(to: goal, CGFloat(cameraOnly))
            radius += (geo.cornerRadius * (1 - fill) - radius) * CGFloat(cameraOnly)
        }
        let target = flip(rect)

        // Aspect-fill the camera into the rect, optionally zoomed in and
        // framed around the detected face (slightly above centre).
        let fill = max(target.width / cam.extent.width, target.height / cam.extent.height) * CGFloat(max(1, style.cameraZoom))
        let fw = cam.extent.width * fill, fh = cam.extent.height * fill
        var originX = target.midX - fw / 2
        var originY = target.midY - fh / 2
        if let focus {
            let fx = style.mirrorCamera ? 1 - focus.x : focus.x
            originX = target.midX - fx * fw
            originY = target.midY + target.height * 0.08 - focus.y * fh
            originX = min(target.minX, max(target.maxX - fw, originX))
            originY = min(target.minY, max(target.maxY - fh, originY))
        }
        var placed = cam.transformed(by: CGAffineTransform(translationX: -cam.extent.minX, y: -cam.extent.minY)
            .concatenating(CGAffineTransform(scaleX: fill, y: fill))
            .concatenating(CGAffineTransform(translationX: originX, y: originY)))
            .clampedToExtent()
            // Whole pixels: the mask below has the part-pixel edges.
            .cropped(to: target.integral)

        var result = CIImage.empty()
        // The shape (roundness) applies in both modes; with the background
        // removed it trims the cut-out instead of framing a bubble.
        placed = placed.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: roundedRectMask(target, radius: radius),
        ])
        if style.cameraShadow > 0.001 {
            let shadow: CIImage
            if removed {
                // Shadow follows the person's silhouette.
                shadow = placed.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(style.cameraShadow)),
                ])
            } else {
                shadow = roundedRectMask(target, radius: radius, color: CIColor(red: 0, green: 0, blue: 0, alpha: CGFloat(style.cameraShadow)))
            }
            result = shadow.transformed(by: CGAffineTransform(translationX: 0, y: -8 * geo.unit))
                .applyingGaussianBlur(sigma: 18 * Double(geo.unit))
        }
        if !removed && style.cameraBorderWidth > 0 {
            let bwPx = CGFloat(style.cameraBorderWidth) * geo.unit
            let outer = target.insetBy(dx: -bwPx, dy: -bwPx)
            result = roundedRectMask(outer, radius: radius + bwPx, color: CIColor.fromHex(style.cameraBorderColorHex)).composited(over: result)
        }
        result = placed.composited(over: result)
        return applyAlpha(result, alpha)
    }

    /// The camera picture with everything but the person out of focus. Without a person mask the
    /// whole picture is blurred, so the room never shows by accident.
    private func blurredSurroundings(_ camera: CIImage, person: CIImage?, strength: Double) -> CIImage {
        let extent = camera.extent
        let sigma = strength * 0.06 * Double(min(extent.width, extent.height))
        let blurred = camera.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: extent)
        guard let person else { return blurred }
        let mask = person.transformed(by: CGAffineTransform(scaleX: extent.width / person.extent.width, y: extent.height / person.extent.height))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
        // Blur the room on its own as well: otherwise the person's colours glow around their outline.
        let room = CIImage.empty().applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: camera, kCIInputMaskImageKey: mask])
            .cropped(to: extent).applyingGaussianBlur(sigma: sigma).cropped(to: extent)
        return camera.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: room.composited(over: blurred), kCIInputMaskImageKey: mask,
        ]).cropped(to: extent)
    }

    // MARK: - Background

    /// A background video frame, aspect-filled into the canvas (and blurred if set).
    private func videoBackground(_ frame: CIImage, style: StyleConfig, canvas: CGSize) -> CIImage {
        let rect = CGRect(origin: .zero, size: canvas)
        let e = frame.extent
        guard e.width > 0, e.height > 0 else { return CIImage(color: .black).cropped(to: rect) }
        let fill = max(canvas.width / e.width, canvas.height / e.height)
        var image = frame.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: fill, y: fill))
            .concatenating(CGAffineTransform(translationX: (canvas.width - e.width * fill) / 2, y: (canvas.height - e.height * fill) / 2)))
            .cropped(to: rect)
        if style.backgroundBlur > 0.001 {
            let sigma = style.backgroundBlur * 40 * Double(min(canvas.width, canvas.height)) / 1080
            image = image.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: rect)
        }
        return image
    }

    func background(style: StyleConfig, canvas: CGSize) -> CIImage {
        let key = "\(style.backgroundType.rawValue)|\(style.wallpaperPath ?? "")|\(style.gradient.startHex)|\(style.gradient.endHex)|\(style.gradient.angle)|\(style.backgroundColorHex)|\(style.backgroundImagePath ?? "")|\(style.backgroundBlur)|\(Int(canvas.width))x\(Int(canvas.height))"
        lock.lock()
        if let cached = backgroundCache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let rect = CGRect(origin: .zero, size: canvas)
        var image: CIImage
        switch style.backgroundType {
        case .color:
            image = CIImage(color: CIColor.fromHex(style.backgroundColorHex)).cropped(to: rect)
        case .gradient, .video:
            // A video background draws its frames in `render`; this is the
            // fallback while no frame is available.
            image = gradientImage(style.gradient, canvas: canvas)
        case .wallpaper, .image:
            let path = style.backgroundType == .wallpaper ? Wallpaper.resolvedPath(style.wallpaperPath) : style.backgroundImagePath
            if let path, let loaded = CIImage(contentsOf: URL(fileURLWithPath: path), options: [.applyOrientationProperty: true]) {
                let fill = max(canvas.width / loaded.extent.width, canvas.height / loaded.extent.height)
                let w = loaded.extent.width * fill, h = loaded.extent.height * fill
                image = loaded.transformed(by: CGAffineTransform(translationX: -loaded.extent.minX, y: -loaded.extent.minY)
                    .concatenating(CGAffineTransform(scaleX: fill, y: fill))
                    .concatenating(CGAffineTransform(translationX: (canvas.width - w) / 2, y: (canvas.height - h) / 2)), highQualityDownsample: true)
                    .cropped(to: rect)
            } else {
                image = gradientImage(style.gradient, canvas: canvas)
            }
        }
        if style.backgroundBlur > 0.001 {
            let sigma = style.backgroundBlur * 40 * Double(min(canvas.width, canvas.height)) / 1080
            image = image.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: rect)
        }
        // Flatten once so per-frame rendering doesn't redo decode/scale/blur.
        if let cg = context.createCGImage(image, from: rect, format: .RGBA8, colorSpace: srgb) {
            image = CIImage(cgImage: cg)
        }
        lock.lock()
        if backgroundCache.count > 12 { backgroundCache.removeAll() }
        backgroundCache[key] = image
        lock.unlock()
        return image
    }

    private func gradientImage(_ g: GradientSpec, canvas: CGSize) -> CIImage {
        let a = g.angle * .pi / 180
        let dx = CGFloat(cos(a)), dy = CGFloat(sin(a))
        let length = abs(canvas.width * dx) + abs(canvas.height * dy)
        let c = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
        // Top-left space → CI space (flip y).
        let p0 = CGPoint(x: c.x - dx * length / 2, y: canvas.height - (c.y - dy * length / 2))
        let p1 = CGPoint(x: c.x + dx * length / 2, y: canvas.height - (c.y + dy * length / 2))
        let filter = CIFilter(name: "CILinearGradient")!
        filter.setValue(CIVector(cgPoint: p0), forKey: "inputPoint0")
        filter.setValue(CIVector(cgPoint: p1), forKey: "inputPoint1")
        filter.setValue(CIColor.fromHex(g.startHex), forKey: "inputColor0")
        filter.setValue(CIColor.fromHex(g.endHex), forKey: "inputColor1")
        return (filter.outputImage ?? CIImage(color: .black)).cropped(to: CGRect(origin: .zero, size: canvas))
    }

    // MARK: - Caches

    private func cachedText(_ text: String, fontSize: CGFloat, maxWidth: CGFloat, bg: CGColor) -> CGImage? {
        let key = "\(text)|\(Int(fontSize * 10))|\(Int(maxWidth))|\(bg.alpha)"
        lock.lock()
        if let cached = textCache[key] { lock.unlock(); return cached }
        lock.unlock()
        let image = RenderAssets.textPill(text, fontSize: fontSize, maxWidth: maxWidth, background: bg)
        lock.lock()
        if textCache.count > 300 { textCache.removeAll() }
        textCache[key] = image
        lock.unlock()
        return image
    }

    private func cachedTitleBar(width: Int, height: Int, dark: Bool, unit: CGFloat) -> CGImage? {
        let key = "\(width)x\(height)|\(dark)"
        lock.lock()
        if let cached = titleBarCache[key] { lock.unlock(); return cached }
        lock.unlock()
        let image = RenderAssets.titleBar(width: width, height: height, dark: dark, unit: unit)
        lock.lock()
        if titleBarCache.count > 40 { titleBarCache.removeAll() }
        titleBarCache[key] = image
        lock.unlock()
        return image
    }
}
