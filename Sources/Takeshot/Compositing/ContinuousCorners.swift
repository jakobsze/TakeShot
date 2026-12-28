import SwiftUI
import CoreImage

/// Rounded rectangles with Apple's continuous corner curve (the smooth
/// "squircle" corner used across macOS), for everything drawn outside
/// SwiftUI: rendered video frames, Core Graphics badges and overlay layers.
/// Shapes whose radius reaches half their short side stay true circles and
/// capsules, as in Apple's own apps.
enum ContinuousCorners {
    static func path(in rect: CGRect, radius: CGFloat) -> CGPath {
        let r = max(0, min(radius, min(rect.width, rect.height) / 2))
        if r >= min(rect.width, rect.height) / 2 - 0.01 {
            return Capsule(style: .circular).path(in: rect).cgPath
        }
        return RoundedRectangle(cornerRadius: r, style: .continuous).path(in: rect).cgPath
    }

    private static let cache: NSCache<NSString, CIImage> = {
        let c = NSCache<NSString, CIImage>()
        c.countLimit = 64
        return c
    }()

    /// A white-on-black mask (for `CIBlendWithMask`) of `rect` with continuous
    /// corners. Only the corners differ from a plain rectangle, so one small
    /// version of the shape is drawn (and cached), its corners are placed in
    /// the corners and its edges are stretched in between. Cheap for any size.
    ///
    /// `rect` is rarely on whole pixels. The small version is drawn with the
    /// same part-pixel edges and its pieces are only ever moved by whole pixels:
    /// moved by part of a pixel, they let a hairline through along the edges.
    static func mask(rect: CGRect, radius: CGFloat) -> CIImage? {
        let r = max(0, min(radius, min(rect.width, rect.height) / 2))
        let outer = rect.integral
        let offset = CGPoint(x: rect.minX - outer.minX, y: rect.minY - outer.minY)
        // The continuous curve reaches about 1.53 × radius along each edge.
        let k = ceil(r * 1.6) + 1
        let side = 2 * k + 1
        guard outer.width > side, outer.height > side else {
            // Too small to slice (or a circle/capsule): draw the whole shape.
            return raster(CGRect(origin: offset, size: rect.size), radius: r)?
                .transformed(by: CGAffineTransform(translationX: outer.minX, y: outer.minY))
        }
        let small = CGRect(x: offset.x, y: offset.y, width: rect.width - (outer.width - side), height: rect.height - (outer.height - side))
        guard let tile = raster(small, radius: r) else { return nil }
        var result = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: outer.insetBy(dx: 1, dy: 1))
        // One pixel of each edge, stretched between the corners.
        let edges: [(CGPoint, CGRect)] = [
            (CGPoint(x: k, y: 0), CGRect(x: outer.minX + k, y: outer.minY, width: outer.width - 2 * k, height: 1)),
            (CGPoint(x: k, y: side - 1), CGRect(x: outer.minX + k, y: outer.maxY - 1, width: outer.width - 2 * k, height: 1)),
            (CGPoint(x: 0, y: k), CGRect(x: outer.minX, y: outer.minY + k, width: 1, height: outer.height - 2 * k)),
            (CGPoint(x: side - 1, y: k), CGRect(x: outer.maxX - 1, y: outer.minY + k, width: 1, height: outer.height - 2 * k)),
        ]
        for (pixel, strip) in edges {
            result = tile.cropped(to: CGRect(origin: pixel, size: CGSize(width: 1, height: 1))).clampedToExtent().cropped(to: strip).composited(over: result)
        }
        for right in [false, true] {
            for top in [false, true] {
                let source = CGRect(x: right ? side - k : 0, y: top ? side - k : 0, width: k, height: k)
                let move = CGAffineTransform(translationX: right ? outer.maxX - side : outer.minX, y: top ? outer.maxY - side : outer.minY)
                result = tile.cropped(to: source).transformed(by: move).composited(over: result)
            }
        }
        return result
    }

    /// The shape drawn where `rect` is (its origin within the first pixel), cached.
    private static func raster(_ rect: CGRect, radius: CGFloat) -> CIImage? {
        let key = String(format: "%.3f,%.3f %.3fx%.3f r%.2f", rect.minX, rect.minY, rect.width, rect.height, radius) as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let width = Int(ceil(rect.maxX - 0.0001)), height = Int(ceil(rect.maxY - 0.0001))
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.addPath(path(in: rect, radius: radius))
        ctx.fillPath()
        guard let cg = ctx.makeImage() else { return nil }
        // Raw values: no colour management, so antialiased edges keep their exact coverage.
        let image = CIImage(cgImage: cg, options: [.colorSpace: NSNull()])
        cache.setObject(image, forKey: key)
        return image
    }
}
