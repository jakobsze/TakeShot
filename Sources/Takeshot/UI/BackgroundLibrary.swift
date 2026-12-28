import SwiftUI
import AppKit

/// The user's own backgrounds, added with the "+" tiles in the Background
/// panel: colours, gradients and wallpaper images. Shared by all projects and
/// saved in Application Support. Wallpaper images are copied there, so they
/// keep working if the original file moves.
@MainActor
final class BackgroundLibrary: ObservableObject {
    static let shared = BackgroundLibrary()

    private struct Stored: Codable {
        var colors: [String] = []
        var gradients: [GradientSpec] = []
        var wallpapers: [String] = []
    }

    @Published private(set) var colors: [String] = []
    @Published private(set) var gradients: [GradientSpec] = []
    /// File paths of copied wallpaper images.
    @Published private(set) var wallpapers: [String] = []

    private var fileURL: URL { PresetStore.supportFolder.appendingPathComponent("background-library.json") }
    nonisolated static var wallpaperFolder: URL {
        let url = PresetStore.supportFolder.appendingPathComponent("Wallpapers", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private init() {
        guard let data = try? Data(contentsOf: fileURL),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        colors = stored.colors
        gradients = stored.gradients
        wallpapers = stored.wallpapers.filter { FileManager.default.fileExists(atPath: $0) }
    }

    private func save() {
        let stored = Stored(colors: colors, gradients: gradients, wallpapers: wallpapers)
        if let data = try? JSONEncoder().encode(stored) { try? data.write(to: fileURL, options: .atomic) }
    }

    func add(color hex: String) {
        guard !colors.contains(hex) else { return }
        colors.append(hex)
        save()
    }

    func remove(color hex: String) {
        colors.removeAll { $0 == hex }
        save()
    }

    func add(gradient: GradientSpec) {
        guard !gradients.contains(gradient), !GradientSpec.presets.contains(gradient) else { return }
        gradients.append(gradient)
        save()
    }

    func remove(gradient: GradientSpec) {
        gradients.removeAll { $0 == gradient }
        save()
    }

    /// Copies the image into the library and returns its new path.
    func addWallpaper(from url: URL) -> String? {
        let dest = Self.wallpaperFolder.appendingPathComponent("\(UUID().uuidString).\(url.pathExtension.lowercased())")
        do { try FileManager.default.copyItem(at: url, to: dest) } catch { return nil }
        wallpapers.append(dest.path)
        save()
        return dest.path
    }

    func remove(wallpaper path: String) {
        wallpapers.removeAll { $0 == path }
        try? FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
        save()
    }

    /// Paths the renderer may use as wallpapers besides the system ones.
    nonisolated static func isLibraryWallpaper(_ path: String) -> Bool {
        path.hasPrefix(wallpaperFolder.path + "/") && FileManager.default.fileExists(atPath: path)
    }
}

/// The "+" tile at the end of a thumbnail grid.
struct AddToLibraryTile: View {
    var height: CGFloat
    var help: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.6), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                .frame(height: height)
                .overlay(symbolImage("plus", size: 17).font(.body.weight(.semibold)).foregroundStyle(.secondary))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Thumbnail grid laid out as plain rows. A `LazyVGrid` inside the inspector's
/// `Form` measures its height lazily, so the whole panel jumped while a colour
/// was being picked or a swatch was added; fixed rows always have the same,
/// known height.
///
/// `columns` is the number at the panel's usual width; a wider panel fits more of about the same size.
/// Worked out from the panel's width, not measured: measuring inside the form is what made it jump.
struct SwatchGrid: View {
    var columns: Int
    var spacing: CGFloat = 6
    var cells: [AnyView]
    @Environment(\.inspectorWidth) private var inspectorWidth

    static func columns(_ usual: Int, spacing: CGFloat = 6, panel: Double) -> Int {
        /// The form's margins on both sides.
        let margins = 60.0
        /// They may get a tenth smaller, so a new column appears after a short drag.
        let cell = (PanelSize.inspectorDefault - margins + spacing) / Double(usual) * 0.9
        return max(usual, Int((panel - margins + spacing) / cell + 0.001))
    }

    var body: some View {
        let columns = Self.columns(columns, spacing: spacing, panel: inspectorWidth)
        let rows = (cells.count + columns - 1) / columns
        Grid(horizontalSpacing: spacing, verticalSpacing: spacing) {
            ForEach(0..<rows, id: \.self) { row in
                GridRow {
                    ForEach(0..<columns, id: \.self) { column in
                        let i = row * columns + column
                        if i < cells.count {
                            cells[i].frame(minWidth: 0, maxWidth: .infinity)
                        } else {
                            Color.clear.frame(minWidth: 0, maxWidth: .infinity, maxHeight: 1)
                        }
                    }
                }
            }
        }
    }
}
