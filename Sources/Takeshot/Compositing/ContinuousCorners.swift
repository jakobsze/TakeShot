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
    /// rounded square per radius is drawn (and cached) and its four quarters
    /// are placed in the corners; the rest is a plain fill. Cheap for any size,
    /// including shapes that change size every frame.
    static func mask(rect: CGRect, radius: CGFloat) -> CIImage? {
        let r = max(0, min(radius, min(rect.width, rect.height) / 2))
        // The continuous curve reaches about 1.53 × radius along each edge.
        let k = ceil(r * 1.6)
        let white = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: rect)
        guard 2 * k <= min(rect.width, rect.height), let tile = roundedSquare(side: 2 * k, radius: r) else {
            // Too small to slice (or a circle/capsule): draw the whole shape.
            return raster(size: rect.size, radius: r)?.transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
        }
        var result = white
        let quarters: [(CGRect, CGPoint)] = [
            (CGRect(x: 0, y: 0, width: k, height: k), CGPoint(x: rect.minX, y: rect.minY)),
            (CGRect(x: k, y: 0, width: k, height: k), CGPoint(x: rect.maxX - k, y: rect.minY)),
            (CGRect(x: 0, y: k, width: k, height: k), CGPoint(x: rect.minX, y: rect.maxY - k)),
            (CGRect(x: k, y: k, width: k, height: k), CGPoint(x: rect.maxX - k, y: rect.maxY - k)),
        ]
        for (source, origin) in quarters {
            let piece = tile.cropped(to: source)
                .transformed(by: CGAffineTransform(translationX: origin.x - source.minX, y: origin.y - source.minY))
            result = piece.composited(over: result)
        }
        return result
    }

    private static func roundedSquare(side: CGFloat, radius: CGFloat) -> CIImage? {
        raster(size: CGSize(width: side, height: side), radius: radius)
    }

    /// The whole shape drawn at the origin, cached by size and radius.
    private static func raster(size: CGSize, radius: CGFloat) -> CIImage? {
        let key = String(format: "%.2fx%.2fr%.2f", size.width, size.height, radius) as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let width = Int(ceil(size.width)), height = Int(ceil(size.height))
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.addPath(path(in: CGRect(origin: .zero, size: size), radius: radius))
        ctx.fillPath()
        guard let cg = ctx.makeImage() else { return nil }
        // Raw values: no colour management, so antialiased edges keep their exact coverage.
        let image = CIImage(cgImage: cg, options: [.colorSpace: NSNull()])
        cache.setObject(image, forKey: key)
        return image
    }
}
