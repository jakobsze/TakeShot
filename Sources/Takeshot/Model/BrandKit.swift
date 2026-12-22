import Foundation

/// A saved brand: logo, font, title-card look and intro/outro text. Applying it
/// changes only these fields, so a project keeps its own layout and
/// background. Stored as JSON in Application Support/Takeshot/Brands, with a
/// copy of the logo next to it (so moving the original doesn't break it).
struct BrandKit: Codable, Equatable {
    var logoFileName: String?
    var logoCorner: CameraCorner = .topRight
    var logoSize: Double = 0.14
    var logoOpacity: Double = 0.9
    var introTitle = ""
    var introSubtitle = ""
    var introDuration: Double = 3
    var outroTitle = ""
    var outroSubtitle = ""
    var outroDuration: Double = 3
    var titleCardColorHex = "111114"
    var titleCardTextHex = "FFFFFF"
    var titleCardShowsLogo = true
    // Added later, so optional: older kits don't have them.
    var brandFontName: String?
    var titleCardBackground: TitleCardBackground?
    var titleCardImagePath: String?
    var titleCardVideoPath: String?
    var titleCardLogoPlacement: CardPlacement?
    var titleCardTitlePlacement: CardPlacement?
    var titleCardSubtitlePlacement: CardPlacement?

    init(style: StyleConfig, logoFileName: String?) {
        self.logoFileName = logoFileName
        logoCorner = style.logoCorner
        logoSize = style.logoSize
        logoOpacity = style.logoOpacity
        introTitle = style.introTitle
        introSubtitle = style.introSubtitle
        introDuration = style.introDuration
        outroTitle = style.outroTitle
        outroSubtitle = style.outroSubtitle
        outroDuration = style.outroDuration
        titleCardColorHex = style.titleCardColorHex
        titleCardTextHex = style.titleCardTextHex
        titleCardShowsLogo = style.titleCardShowsLogo
        brandFontName = style.brandFontName
        titleCardBackground = style.titleCardBackground
        titleCardImagePath = style.titleCardImagePath
        titleCardVideoPath = style.titleCardVideoPath
        titleCardLogoPlacement = style.titleCardLogoPlacement
        titleCardTitlePlacement = style.titleCardTitlePlacement
        titleCardSubtitlePlacement = style.titleCardSubtitlePlacement
    }

    func apply(to style: inout StyleConfig, logoPath: String?) {
        style.logoPath = logoPath
        style.logoCorner = logoCorner
        style.logoSize = logoSize
        style.logoOpacity = logoOpacity
        style.introTitle = introTitle
        style.introSubtitle = introSubtitle
        style.introDuration = introDuration
        style.outroTitle = outroTitle
        style.outroSubtitle = outroSubtitle
        style.outroDuration = outroDuration
        style.titleCardColorHex = titleCardColorHex
        style.titleCardTextHex = titleCardTextHex
        style.titleCardShowsLogo = titleCardShowsLogo
        style.brandFontName = brandFontName ?? ""
        style.titleCardBackground = titleCardBackground ?? .color
        style.titleCardImagePath = titleCardImagePath
        style.titleCardVideoPath = titleCardVideoPath
        style.titleCardLogoPlacement = titleCardLogoPlacement
        style.titleCardTitlePlacement = titleCardTitlePlacement
        style.titleCardSubtitlePlacement = titleCardSubtitlePlacement
    }
}

enum BrandStore {
    static var folder: URL {
        let url = PresetStore.supportFolder.appendingPathComponent("Brands", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func names() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// The kit and the full path of its logo copy.
    static func load(name: String) -> (BrandKit, String?)? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("\(name).json")),
              let kit = try? JSONDecoder().decode(BrandKit.self, from: data) else { return nil }
        let logo = kit.logoFileName.map { folder.appendingPathComponent($0).path }
        return (kit, logo.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil })
    }

    static func save(style: StyleConfig, name: String) {
        let safe = PresetStore.sanitized(name)
        var logoName: String?
        if let path = style.logoPath, FileManager.default.fileExists(atPath: path) {
            let source = URL(fileURLWithPath: path)
            let name = "\(safe)-logo.\(source.pathExtension.isEmpty ? "png" : source.pathExtension)"
            let dest = folder.appendingPathComponent(name)
            if source.standardizedFileURL != dest.standardizedFileURL {
                try? FileManager.default.removeItem(at: dest)
                try? FileManager.default.copyItem(at: source, to: dest)
            }
            logoName = name
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(BrandKit(style: style, logoFileName: logoName)) else { return }
        try? data.write(to: folder.appendingPathComponent("\(safe).json"), options: .atomic)
    }

    static func delete(name: String) {
        if let (kit, _) = load(name: name), let logo = kit.logoFileName {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(logo))
        }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(name).json"))
    }
}
