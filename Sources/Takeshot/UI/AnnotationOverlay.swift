import SwiftUI
import UniformTypeIdentifiers

/// On the paused preview: click an annotation or a mask (blur, pixelate, spotlight) to select it,
/// drag it to move it, and drag the handles of the selected one to resize it (or to move an
/// arrow's ends).
struct AnnotationOverlay: View {
    @ObservedObject var model: EditorModel
    /// The annotation being dragged. The project is only published on release (see
    /// `EditorModel.setLiveEditing`), so the box is drawn from this meanwhile.
    @State private var draft: Annotation?
    @State private var origin: Annotation?
    @State private var draftMask: MaskRange?
    @State private var originMask: MaskRange?

    private enum Grip { case move, tip, tail, size }
    private static let space = "annotationOverlay"

    var body: some View {
        GeometryReader { geo in
            if !model.isPlaying, model.hoverTime == nil, !(model.project.annotations.isEmpty && model.project.masks.isEmpty) {
                let t = model.sourceTimeAtPlayhead
                let place = model.renderState.annotationSpace(at: t, canvas: model.previewCanvas)
                let k = geo.size.width / max(1, model.previewCanvas.width)
                ZStack(alignment: .topLeading) {
                    Color.clear.allowsHitTesting(false)
                    // Masks first: annotations are drawn above them.
                    ForEach(model.project.masks.filter { t >= $0.start - 0.001 && t <= $0.end + 0.001 }) { m in
                        maskItem(draftMask?.id == m.id ? draftMask! : m, place: place, k: k)
                    }
                    ForEach(model.project.annotations.filter { t >= $0.start - 0.001 && t <= $0.end + 0.001 }) { a in
                        item(draft?.id == a.id ? draft! : a, place: place, k: k)
                    }
                }
                .coordinateSpace(name: Self.space)
            }
        }
    }

    @ViewBuilder
    private func item(_ a: Annotation, place: AnnotationSpace, k: CGFloat) -> some View {
        let selected = model.selection == .annotation(a.id)
        let at = scaled(place.point(a.x, a.y, follows: a.followsRecording), k)
        if a.kind == .arrow {
            let tail = scaled(place.point(a.tailX, a.tailY, follows: a.followsRecording), k)
            let line = Path { p in p.move(to: tail); p.addLine(to: at) }
            let thick = max(18, AnnotationRenderer.arrowThickness(a, unit: place.unit) * place.scale(a) * k * 2.4)
            line.stroke(Color.white.opacity(0.001), lineWidth: thick)
                .contentShape(line.strokedPath(StrokeStyle(lineWidth: thick, lineCap: .round)))
                .gesture(drag(a, .move, place, k))
                .simultaneousGesture(TapGesture().onEnded { model.select(.annotation(a.id), extend: false) })
            if selected {
                handle(at: tail).gesture(drag(a, .tail, place, k))
                handle(at: at).gesture(drag(a, .tip, place, k))
            }
        } else if let size = AnnotationRenderer.shared.boxSize(a, folder: model.folder, space: place) {
            let s = place.scale(a) * k
            let w = max(12, size.width * s), h = max(12, size.height * s)
            Rectangle().fill(Color.white.opacity(0.001))
                .overlay(Rectangle().strokeBorder(Theme.accent, lineWidth: selected ? 1.5 : 0))
                .frame(width: w, height: h)
                .contentShape(Rectangle())
                .gesture(drag(a, .move, place, k))
                .simultaneousGesture(TapGesture().onEnded { model.select(.annotation(a.id), extend: false) })
                .offset(x: at.x - w / 2, y: at.y - h / 2)
            if selected {
                handle(at: CGPoint(x: at.x + w / 2, y: at.y + h / 2)).gesture(drag(a, .size, place, k))
            }
        }
    }

    private func scaled(_ p: CGPoint, _ k: CGFloat) -> CGPoint { CGPoint(x: p.x * k, y: p.y * k) }

    // MARK: Masks (rect in recording space, so they always move with the recording)

