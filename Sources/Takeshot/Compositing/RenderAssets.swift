import Foundation
import AppKit
import CoreImage
import CoreText

extension CGColor {
    static func fromHex(_ hex: String, alpha: CGFloat = 1) -> CGColor {
        let (r, g, b) = hexComponents(hex)
        return CGColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }
}

extension CIColor {
    static func fromHex(_ hex: String, alpha: CGFloat = 1) -> CIColor {
        let (r, g, b) = hexComponents(hex)
        return CIColor(red: r, green: g, blue: b, alpha: alpha, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) ?? CIColor(red: r, green: g, blue: b, alpha: alpha)
    }
}

func hexComponents(_ hex: String) -> (CGFloat, CGFloat, CGFloat) {
    let s = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
    var value: UInt64 = 0
    Scanner(string: s).scanHexInt64(&value)
    return (CGFloat((value & 0xFF0000) >> 16) / 255, CGFloat((value & 0x00FF00) >> 8) / 255, CGFloat(value & 0x0000FF) / 255)
}

/// A background wallpaper: one of Takeshot's own packs (bundled in the app's
/// Resources/Wallpapers/<pack>/) or one of macOS's desktop pictures, read
/// from the system at runtime.
struct Wallpaper: Identifiable, Hashable {
    let path: String
    let thumbnailPath: String
    /// The pack it belongs to, shown as a tab in the Background panel.
    var collection: String = ""
    var id: String { path }
    var name: String { URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }

    /// A tab of wallpapers in the Background panel.
    struct Collection: Identifiable, Hashable {
        let id: String
        let title: String
        let wallpapers: [Wallpaper]
    }

    /// Bundled packs in tab order (folder name, tab title).
    static let packs: [(folder: String, title: String)] = [
        ("glow-cascade", "Glow"),
        ("liquid-states", "Liquid"),
        ("nebulous-hues", "Nebula"),
        ("translucent-layers", "Layers"),
        ("mesh-gradients", "Mesh"),
    ]
    static let systemCollectionID = "macos"

    static let collections: [Collection] = {
        var result: [Collection] = []
        if let root = Bundle.main.resourceURL?.appendingPathComponent("Wallpapers", isDirectory: true) {
            for pack in packs {
                let dir = root.appendingPathComponent(pack.folder, isDirectory: true)
                let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                    .filter { $0.lowercased().hasSuffix(".heic") }
                    .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                let wallpapers = files.map { file -> Wallpaper in
                    let thumb = dir.appendingPathComponent(".thumbnails/\(file)").path
                    return Wallpaper(path: dir.appendingPathComponent(file).path,
                                     thumbnailPath: FileManager.default.fileExists(atPath: thumb) ? thumb : dir.appendingPathComponent(file).path,
                                     collection: pack.folder)
                }
                if !wallpapers.isEmpty { result.append(Collection(id: pack.folder, title: pack.title, wallpapers: wallpapers)) }
            }
        }
        let system = systemWallpapers()
        if !system.isEmpty { result.append(Collection(id: systemCollectionID, title: "macOS", wallpapers: system)) }
        return result
    }()

    static let all: [Wallpaper] = collections.flatMap(\.wallpapers)

    /// Desktop pictures sharp enough to fill a video frame. Newer macOS
    /// versions ship most desktop pictures as `.madesktop` pointers whose full
    /// image is only downloaded when chosen as the desktop picture; only their
    /// tiny (~356 px) thumbnails are on disk, which looked badly blurred as a
    /// background. So only real image files of at least `minimumSize` pixels
    /// are offered.
    private static func systemWallpapers() -> [Wallpaper] {
        var result: [Wallpaper] = []
        let fm = FileManager.default
        var candidates: [String] = []
        for dir in ["/System/Library/Desktop Pictures", "/Library/Desktop Pictures"] {
            guard let files = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            candidates += files.sorted().map { "\(dir)/\($0)" }
        }
        candidates.append("/System/Library/Wallpapers/.default/DefaultAerial.heic")
        for path in candidates {
            let ext = (path as NSString).pathExtension.lowercased()
            guard ["heic", "jpg", "jpeg", "png"].contains(ext), isLargeEnough(path) else { continue }
            let file = (path as NSString).lastPathComponent
            let thumb = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(".thumbnails/\(file)")
            result.append(Wallpaper(path: path, thumbnailPath: fm.fileExists(atPath: thumb) ? thumb : path, collection: systemCollectionID))
        }
        return result
    }

    static let minimumSize = 1920

    /// Reads only the image header, not the pixels.
    private static func isLargeEnough(_ path: String) -> Bool {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
        else { return false }
        return max(w, h) >= minimumSize
    }

