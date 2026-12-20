import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// A device frame the user loaded: a picture whose screen is see-through.
/// The screen is found in the picture itself (the largest see-through area
/// that doesn't reach its edge), in any shape: round corners, a camera notch
/// or island, slightly slanted sides.
final class CustomFrame {
    let image: CGImage
    /// The visible part of the picture, without empty margins (pixels, top-left origin).
    let bounds: CGRect
    /// The box around the screen, in the same space.
    let screen: CGRect
    /// The screen's shape grown a few pixels under the bezel: white inside,
    /// black outside, same size as `image`. Cuts the recording and the black
    /// behind it, so neither shows past a thin bezel.
    let screenMask: CGImage

    init?(image: CGImage) {
        let w = image.width, h = image.height
        guard w > 8, h > 8, w <= 16384, h <= 16384,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return nil }
        let alpha = data.assumingMemoryBound(to: UInt8.self)
        let stride = ctx.bytesPerRow

        // Label see-through areas from horizontal runs, joining runs that touch the row above.
        struct Run { var x0: Int, x1: Int, y: Int, label: Int }
        var parent: [Int] = []
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        var runs: [Run] = []
        var previous = 0..<0
        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in 0..<h {
            let row = alpha + y * stride
            let start = runs.count
            var x = 0, above = previous.lowerBound
            while x < w {
                if row[x] > 12 { minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = y }
                guard row[x] < 128 else { x += 1; continue }
                let x0 = x
                while x < w, row[x] < 128 {
                    if row[x] > 12 { minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = y }
                    x += 1
                }
                var label = -1
                while above < previous.upperBound, runs[above].x1 <= x0 { above += 1 }
                var a = above
                while a < previous.upperBound, runs[a].x0 < x {
                    let r = root(runs[a].label)
                    if label < 0 { label = r } else if r != label { parent[r] = label }
                    a += 1
                }
                if label < 0 { label = parent.count; parent.append(label) }
                runs.append(Run(x0: x0, x1: x, y: y, label: label))
            }
            previous = start..<runs.count
        }
        guard maxX >= minX else { return nil }

        struct Area { var count = 0, x0 = Int.max, x1 = 0, y0 = Int.max, y1 = 0, open = false }
        var areas: [Int: Area] = [:]
        for r in runs {
            var a = areas[root(r.label)] ?? Area()
            a.count += r.x1 - r.x0
            a.x0 = min(a.x0, r.x0); a.x1 = max(a.x1, r.x1); a.y0 = min(a.y0, r.y); a.y1 = max(a.y1, r.y + 1)
            if r.x0 == 0 || r.x1 == w || r.y == 0 || r.y == h - 1 { a.open = true }
            areas[root(r.label)] = a
        }
        // Small gaps (a speaker hole, the space inside a stand) aren't a screen.
        guard let best = areas.filter({ !$0.value.open }).max(by: { $0.value.count < $1.value.count }),
              best.value.count * 20 >= (maxX - minX + 1) * (maxY - minY + 1) else { return nil }

        guard let maskCtx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let maskData = maskCtx.data else { return nil }
        memset(maskData, 0, maskCtx.bytesPerRow * h)
        let mask = maskData.assumingMemoryBound(to: UInt8.self)
        let grow = max(2, w / 1000)
        for r in runs where root(r.label) == best.key {
            let x0 = max(0, r.x0 - grow), x1 = min(w, r.x1 + grow)
            for y in max(0, r.y - grow)...min(h - 1, r.y + grow) {
                memset(mask + y * maskCtx.bytesPerRow + x0, 255, x1 - x0)
            }
        }
        guard let maskImage = maskCtx.makeImage() else { return nil }
        self.image = image
        screenMask = maskImage
        bounds = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        screen = CGRect(x: best.value.x0, y: best.value.y0, width: best.value.x1 - best.value.x0, height: best.value.y1 - best.value.y0)
    }
}

/// The user's own frames: one PNG each in Application Support/Takeshot/Frames.
/// A project stores only the frame's name.
enum CustomFrameStore {
    enum ImportError: LocalizedError {
        case unreadable, noScreen, notSaved
        var errorDescription: String? {
            switch self {
            case .unreadable: return "This file couldn't be opened as a picture."
            case .noScreen: return "No see-through screen was found in this picture."
            case .notSaved: return "The frame couldn't be saved."
            }
        }
        var recoverySuggestion: String? {
            switch self {
            case .unreadable: return "Choose a PNG file."
            case .noScreen: return "Use a PNG where the device's screen is transparent, with the device's edge all the way around it. A black or white screen doesn't work."
            case .notSaved: return "Check that there is free space on your Mac and try again."
            }
        }
    }

    /// Longest side kept: enough for a 4K export.
    private static let maxSide = 5120

    static var folder: URL {
        // Tests keep their frames away from the user's.
        let url = ProcessInfo.processInfo.environment["TAKESHOT_TEST_FRAMES_FOLDER"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? PresetStore.supportFolder.appendingPathComponent("Frames", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func file(_ name: String) -> URL { folder.appendingPathComponent(PresetStore.sanitized(name) + ".png") }

    static func names() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension.lowercased() == "png" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private static let lock = NSLock()
    private static var loaded: [String: CustomFrame] = [:]
    private static var missing: Set<String> = []

    static func frame(_ name: String) -> CustomFrame? {
        guard !name.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let f = loaded[name] { return f }
        if missing.contains(name) { return nil }
        guard let image = read(file(name)), let f = CustomFrame(image: image) else { missing.insert(name); return nil }
        // Frames are large: keep the ones in use, not every one ever tried.
        if loaded.count >= 3 { loaded.removeAll() }
        loaded[name] = f
        return f
    }

    private static func read(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        if max(w, h) <= maxSide { return CGImageSourceCreateImageAtIndex(src, 0, nil) }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                            kCGImageSourceThumbnailMaxPixelSize: maxSide] as CFDictionary)
    }

    /// Checks the picture, copies it into the library and returns the frame's name.
    static func add(_ url: URL) throws -> String {
        guard let image = read(url) else { throw ImportError.unreadable }
        guard CustomFrame(image: image) != nil else { throw ImportError.noScreen }
        let base = PresetStore.sanitized(url.deletingPathExtension().lastPathComponent)
        let taken = Set(names().map { $0.lowercased() })
        var name = base, n = 2
        while taken.contains(name.lowercased()) { name = "\(base) \(n)"; n += 1 }
        guard let dest = CGImageDestinationCreateWithURL(file(name) as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw ImportError.notSaved }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw ImportError.notSaved }
        lock.lock(); missing.remove(name); lock.unlock()
        return name
    }

    /// Moves the frame to the Trash.
    static func remove(_ name: String) throws {
        try FileManager.default.trashItem(at: file(name), resultingItemURL: nil)
        lock.lock(); loaded[name] = nil; missing.insert(name); lock.unlock()
    }
}
