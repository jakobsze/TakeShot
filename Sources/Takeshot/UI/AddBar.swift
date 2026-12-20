import SwiftUI

/// What can be added at the playhead, as one vertical bar of icons left of the preview, drawn like
/// the inspector's tab bar.
struct AddBar: View {
    @ObservedObject var model: EditorModel
    @State private var hovered: String?

    private struct Item: Identifiable {
        let id: String
        let symbol: String
        let action: () -> Void
    }

    private var groups: [[Item]] {
        var g: [[Item]] = [
            [Item(id: "Text", symbol: "textformat") { model.addText() },
             Item(id: "Arrow", symbol: "arrow.up.right") { model.addArrow() },
             Item(id: "Image…", symbol: "photo") { model.chooseAnnotationImage() },
             Item(id: "Caption", symbol: "captions.bubble") { model.addCaption() }],
            [Item(id: "Blur", symbol: "drop.halffull") { model.addMask(kind: .blur) },
             Item(id: "Pixelate", symbol: "square.grid.3x3") { model.addMask(kind: .pixelate) },
             Item(id: "Spotlight", symbol: "light.max") { model.addMask(kind: .highlight) }],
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
                    Rectangle().fill(Color.white.opacity(0.1)).frame(width: 18, height: 1).padding(.vertical, 4)
                }
                ForEach(group) { item in
                    Button(action: item.action) {
                        symbolImage(item.symbol, size: 16)
                            .foregroundStyle(Color.white.opacity(hovered == item.id ? 1 : 0.88))
                            .frame(width: 28, height: 28)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(hovered == item.id ? 0.08 : 0)))
                            .frame(width: 36, height: 34)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        if inside { hovered = item.id } else if hovered == item.id { hovered = nil }
                    }
                    .tip("Add \(item.id.lowercased().replacingOccurrences(of: "…", with: "")) at the playhead", beside: true)
                    .accessibilityLabel("Add \(item.id)")
                }
            }
        }
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(white: 0.07)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Add")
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
            ZStack(alignment: .topLeading) {
                PreviewArea(model: model)
                    .padding(pad)
                AddBar(model: model)
                    .background(GeometryReader { g in Color.clear.preference(key: AddBarSize.self, value: g.size) })
                    .shadow(color: .black.opacity(overVideo ? 0.45 : 0), radius: 10, y: 3)
                    .offset(x: x, y: max(pad, (geo.size.height - barSize.height) / 2))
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
