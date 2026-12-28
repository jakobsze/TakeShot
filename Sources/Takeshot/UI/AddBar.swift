import SwiftUI

/// What can be added at the playhead, as one vertical bar of icons left of the preview, drawn like
/// the inspector's tab bar.
struct AddBar: View {
    @ObservedObject var model: EditorModel
    /// 2 when a single column would be taller than the room beside the video.
    var columns: Int = 1
    @State private var hovered: String?

    static let itemHeight: CGFloat = 31
    static let separatorHeight: CGFloat = 9

    /// The bar's height for a number of columns.
    static func height(model: EditorModel, columns: Int) -> CGFloat {
        let groups = AddBar(model: model).groups
        let rows = groups.reduce(0) { $0 + ($1.count + columns - 1) / columns }
        return CGFloat(rows) * itemHeight + CGFloat(max(0, groups.count - 1)) * separatorHeight + 4
    }

    fileprivate struct Item: Identifiable {
        let id: String
        let symbol: String
        /// Instead of "Add … at the playhead".
        var tip: String?
        let action: () -> Void
    }

    fileprivate var groups: [[Item]] {
        var g: [[Item]] = [
            [Item(id: "Text", symbol: "textformat") { model.addText() },
             Item(id: "Arrow", symbol: "arrow.up.right") { model.addArrow() },
             Item(id: "Image…", symbol: "photo") { model.chooseAnnotationImage() },
             Item(id: "Caption", symbol: "captions.bubble") { model.addCaption() }],
            [Item(id: "Blur", symbol: "drop.halffull") { model.addMask(kind: .blur) },
             Item(id: "Pixelate", symbol: "square.grid.3x3") { model.addMask(kind: .pixelate) },
             Item(id: "Solid cover", symbol: "square.fill") { model.addMask(kind: .solid) },
             Item(id: "Spotlight", symbol: "light.max") { model.addMask(kind: .highlight) },
             Item(id: "Find private details", symbol: "eye.slash", tip: "Find private details and cover them") { model.showPrivateDetails = true }],
        ]
        if model.project.hasCameraVideo {
            g.append([Item(id: "Layout: camera only", symbol: "person.crop.square") { model.addLayout(kind: .cameraOnly) },
                      Item(id: "Layout: screen only", symbol: "display") { model.addLayout(kind: .screenOnly) },
                      Item(id: "Layout: side by side", symbol: "rectangle.split.2x1") { model.addLayout(kind: .sideBySide) }])
        }
        return g
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                if index > 0 {
                    Rectangle().fill(Color.white.opacity(0.1)).frame(width: 18 * CGFloat(columns), height: 1).padding(.vertical, 4)
                }
                ForEach(Array(stride(from: 0, to: group.count, by: columns)), id: \.self) { row in
                    HStack(spacing: 0) {
                        ForEach(group[row..<min(group.count, row + columns)]) { item in button(item) }
                        // Keeps a short last row aligned to the left column.
                        if group.count - row < columns { Color.clear.frame(width: 36, height: Self.itemHeight) }
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(white: 0.07)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Add")
    }

    private func button(_ item: Item) -> some View {
                    Button(action: item.action) {
                        symbolImage(item.symbol, size: 16)
                            .foregroundStyle(Color.white.opacity(hovered == item.id ? 1 : 0.88))
                            .frame(width: 28, height: 28)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(hovered == item.id ? 0.08 : 0)))
                            .frame(width: 36, height: Self.itemHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        if inside { hovered = item.id } else if hovered == item.id { hovered = nil }
                    }
                    .tip(item.tip ?? "Add \(item.id.lowercased().replacingOccurrences(of: "…", with: "")) at the playhead", beside: true)
                    .accessibilityLabel(item.tip ?? "Add \(item.id)")
    }
}

/// The preview with the Add bar pinned to the window's left edge, as a layer above the video: the
/// video keeps its full size and the bar covers its left side when the window is narrow.
struct PreviewWithAddBar: View {
    @ObservedObject var model: EditorModel
    @State private var barSize = CGSize(width: 38, height: 280)

    var body: some View {
        GeometryReader { geo in
            let pad: CGFloat = 14
            let room = CGSize(width: max(1, geo.size.width - 2 * pad), height: max(1, geo.size.height - 2 * pad))
            let aspect = model.previewCanvas.width / max(1, model.previewCanvas.height)
            let videoWidth = room.width / room.height > aspect ? room.height * aspect : room.width
            let videoLeft = pad + (room.width - videoWidth) / 2
            let x: CGFloat = 12
            // A shadow only when it lies over the video.
            let overVideo = x + barSize.width > videoLeft
            // The bar stays above the playback controls under the video; two columns when one
            // would not fit.
            let controls: CGFloat = 52
            let room2 = geo.size.height - 2 * pad - controls
            let columns = AddBar.height(model: model, columns: 1) > room2 ? 2 : 1
            ZStack(alignment: .topLeading) {
                PreviewArea(model: model)
                    .padding(pad)
                AddBar(model: model, columns: columns)
                    .background(GeometryReader { g in Color.clear.preference(key: AddBarSize.self, value: g.size) })
                    .shadow(color: .black.opacity(overVideo ? 0.45 : 0), radius: 10, y: 3)
                    .offset(x: x, y: max(pad, (geo.size.height - controls - barSize.height) / 2))
                    .zIndex(1)
            }
        }
        .onPreferenceChange(AddBarSize.self) { barSize = $0 }
    }
}

private struct AddBarSize: PreferenceKey {
    static var defaultValue = CGSize(width: 38, height: 280)
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}
