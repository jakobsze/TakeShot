import Foundation
import CoreGraphics
import CoreImage

/// Draws the device frames (laptop, desktop display, phone) around the
/// recording's card, with soft highlights so they read as solid objects.
/// Everything is drawn here; no images from anywhere else.
enum DeviceChrome {
    /// Bezel thickness around the screen.
    static func bezel(_ device: DeviceFrame, card: CGRect) -> CGFloat {
        switch device {
        case .none: return 0
        case .laptop: return card.width * 0.022
        case .display: return card.width * 0.018
        case .phone: return min(card.width, card.height) * 0.045
        }
    }

    /// The device image and where its bottom-left corner goes (CI space,
    /// y up), for a card at `card` (CI space).
    static func image(_ device: DeviceFrame, card: CGRect, screenRadius: CGFloat, colorHex: String) -> (CGImage, CGPoint)? {
        guard device != .none, card.width > 4, card.height > 4 else { return nil }
        let b = bezel(device, card: card)
        let body = card.insetBy(dx: -b, dy: -b)
        // Extra space below the body for the laptop base or display stand.
        let below: CGFloat
        let overhang: CGFloat
        switch device {
        case .laptop: below = card.width * 0.045; overhang = card.width * 0.07
        case .display: below = card.width * 0.16; overhang = 0
        default: below = 0; overhang = 0
        }
        let bounds = CGRect(x: body.minX - overhang, y: body.minY - below, width: body.width + overhang * 2, height: body.height + below).integral
        let w = Int(bounds.width), h = Int(bounds.height)
        guard w > 0, h > 0, w < 16384, h < 16384,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
        let (r, g, bl) = hexComponents(colorHex)
        let bodyColor = CGColor(srgbRed: r, green: g, blue: bl, alpha: 1)
        let light = CGColor(srgbRed: min(1, r + 0.18), green: min(1, g + 0.18), blue: min(1, bl + 0.18), alpha: 1)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

        // Stand / base first, so the body sits on top.
        switch device {
        case .laptop:
            let deck = CGRect(x: bounds.minX, y: body.minY - below, width: bounds.width, height: below * 0.62)
            let deckPath = ContinuousCorners.path(in: deck, radius: deck.height * 0.45)
            ctx.saveGState()
            ctx.addPath(deckPath)
            ctx.clip()
            let metal = CGGradient(colorsSpace: srgb, colors: [CGColor(srgbRed: 0.62, green: 0.63, blue: 0.66, alpha: 1),
                                                                CGColor(srgbRed: 0.86, green: 0.87, blue: 0.89, alpha: 1)] as CFArray, locations: [0, 1])!
            ctx.drawLinearGradient(metal, start: CGPoint(x: 0, y: deck.minY), end: CGPoint(x: 0, y: deck.maxY), options: [])
            // The notch for opening the lid.
            let notch = CGRect(x: deck.midX - deck.width * 0.08, y: deck.maxY - deck.height * 0.35, width: deck.width * 0.16, height: deck.height * 0.35)
            ctx.addPath(ContinuousCorners.path(in: notch, radius: notch.height * 0.5))
            ctx.setFillColor(CGColor(srgbRed: 0.55, green: 0.56, blue: 0.59, alpha: 1))
            ctx.fillPath()
            ctx.restoreGState()
            // Hinge between lid and base.
            let hinge = CGRect(x: body.minX + body.width * 0.02, y: deck.maxY, width: body.width * 0.96, height: below - deck.height)
            ctx.setFillColor(CGColor(srgbRed: 0.28, green: 0.28, blue: 0.3, alpha: 1))
            ctx.fill(hinge)
        case .display:
            let neck = CGRect(x: body.midX - body.width * 0.07, y: body.minY - below * 0.86, width: body.width * 0.14, height: below * 0.86)
            let metal = CGGradient(colorsSpace: srgb, colors: [CGColor(srgbRed: 0.66, green: 0.67, blue: 0.7, alpha: 1),
                                                                CGColor(srgbRed: 0.84, green: 0.85, blue: 0.87, alpha: 1),
                                                                CGColor(srgbRed: 0.66, green: 0.67, blue: 0.7, alpha: 1)] as CFArray, locations: [0, 0.5, 1])!
            ctx.saveGState()
            ctx.clip(to: neck)
            ctx.drawLinearGradient(metal, start: CGPoint(x: neck.minX, y: 0), end: CGPoint(x: neck.maxX, y: 0), options: [])
            ctx.restoreGState()
            let foot = CGRect(x: body.midX - body.width * 0.17, y: body.minY - below, width: body.width * 0.34, height: below * 0.14)
            ctx.saveGState()
            ctx.addPath(ContinuousCorners.path(in: foot, radius: foot.height * 0.45))
            ctx.clip()
            ctx.drawLinearGradient(metal, start: CGPoint(x: foot.minX, y: 0), end: CGPoint(x: foot.maxX, y: 0), options: [])
            ctx.restoreGState()
        default:
            break
        }

        // Body (bezel), with a faint rim light along the edge.
        let outerRadius = screenRadius + b
        let bodyPath = ContinuousCorners.path(in: body, radius: outerRadius)
        ctx.addPath(bodyPath)
        ctx.setFillColor(bodyColor)
        ctx.fillPath()
        ctx.addPath(ContinuousCorners.path(in: body.insetBy(dx: b * 0.06, dy: b * 0.06), radius: outerRadius - b * 0.06))
        ctx.setStrokeColor(light)
        ctx.setLineWidth(max(1, b * 0.08))
        ctx.strokePath()

        // Camera.
        let camR = max(1.5, b * (device == .phone ? 0 : 0.16))
        if device != .phone {
            ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.05, blue: 0.07, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: body.midX - camR, y: body.maxY - b / 2 - camR, width: camR * 2, height: camR * 2))
        }
        // The screen itself is drawn over this by the renderer.
        guard let image = ctx.makeImage() else { return nil }
        return (image, bounds.origin)
    }

    /// The phone's camera pill, drawn over the top of the screen.
    static func phoneIsland(card: CGRect) -> CIImage {
        // At the top of a portrait screen; at the left of a landscape one (the
        // phone turned on its side).
        let short = min(card.width, card.height)
        let length = short * 0.28, thickness = max(4, short * 0.06)
        let h = thickness
        let rect = card.width <= card.height
            ? CGRect(x: card.midX - length / 2, y: card.maxY - thickness * 1.45, width: length, height: thickness)
            : CGRect(x: card.minX + thickness * 0.45, y: card.midY - length / 2, width: thickness, height: length)
        return CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: rect)
            .applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: CIImage.empty(),
                kCIInputMaskImageKey: ContinuousCorners.mask(rect: rect, radius: h / 2) ?? CIImage(color: .white).cropped(to: rect),
            ]).cropped(to: rect)
    }
}
