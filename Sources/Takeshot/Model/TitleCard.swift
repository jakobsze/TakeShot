import Foundation
import AppKit

/// Which title card: its own time before the recording starts, or after it ends.
enum TitleCardKind: String, Codable, Hashable, CaseIterable {
    case intro, outro
    var label: String { self == .intro ? "Intro card" : "Outro card" }
}

/// What fills a title card behind its text.
enum TitleCardBackground: String, Codable, CaseIterable {
    case color, image, video
    var label: String {
        switch self {
        case .color: return "Colour"
        case .image: return "Image"
        case .video: return "Video"
        }
    }
}

/// The parts of a title card that can be moved and resized on the preview.
enum TitleCardPart: String, CaseIterable, Hashable {
    case logo, title, subtitle
}

/// Where a card part sits: its centre as a fraction of the canvas (y from the top),
/// and its size relative to the default (1 = default).
struct CardPlacement: Codable, Equatable {
    var x: Double
    var y: Double
    var scale: Double = 1
}

extension StyleConfig {
    func cardTitle(_ kind: TitleCardKind) -> String { kind == .intro ? introTitle : outroTitle }
    func cardSubtitle(_ kind: TitleCardKind) -> String { kind == .intro ? introSubtitle : outroSubtitle }
    func cardDuration(_ kind: TitleCardKind) -> Double { kind == .intro ? introDuration : outroDuration }

    /// A card is shown when it has a title or a subtitle.
    func hasCard(_ kind: TitleCardKind) -> Bool { !cardTitle(kind).isEmpty || !cardSubtitle(kind).isEmpty }

    /// How much time the card adds to the video (before the clips for the intro, after them for
    /// the outro); 0 when it isn't shown.
    func cardLength(_ kind: TitleCardKind) -> Double { hasCard(kind) ? max(0.1, cardDuration(kind)) : 0 }

    /// The card's time range in output (edited) time, or nil when it isn't shown.
    /// `total` includes the cards' own time (see `ClipMap`).
    func cardRange(_ kind: TitleCardKind, total: Double) -> (start: Double, end: Double)? {
        guard hasCard(kind), total > 0 else { return nil }
        let length = min(cardLength(kind), total)
        return kind == .intro ? (0, length) : (total - length, total)
    }

    func cardPlacement(_ part: TitleCardPart) -> CardPlacement? {
        switch part {
        case .logo: return titleCardLogoPlacement
        case .title: return titleCardTitlePlacement
        case .subtitle: return titleCardSubtitlePlacement
        }
    }

    mutating func setCardPlacement(_ part: TitleCardPart, _ p: CardPlacement?) {
        switch part {
        case .logo: titleCardLogoPlacement = p
        case .title: titleCardTitlePlacement = p
        case .subtitle: titleCardSubtitlePlacement = p
        }
    }

    /// The video a card with a video background plays (nil when it has none).
    var titleCardVideo: String? { titleCardBackground == .video ? titleCardVideoPath : nil }
}

/// Fonts for branding: the brand font family, or the system font when none is set.
enum BrandFont {
    static func font(family: String, size: CGFloat, weight: NSFont.Weight) -> NSFont {
        guard !family.isEmpty else { return NSFont.systemFont(ofSize: size, weight: weight) }
        // NSFontManager weights run 0…15; 5 is regular, 9 bold.
        let w: Int = weight == .heavy ? 11 : weight == .bold ? 9 : weight == .semibold ? 8 : weight == .medium ? 6 : 5
        if let f = NSFontManager.shared.font(withFamily: family, traits: [], weight: w, size: size) { return f }
        if let f = NSFont(name: family, size: size) { return f }
        return NSFont.systemFont(ofSize: size, weight: weight)
    }

    /// Font families installed on this Mac, for the font menu.
    static var families: [String] { NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") } }
}
