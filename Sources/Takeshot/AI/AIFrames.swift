import AVFoundation
import AppKit

/// Pictures for AI apps: small JPEGs, made with the same renderer as the preview and export.
enum AIFrames {
    static func edited(_ state: RenderState, at times: [Double]) async throws -> [Data] {
        let built = try await CompositionBuilder.build(state: state, box: RenderStateBox(state, highQuality: true), renderSize: state.canvasSize(shortSide: 720), fps: 30)
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.videoComposition = built.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var result: [Data] = []
        for t in times {
            let image = try await generator.image(at: CMTime(seconds: min(t, max(0, built.outputDuration - 0.05)), preferredTimescale: 600)).image
            result.append(try jpeg(image))
        }
        return result
    }

    /// The recorded screen with a grid. Covers are drawn solid, so what the user hid isn't sent.
    static func recording(_ state: RenderState, at times: [Double]) async throws -> [Data] {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: state.folder.appendingPathComponent(state.project.screenFileName)))
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var result: [Data] = []
        for t in times {
            let s = min(state.clipMap.sourceTime(atOutput: t), max(0, state.project.duration - 0.05))
            let image = try await generator.image(at: CMTime(seconds: s, preferredTimescale: 600)).image
            let covers = state.project.masks.filter { $0.kind != .highlight && $0.start <= s + 0.05 && $0.end >= s - 0.05 }
            result.append(try jpeg(withGrid(image, covers: covers.map(\.rect))))
        }
        return result
    }

    private static func withGrid(_ image: CGImage, covers: [CGRect]) throws -> CGImage {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw AIToolError("Couldn't make the picture.") }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        for r in covers { context.fill(CGRect(x: r.minX * w, y: (1 - r.maxY) * h, width: r.width * w, height: r.height * h).insetBy(dx: -2, dy: -2)) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let label: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold), .foregroundColor: NSColor.white, .backgroundColor: NSColor.black]
        for i in 1...9 {
            let f = CGFloat(i) / 10
            // Dark next to light, so it shows on any picture.
            for (offset, color) in [(CGFloat(0), CGColor(gray: 0, alpha: 0.35)), (1, CGColor(gray: 1, alpha: 0.35))] {
                context.setFillColor(color)
                context.fill(CGRect(x: (f * w).rounded() + offset, y: 0, width: 1, height: h))
                context.fill(CGRect(x: 0, y: ((1 - f) * h).rounded() + offset, width: w, height: 1))
            }
            let text = String(format: "%.1f", Double(i) / 10) as NSString
            text.draw(at: CGPoint(x: f * w + 3, y: h - 15), withAttributes: label)
            text.draw(at: CGPoint(x: 2, y: (1 - f) * h + 3), withAttributes: label)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let result = context.makeImage() else { throw AIToolError("Couldn't make the picture.") }
        return result
    }

    private static func jpeg(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { throw AIToolError("Couldn't make the picture.") }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.75, kCGImageDestinationImageMaxPixelSize: 1280] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw AIToolError("Couldn't make the picture.") }
        return data as Data
    }
}
