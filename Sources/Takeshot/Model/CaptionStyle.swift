import AppKit

enum CaptionWeight: String, Codable, CaseIterable {
    case regular, semibold, heavy
    var label: String {
        switch self {
        case .regular: return "Regular"
        case .semibold: return "Semibold"
        case .heavy: return "Heavy"
        }
    }
    var font: NSFont.Weight {
        switch self {
        case .regular: return .regular
        case .semibold: return .semibold
        case .heavy: return .heavy
        }
    }
}

enum CaptionVertical: String, Codable, CaseIterable {
    case top, middle, bottom
    var label: String { rawValue.capitalized }
}

enum CaptionHorizontal: String, Codable, CaseIterable {
    case left, center, right
    var label: String { self == .center ? "Centre" : rawValue.capitalized }
}

/// What marks the word being spoken.
enum CaptionHighlight: String, Codable, CaseIterable {
    case none, color, box
    var label: String {
        switch self {
        case .none: return "Off"
        case .color: return "Colour"
        case .box: return "Box"
        }
    }
}

/// How much of a caption is on screen at once.
enum CaptionAmount: String, Codable, CaseIterable {
    case whole, twoLines, oneLine, fourWords, twoWords, oneWord
    var label: String {
        switch self {
        case .whole: return "Whole caption"
        case .twoLines: return "Two lines"
        case .oneLine: return "One line"
        case .fourWords: return "Four words"
        case .twoWords: return "Two words"
        case .oneWord: return "One word"
        }
    }
    var words: Int? {
        switch self {
        case .fourWords: return 4
        case .twoWords: return 2
        case .oneWord: return 1
        default: return nil
        }
    }
    var lines: Int? {
        switch self {
        case .twoLines: return 2
        case .oneLine: return 1
        default: return nil
        }
    }
}

enum CaptionAnimation: String, Codable, CaseIterable {
    case none, fade, pop, slide
    var label: String { self == .none ? "Off" : rawValue.capitalized }
}

/// Ready-made caption looks. They set everything but the size, the position and whether captions show.
enum CaptionLook: String, CaseIterable, Identifiable {
    case classic, spoken, bold, clean
    var id: String { rawValue }
    var label: String {
        switch self {
        case .classic: return "Classic"
        case .spoken: return "Spoken word"
        case .bold: return "Bold"
        case .clean: return "Clean"
        }
    }

    func apply(to style: inout StyleConfig) {
        let d = StyleConfig()
        style.captionFontName = d.captionFontName
        style.captionWeight = d.captionWeight
        style.captionColorHex = d.captionColorHex
        style.captionBackgroundHex = d.captionBackgroundHex
        style.captionBackgroundOpacity = d.captionBackgroundOpacity
        style.captionOutline = d.captionOutline
        style.captionUppercase = d.captionUppercase
        style.captionHighlight = d.captionHighlight
        style.captionHighlightHex = d.captionHighlightHex
        style.captionAmount = d.captionAmount
        style.captionAnimation = d.captionAnimation
        switch self {
        case .classic:
            break
        case .spoken:
            style.captionHighlight = .box
            style.captionBackgroundOpacity = 0.8
        case .bold:
            style.captionWeight = .heavy
            style.captionBackgroundOpacity = 0
            style.captionOutline = 0.6
            style.captionUppercase = true
            style.captionHighlight = .color
            style.captionHighlightHex = "FFD60A"
            style.captionAmount = .fourWords
            style.captionAnimation = .pop
        case .clean:
            style.captionColorHex = "111114"
            style.captionBackgroundHex = "FFFFFF"
            style.captionBackgroundOpacity = 0.95
            style.captionAnimation = .slide
        }
    }

    func matches(_ style: StyleConfig) -> Bool {
        var applied = style
        apply(to: &applied)
        return applied == style
    }
}