    private func maskFrame(_ m: MaskRange, _ place: AnnotationSpace, _ k: CGFloat) -> CGRect {
        let a = scaled(place.point(m.x, m.y, follows: true), k), b = scaled(place.point(m.x + m.w, m.y + m.h, follows: true), k)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    @ViewBuilder
    private func maskItem(_ m: MaskRange, place: AnnotationSpace, k: CGFloat) -> some View {
        let selected = model.selection == .mask(m.id)
        let f = maskFrame(m, place, k)
        let w = max(12, f.width), h = max(12, f.height)
        Rectangle().fill(Color.white.opacity(0.001))
            .overlay(Rectangle().strokeBorder(selected ? Theme.accent : Color.white.opacity(0.35),
                                              style: StrokeStyle(lineWidth: selected ? 1.5 : 1, dash: selected ? [] : [4, 3])))
            .frame(width: w, height: h)
            .contentShape(Rectangle())
            .gesture(maskDrag(m, nil, place, k))
            .simultaneousGesture(TapGesture().onEnded { model.select(.mask(m.id), extend: false) })
            .offset(x: f.minX, y: f.minY)
        if selected {
            ForEach(0..<4, id: \.self) { corner in
                handle(at: CGPoint(x: corner % 2 == 0 ? f.minX : f.maxX, y: corner < 2 ? f.minY : f.maxY))
                    .gesture(maskDrag(m, corner, place, k))
            }
        }
    }

    /// `corner` nil moves the whole mask; 0…3 (top-left, top-right, bottom-left, bottom-right)
    /// drags that corner while the opposite one stays.
    private func maskDrag(_ m: MaskRange, _ corner: Int?, _ place: AnnotationSpace, _ k: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.space))
            .onChanged { v in
                let start = originMask ?? m
                if originMask == nil {
                    originMask = start
                    model.select(.mask(m.id), extend: false)
                    model.setLiveEditing(true)
                }
                let a = place.point(start.x, start.y, follows: true), b = place.point(start.x + start.w, start.y + start.h, follows: true)
                let dx = v.translation.width / k, dy = v.translation.height / k
                var p0 = a, p1 = b
                switch corner {
                case nil: p0.x += dx; p0.y += dy; p1.x += dx; p1.y += dy
                case 0: p0.x += dx; p0.y += dy
                case 1: p1.x += dx; p0.y += dy
                case 2: p0.x += dx; p1.y += dy
                default: p1.x += dx; p1.y += dy
                }
                let q0 = place.position(of: p0, follows: true), q1 = place.position(of: p1, follows: true)
                var r = CGRect(x: min(q0.x, q1.x), y: min(q0.y, q1.y), width: abs(q1.x - q0.x), height: abs(q1.y - q0.y))
                if corner == nil { r.size = start.rect.size } // moving never resizes
                r.size.width = min(1, max(0.02, r.width)); r.size.height = min(1, max(0.02, r.height))
                r.origin.x = min(max(0, r.minX), 1 - r.width); r.origin.y = min(max(0, r.minY), 1 - r.height)
                var n = start
                n.rect = r
                draftMask = n
                model.updateMask(m.id, coalesce: "drag") { $0.rect = r }
            }
            .onEnded { _ in
                model.setLiveEditing(false)
                draftMask = nil
                originMask = nil
            }
    }

    private func handle(at p: CGPoint) -> some View {
        Circle().fill(Color.white)
            .overlay(Circle().stroke(Theme.accent, lineWidth: 2))
            .frame(width: 12, height: 12)
            .frame(width: 24, height: 24)
            .contentShape(Circle())
            .offset(x: p.x - 12, y: p.y - 12)
    }

    private func drag(_ a: Annotation, _ grip: Grip, _ place: AnnotationSpace, _ k: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.space))
            .onChanged { v in
                let start = origin ?? a
                if origin == nil {
                    origin = start
                    model.select(.annotation(a.id), extend: false)
                    model.setLiveEditing(true)
                }
                var n = start
                func moved(_ x: Double, _ y: Double) -> CGPoint {
                    let p = place.point(x, y, follows: start.followsRecording)
                    // Never completely out of reach.
                    let q = CGPoint(x: min(max(p.x + v.translation.width / k, 0), place.canvas.width),
                                    y: min(max(p.y + v.translation.height / k, 0), place.canvas.height))
                    return place.position(of: q, follows: start.followsRecording)
                }
                switch grip {
                case .tip: let p = moved(n.x, n.y); n.x = p.x; n.y = p.y
                case .tail: let p = moved(n.tailX, n.tailY); n.tailX = p.x; n.tailY = p.y
                case .move:
                    let p = moved(n.x, n.y)
                    n.tailX += p.x - n.x; n.tailY += p.y - n.y
                    n.x = p.x; n.y = p.y
                case .size:
                    let c = scaled(place.point(n.x, n.y, follows: n.followsRecording), k)
                    let before = hypot(v.startLocation.x - c.x, v.startLocation.y - c.y), now = hypot(v.location.x - c.x, v.location.y - c.y)
                    let f = Double(now / max(6, before))
                    n.size = min(max(start.size * f, 0.3), 6)
                    n.imageWidth = min(max(start.imageWidth * f, 0.03), 1.5)
                }
                draft = n
                model.updateAnnotation(a.id, coalesce: "drag") { $0 = n }
            }
            .onEnded { _ in
                model.setLiveEditing(false)
                draft = nil
                origin = nil
            }
    }
}

