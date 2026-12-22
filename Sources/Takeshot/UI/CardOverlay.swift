import SwiftUI

/// On the paused preview, while the playhead is on the intro or outro card: drag the logo, title
/// or subtitle to move it, and drag the corner handle of the chosen one to resize it. The
/// positions are shared by both cards and saved in the style (and in brand kits).
struct CardOverlay: View {
    @ObservedObject var model: EditorModel
    /// Placements while dragging; the project is published on release (`setLiveEditing`).
    @State private var draft: [TitleCardPart: CardPlacement] = [:]
    @State private var origin: [TitleCardPart: CardPlacement]?
    @State private var chosen: TitleCardPart?

    private static let space = "cardOverlay"

    private var visibleCard: TitleCardKind? {
        let style = model.project.style
        // The frame on show: the hovered one while the mouse is over the timeline (e.g. right
        // after clicking the card's block there), else the playhead's.
        let t = model.hoverTime ?? model.playhead
        return TitleCardKind.allCases.first { kind in
            guard let r = style.cardRange(kind, total: model.duration) else { return false }
            return t >= r.start && t <= r.end
        }
    }

    var body: some View {
        GeometryReader { geo in
            if !model.isPlaying, let kind = visibleCard {
                let canvas = model.previewCanvas
                let k = geo.size.width / max(1, canvas.width)
                let layout = layout(kind, canvas: canvas)
                ZStack(alignment: .topLeading) {
                    Color.clear.allowsHitTesting(false)
                    ForEach(TitleCardPart.allCases, id: \.self) { part in
                        if let r = layout.rect(part) {
                            box(part, kind: kind, rect: scaled(r, k), layout: layout, canvas: canvas, k: k)
                        }
                    }
                }
                .coordinateSpace(name: Self.space)
            }
        }
    }

    private func layout(_ kind: TitleCardKind, canvas: CGSize) -> RenderAssets.TitleCardLayout {
        var style = model.project.style
        for (part, p) in draft { style.setCardPlacement(part, p) }
        return RenderAssets.titleCardLayout(size: canvas, title: style.cardTitle(kind), subtitle: style.cardSubtitle(kind),
                                            style: style, logo: FrameRenderer.shared.cardLogo(style))
    }

    private func scaled(_ r: CGRect, _ k: CGFloat) -> CGRect { CGRect(x: r.minX * k, y: r.minY * k, width: r.width * k, height: r.height * k) }

    @ViewBuilder
    private func box(_ part: TitleCardPart, kind: TitleCardKind, rect: CGRect, layout: RenderAssets.TitleCardLayout, canvas: CGSize, k: CGFloat) -> some View {
        let selected = chosen == part && model.selection == .card(kind)
        let w = max(14, rect.width), h = max(14, rect.height)
        Rectangle().fill(Color.white.opacity(0.001))
            .overlay(Rectangle().strokeBorder(selected ? Theme.accent : Color.white.opacity(0.45),
                                              style: StrokeStyle(lineWidth: selected ? 1.5 : 1, dash: selected ? [] : [4, 3])))
            .frame(width: w, height: h)
            .contentShape(Rectangle())
            .gesture(drag(part, kind: kind, resize: false, layout: layout, canvas: canvas, k: k, center: CGPoint(x: rect.midX, y: rect.midY)))
            .simultaneousGesture(TapGesture().onEnded { choose(part, kind) })
            .help(part == .logo ? "Logo: drag to move" : part == .title ? "Title: drag to move" : "Subtitle: drag to move")
            .offset(x: rect.midX - w / 2, y: rect.midY - h / 2)
        if selected {
            Circle().fill(Color.white)
                .overlay(Circle().stroke(Theme.accent, lineWidth: 2))
                .frame(width: 12, height: 12)
                .frame(width: 24, height: 24)
                .contentShape(Circle())
                .gesture(drag(part, kind: kind, resize: true, layout: layout, canvas: canvas, k: k, center: CGPoint(x: rect.midX, y: rect.midY)))
                .offset(x: rect.midX + w / 2 - 12, y: rect.midY + h / 2 - 12)
                .help("Drag to resize")
        }
    }

    private func choose(_ part: TitleCardPart, _ kind: TitleCardKind) {
        chosen = part
        if model.selection != .card(kind) { model.select(.card(kind), extend: false) }
    }

    /// Every part's placement as it is drawn now. The first drag pins all of them, so moving one
    /// part doesn't re-centre the others (unplaced parts are stacked together in the middle).
    private func pinned(_ layout: RenderAssets.TitleCardLayout, canvas: CGSize) -> [TitleCardPart: CardPlacement] {
        var result: [TitleCardPart: CardPlacement] = [:]
        let style = model.project.style
        for part in TitleCardPart.allCases {
            if let p = draft[part] ?? style.cardPlacement(part) { result[part] = p; continue }
            guard let r = layout.rect(part) else { continue }
            result[part] = CardPlacement(x: Double(r.midX / max(1, canvas.width)), y: Double(r.midY / max(1, canvas.height)), scale: 1)
        }
        return result
    }

    private func drag(_ part: TitleCardPart, kind: TitleCardKind, resize: Bool, layout: RenderAssets.TitleCardLayout,
                      canvas: CGSize, k: CGFloat, center: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.space))
            .onChanged { v in
                if origin == nil {
                    origin = pinned(layout, canvas: canvas)
                    choose(part, kind)
                    model.setLiveEditing(true)
                }
                guard var all = origin, let start = all[part] else { return }
                var p = start
                if resize {
                    let before = hypot(v.startLocation.x - center.x, v.startLocation.y - center.y)
                    let now = hypot(v.location.x - center.x, v.location.y - center.y)
                    p.scale = min(max(start.scale * Double(now / max(6, before)), 0.2), 5)
                } else {
                    p.x = min(max(start.x + Double(v.translation.width / k / max(1, canvas.width)), 0), 1)
                    p.y = min(max(start.y + Double(v.translation.height / k / max(1, canvas.height)), 0), 1)
                }
                all[part] = p
                draft = all
                let placements = all
                model.updateStyle("card-drag") { s in for (part, p) in placements { s.setCardPlacement(part, p) } }
            }
            .onEnded { _ in
                model.setLiveEditing(false)
                draft = [:]
                origin = nil
            }
    }
}