    /// The wallpaper to draw for a saved style. A bundled wallpaper saved from
    /// an app at another location is found again by its pack and file name; a
    /// project saved with one of the old low-resolution thumbnails gets the
    /// first wallpaper instead.
    static func resolvedPath(_ saved: String?) -> String? {
        guard let saved else { return all.first?.path }
        if all.contains(where: { $0.path == saved }) || BackgroundLibrary.isLibraryWallpaper(saved) { return saved }
        let url = URL(fileURLWithPath: saved)
        let pack = url.deletingLastPathComponent().lastPathComponent
        if let match = all.first(where: { $0.collection == pack && URL(fileURLWithPath: $0.path).lastPathComponent == url.lastPathComponent }) {
            return match.path
        }
        return all.first?.path
    }
}

/// A cursor bitmap with its hotspot, sized in points.
struct CursorImage {
    let image: CGImage
    let hotSpot: CGPoint
    let size: CGSize
}

/// Images that are drawn procedurally (or pulled from AppKit) once and reused.
enum RenderAssets {
    /// AppKit cursors must be read on the main thread; call once at launch.
    @MainActor static func prepare() {
        _ = defaultArrow
        _ = touchCursor
        _ = rippleRing
    }

    @MainActor static let defaultArrow: CursorImage = {
        let cursor = NSCursor.arrow
        return cursorImage(from: cursor.image, hotSpot: cursor.hotSpot) ?? CursorImage(image: touchCursor.image, hotSpot: CGPoint(x: 0, y: 0), size: CGSize(width: 20, height: 20))
    }()