extension EditorModel {
    /// Asks for a picture and adds it at the playhead, or swaps the file of an existing one.
    func chooseAnnotationImage(replacing id: UUID? = nil) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .gif, .heic, .webP, .tiff]
        panel.prompt = "Add"
        if panel.runModal() == .OK, let url = panel.url { addImage(from: url, replacing: id) }
    }
}

/// The selected annotation's settings.
struct AnnotationInspector: View {
    @ObservedObject var model: EditorModel
    let annotation: Annotation

    private func binding<T>(_ path: WritableKeyPath<Annotation, T>, coalesce: String? = nil) -> Binding<T> {
        Binding(get: { annotation[keyPath: path] }, set: { v in
            model.showAnnotationInPreview(annotation.id)
            model.updateAnnotation(annotation.id, coalesce: coalesce) { $0[keyPath: path] = v }
        })
    }

    var body: some View {
        switch annotation.kind {
        case .text:
            TextField("Text", text: binding(\.text, coalesce: "text"), axis: .vertical).lineLimit(1...6)
            LabeledSlider(label: "Size", value: binding(\.size, coalesce: "size"), range: 0.3...6, format: "%.1fx")
            Picker("Background", selection: Binding(get: { annotation.background }, set: { v in
                model.updateAnnotation(annotation.id) { a in
                    a.background = v
                    // White text on a white background can't be read, nor black on dark.
                    if v == .light, a.colorHex == "FFFFFF" { a.colorHex = "111111" }
                    if v != .light, a.colorHex == "111111" { a.colorHex = "FFFFFF" }
                }
            })) {
                ForEach(AnnotationBackground.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        case .arrow:
            LabeledSlider(label: "Width", value: binding(\.size, coalesce: "size"), range: 0.3...4, format: "%.1fx")
            Button("Flip direction") {
                model.updateAnnotation(annotation.id) { a in
                    swap(&a.x, &a.tailX)
                    swap(&a.y, &a.tailY)
                }
            }
        case .image:
            LabeledContent("Picture") {
                HStack {
                    Text(annotation.label).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Button("Replace…") { model.chooseAnnotationImage(replacing: annotation.id) }
                }
            }
            LabeledSlider(label: "Size", value: Binding(
                get: { annotation.imageWidth * 100 },
                set: { v in
                    model.showAnnotationInPreview(annotation.id)
                    model.updateAnnotation(annotation.id, coalesce: "size") { $0.imageWidth = v / 100 }
                }), range: 3...150, format: "%.0f", suffix: "%")
        }
        if annotation.kind != .image {
            ColorPicker("Color", selection: Binding(
                get: { Color(hex: annotation.colorHex) },
                set: { c in model.updateAnnotation(annotation.id, coalesce: "color") { $0.colorHex = c.toHex() } }), supportsOpacity: false)
        }
        Picker("Animation", selection: Binding(get: { annotation.animation }, set: { v in model.updateAnnotation(annotation.id) { $0.animation = v } })) {
            ForEach(AnnotationAnimation.choices(for: annotation.kind), id: \.self) { Text($0.label(for: annotation.kind)).tag($0) }
        }
        Toggle("Move with the recording", isOn: Binding(get: { annotation.followsRecording }, set: { model.setAnnotation(annotation.id, followsRecording: $0) }))
            .help("On: stays on the same spot of the recording when it zooms. Off: stays in the same place of the video.")
        Text(annotation.kind == .arrow ? "Drag the arrow or its ends on the preview." : "Drag it on the preview to move it, or its corner to resize it.")
            .font(.caption).foregroundStyle(.secondary)
        HStack {
            Button("Duplicate") { model.duplicateAnnotation(annotation.id) }
            Button("Bring to front") { model.bringAnnotationToFront(annotation.id) }
                .disabled(model.project.annotations.last?.id == annotation.id)
            Button("Delete", role: .destructive) { model.deleteAnnotation(annotation.id) }
        }
    }
}