    static func cursorImage(from image: NSImage, hotSpot: NSPoint) -> CursorImage? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        var rect = NSRect(x: 0, y: 0, width: size.width * 4, height: size.height * 4)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        return CursorImage(image: cg, hotSpot: hotSpot, size: size)
    }

    static let touchCursor: CursorImage = {
        let px = 128
        let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let rect = CGRect(x: 8, y: 8, width: px - 16, height: px - 16)
        ctx.setFillColor(CGColor(gray: 0.15, alpha: 0.55))
        ctx.fillEllipse(in: rect)
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.95))
        ctx.setLineWidth(7)
        ctx.strokeEllipse(in: rect.insetBy(dx: 3.5, dy: 3.5))
        return CursorImage(image: ctx.makeImage()!, hotSpot: CGPoint(x: 12, y: 12), size: CGSize(width: 24, height: 24))
    }()

    static let rippleRing: CGImage = {
        let px = 256
        let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
        ctx.setLineWidth(12)
        ctx.strokeEllipse(in: CGRect(x: 8, y: 8, width: px - 16, height: px - 16))
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.25))
        ctx.fillEllipse(in: CGRect(x: 14, y: 14, width: px - 28, height: px - 28))
        return ctx.makeImage()!
    }()

    /// Loads cursor shapes captured during a recording.
    static func loadRecordedCursors(folder: URL) -> (CursorShapeLog?, [Int: CursorImage]) {
        let url = folder.appendingPathComponent(CursorShapeLog.fileName)
        guard let data = try? Data(contentsOf: url),
              let log = try? JSONDecoder().decode(CursorShapeLog.self, from: data) else { return (nil, [:]) }
        var images: [Int: CursorImage] = [:]
        for shape in log.shapes {
            let file = folder.appendingPathComponent(CursorShapeLog.folderName).appendingPathComponent(shape.fileName)
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            images[shape.id] = CursorImage(image: image, hotSpot: CGPoint(x: shape.hotX, y: shape.hotY), size: CGSize(width: shape.width, height: shape.height))
        }
        return (log, images)
    }

    /// Generates (once) a short synthetic mouse-click sound used for the
    /// "click sounds" option.
    static let clickSoundURL: URL = {
        let url = PresetStore.supportFolder.appendingPathComponent("click.wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let sampleRate = 44100
        let count = Int(Double(sampleRate) * 0.06)
        var samples = [Int16](repeating: 0, count: count)
        var seed: UInt32 = 12345
        for i in 0..<count {
            let t = Double(i) / Double(sampleRate)
            seed = seed &* 1664525 &+ 1013904223
            let noise = Double(Int32(bitPattern: seed)) / Double(Int32.max)
            let env = exp(-t * 140)
            let tone = sin(2 * .pi * 2200 * t) * exp(-t * 90)
            let v = (noise * 0.55 + tone * 0.6) * env
            samples[i] = Int16(max(-1, min(1, v)) * 30000)
        }
        var data = Data()
        func append<T>(_ value: T) { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
        let byteCount = count * 2
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + byteCount).littleEndian)
        data.append(contentsOf: Array("WAVE".utf8)); data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16).littleEndian); append(UInt16(1).littleEndian); append(UInt16(1).littleEndian)
        append(UInt32(sampleRate).littleEndian); append(UInt32(sampleRate * 2).littleEndian)
        append(UInt16(2).littleEndian); append(UInt16(16).littleEndian)
        data.append(contentsOf: Array("data".utf8)); append(UInt32(byteCount).littleEndian)
        samples.forEach { append($0.littleEndian) }
        try? data.write(to: url)
        return url
    }()

    // MARK: - Text

    /// Renders text into a rounded "pill" image (keystrokes, captions).
    static func textPill(_ text: String, fontSize: CGFloat, maxWidth: CGFloat, background: CGColor, weight: NSFont.Weight = .semibold) -> CGImage? {
        guard !text.isEmpty, fontSize > 1 else { return nil }
        let font = NSFont.systemFont(ofSize: fontSize, weight: weight)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ])
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let padX = fontSize * 0.7
        let padY = fontSize * 0.42
        let constraint = CGSize(width: max(10, maxWidth - padX * 2), height: .greatestFiniteMagnitude)
        let textSize = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(location: 0, length: 0), nil, constraint, nil)
        let width = Int(ceil(textSize.width + padX * 2))
        let height = Int(ceil(textSize.height + padY * 2))
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let radius = min(CGFloat(height) / 2, fontSize * 0.6)
        ctx.addPath(ContinuousCorners.path(in: CGRect(x: 0, y: 0, width: width, height: height), radius: radius))
        ctx.setFillColor(background)
        ctx.fillPath()
        let path = CGPath(rect: CGRect(x: padX, y: padY, width: ceil(textSize.width) + 1, height: ceil(textSize.height)), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, ctx)
        return ctx.makeImage()
    }

    /// macOS-style window title bar (traffic lights) for the window frame option.
    static func titleBar(width: Int, height: Int, dark: Bool, unit: CGFloat) -> CGImage? {
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(dark ? CGColor(srgbRed: 0.17, green: 0.17, blue: 0.18, alpha: 1) : CGColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(dark ? CGColor(gray: 0, alpha: 0.6) : CGColor(gray: 0.78, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: max(1, unit)))
        let r = 6.5 * unit
        let colors = [CGColor(srgbRed: 1, green: 0.373, blue: 0.341, alpha: 1),
                      CGColor(srgbRed: 0.996, green: 0.737, blue: 0.18, alpha: 1),
                      CGColor(srgbRed: 0.157, green: 0.784, blue: 0.251, alpha: 1)]
        for (i, color) in colors.enumerated() {
            let cx = 20 * unit + CGFloat(i) * 21 * unit
            ctx.setFillColor(color)
            ctx.fillEllipse(in: CGRect(x: cx - r, y: CGFloat(height) / 2 - r, width: r * 2, height: r * 2))
        }
        return ctx.makeImage()
    }

    /// Where each part of a title card goes, in canvas pixels with y from the top. Parts without
    /// a saved placement are stacked in the centre (logo, title, subtitle), as before placements
    /// existed. Used to draw the card and to put the editing boxes on the preview.
    struct TitleCardLayout {
        var logo: CGRect?
        var title: CGRect?
        var subtitle: CGRect?
        /// Font size of the title and subtitle, in pixels.
        var titleSize: CGFloat = 0
        var subtitleSize: CGFloat = 0
        func rect(_ part: TitleCardPart) -> CGRect? {
            switch part {
            case .logo: return logo
            case .title: return title
            case .subtitle: return subtitle
            }
        }
    }

    static func titleCardText(_ text: String, size: CGFloat, weight: NSFont.Weight, family: String, textHex: String, alpha: CGFloat) -> NSAttributedString {
        let (r, g, b) = hexComponents(textHex)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        return NSAttributedString(string: text, attributes: [
            .font: BrandFont.font(family: family, size: size, weight: weight),
            .foregroundColor: NSColor(srgbRed: r, green: g, blue: b, alpha: alpha),
            .paragraphStyle: paragraph,
        ])
    }

    static func titleCardLayout(size: CGSize, title: String, subtitle: String, style: StyleConfig, logo: CGImage?) -> TitleCardLayout {
        let w = size.width, h = size.height
        let unit = min(w, h) / 1080
        var layout = TitleCardLayout()
        func textSize(_ text: String, _ fontSize: CGFloat, _ weight: NSFont.Weight) -> CGSize? {
            guard !text.isEmpty else { return nil }
            let setter = CTFramesetterCreateWithAttributedString(titleCardText(text, size: fontSize, weight: weight, family: style.brandFontName,
                                                                               textHex: style.titleCardTextHex, alpha: 1))
            let maxW = w * 0.9
            let fit = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil, CGSize(width: maxW, height: .greatestFiniteMagnitude), nil)
            return CGSize(width: min(maxW, ceil(fit.width) + 2), height: ceil(fit.height))
        }
        let ts = CGFloat(style.titleCardTitlePlacement?.scale ?? 1), ss = CGFloat(style.titleCardSubtitlePlacement?.scale ?? 1)
        let ls = CGFloat(style.titleCardLogoPlacement?.scale ?? 1)
        layout.titleSize = 72 * unit * ts
        layout.subtitleSize = 36 * unit * ss
        let titleSz = textSize(title, layout.titleSize, .bold)
        let subtitleSz = textSize(subtitle, layout.subtitleSize, .medium)
        var logoSz: CGSize?
        if let logo {
            let aspect = CGFloat(logo.height) / CGFloat(max(1, logo.width))
            let lw = min(260 * unit / max(0.01, aspect), w * 0.4) * ls
            logoSz = CGSize(width: lw, height: lw * aspect)
        }
        // Centred stack of the parts that have no placement of their own.
        let gap = 28 * unit
        let stacked: [(TitleCardPart, CGSize)] = [(.logo, logoSz), (.title, titleSz), (.subtitle, subtitleSz)]
            .compactMap { part, sz in sz.map { (part, $0) } }
            .filter { style.cardPlacement($0.0) == nil }
        let total = stacked.map(\.1.height).reduce(0, +) + gap * CGFloat(max(0, stacked.count - 1))
        var top = (h - total) / 2
        var rects: [TitleCardPart: CGRect] = [:]
        for (part, sz) in stacked {
            rects[part] = CGRect(x: (w - sz.width) / 2, y: top, width: sz.width, height: sz.height)
            top += sz.height + gap
        }
        for (part, sz) in [(TitleCardPart.logo, logoSz), (.title, titleSz), (.subtitle, subtitleSz)] {
            guard let sz, let p = style.cardPlacement(part) else { continue }
            rects[part] = CGRect(x: CGFloat(p.x) * w - sz.width / 2, y: CGFloat(p.y) * h - sz.height / 2, width: sz.width, height: sz.height)
        }
        layout.logo = rects[.logo]
        layout.title = rects[.title]
        layout.subtitle = rects[.subtitle]
        return layout
    }

    /// A full-frame title card: background (colour or image; none when `clear`, for a video
    /// background drawn underneath), then the logo, title and subtitle where the layout puts them.
    static func titleCard(size: CGSize, title: String, subtitle: String, style: StyleConfig, logo: CGImage?,
                          backgroundImage: CGImage?, clear: Bool) -> CGImage? {
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let H = CGFloat(h)
        if !clear {
            ctx.setFillColor(CGColor.fromHex(style.titleCardColorHex))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            if let bg = backgroundImage {
                ctx.interpolationQuality = .high
                ctx.draw(bg, in: aspectFill(CGSize(width: bg.width, height: bg.height), in: CGRect(x: 0, y: 0, width: w, height: h)))
            }
        }
        let layout = titleCardLayout(size: size, title: title, subtitle: subtitle, style: style, logo: logo)
        func flipped(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: H - r.maxY, width: r.width, height: r.height) }
        if let logo, let r = layout.logo {
            ctx.interpolationQuality = .high
            ctx.draw(logo, in: flipped(r))
        }
        for (text, rect, fontSize, weight, alpha) in [(title, layout.title, layout.titleSize, NSFont.Weight.bold, CGFloat(1)),
                                                      (subtitle, layout.subtitle, layout.subtitleSize, .medium, 0.75)] {
            guard !text.isEmpty, let rect else { continue }
            let setter = CTFramesetterCreateWithAttributedString(titleCardText(text, size: fontSize, weight: weight, family: style.brandFontName,
                                                                               textHex: style.titleCardTextHex, alpha: alpha))
            // A little taller than measured, so the last line is never dropped.
            let r = flipped(rect).insetBy(dx: -1, dy: -2)
            CTFrameDraw(CTFramesetterCreateFrame(setter, CFRange(), CGPath(rect: r, transform: nil), nil), ctx)
        }
        return ctx.makeImage()
    }

    static func aspectFill(_ content: CGSize, in rect: CGRect) -> CGRect {
        guard content.width > 0, content.height > 0 else { return rect }
        let s = max(rect.width / content.width, rect.height / content.height)
        let sz = CGSize(width: content.width * s, height: content.height * s)
        return CGRect(x: rect.midX - sz.width / 2, y: rect.midY - sz.height / 2, width: sz.width, height: sz.height)
    }
}
