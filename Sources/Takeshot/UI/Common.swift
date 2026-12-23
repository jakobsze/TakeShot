import SwiftUI
import AppKit
import AVFoundation

struct LabeledSlider: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var format: String = "%.2f"
    var suffix: String = ""
    @Environment(\.sliderEditing) private var sliderEditing
    /// The knob's value while dragging; the model doesn't republish until
    /// release (see `EditorModel.setLiveEditing`), so it can't drive the knob.
    @State private var dragValue: Double?

    var body: some View {
        if Theme.isGraphite {
            TrackSlider(label: label, value: dragValue ?? value, range: range,
                        onChange: { dragValue = $0; value = $0; if !isDragging { DispatchQueue.main.async { dragValue = nil } } },
                        onEditing: edit) {
                field.padding(.horizontal, 4)
            }
        } else {
            row
        }
    }

    @State private var isDragging = false

    private func edit(_ editing: Bool) {
        isDragging = editing
        sliderEditing(editing)
        // After the editor has applied the value (also deferred), so
        // the knob doesn't flash back to the old value.
        if !editing { DispatchQueue.main.async { dragValue = nil } }
    }

    private var field: some View {
        ValueField(label: label, value: Binding(get: { dragValue ?? value }, set: { value = $0 }),
                   range: range, format: format, suffix: suffix)
            .fixedSize()
    }

    private var row: some View {
        LabeledContent(label) {
            HStack(spacing: 8) {
                // The slider only ever takes the row's width: on newer macOS its
                // knob grows into a larger glass lens while dragged, and if that
                // could widen the row, the whole inspector form re-laid out wider
                // for a frame (the panel flickered during drags).
                Slider(value: Binding(get: { dragValue ?? value }, set: { dragValue = $0; value = $0 }), in: range,
                       onEditingChanged: edit)
                    .labelsHidden()
                    .accessibilityLabel(label)
                    .frame(minWidth: 60, maxWidth: .infinity)
                field
            }
            .frame(minWidth: 150, maxWidth: .infinity)
        }
    }
}

/// The field's own box, except inside a `TrackSlider`, which draws one around everything.
private struct ValueFieldBox: ViewModifier {
    func body(content: Content) -> some View {
        if Theme.isGraphite { content.textFieldStyle(.plain) } else { content.textFieldStyle(.roundedBorder) }
    }
}

/// Runs an action after a pause; scheduling again replaces the one still waiting.
final class PendingCommit {
    private var work: DispatchWorkItem?
    /// Set by the owner when its own action causes the next change.
    var justApplied = false
    func schedule(after seconds: Double, _ action: @escaping () -> Void) {
        work?.cancel()
        let item = DispatchWorkItem(block: action)
        work = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }
    func cancel() { work?.cancel(); work = nil }
}

/// The number next to a slider, editable by typing. Shows the formatted value
/// ("1.0x", "45°") until clicked. A typed number is applied after a short pause, on Return or
/// on clicking away, limited to the slider's range. Escape restores the value from before typing.
struct ValueField: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: String
    let suffix: String

    @State private var text = ""
    @FocusState private var focused: Bool
    /// The value when typing began, for Escape.
    @State private var original: Double?
    /// Goes up when a number is applied, to show the value as the editor kept it.
    @State private var applied = 0
    @State private var pending = PendingCommit()

    private struct Shown: Equatable { let value: Double, applied: Int }

    private func string(_ v: Double) -> String { String(format: format, v) + suffix }
    private var formatted: String { string(value) }

    var body: some View {
        TextField(label, text: $text)
            .labelsHidden()
            .modifier(ValueFieldBox())
            .font(.caption.monospacedDigit())
            .multilineTextAlignment(Theme.isGraphite ? .center : .trailing)
            .frame(width: 58)
            .focused($focused)
            .onAppear { text = formatted }
            // The new number comes with the change: this closure can still hold the binding from
            // before it, whose `value` is the old one. While typing, only a change from elsewhere
            // (undo) replaces the text, or leaving the field would put the undone number back.
            .onChange(of: Shown(value: value, applied: applied)) { new in
                if !focused { text = string(new.value) }
            }
            .onChange(of: value) { v in
                if focused, !pending.justApplied { text = string(v) }
                pending.justApplied = false
            }
            .onChange(of: focused) { isFocused in
                if isFocused { original = value } else { commit() }
            }
            // The preview follows a typed number after a short pause, before Return. Numbers outside
            // the range wait ("1" on the way to "1.2").
            .onChange(of: text) { typed in
                pending.cancel()
                guard focused, typed != formatted, let n = Self.number(in: typed), range.contains(n) else { return }
                pending.schedule(after: 0.4) { pending.justApplied = true; value = n }
            }
            // Leave the field after Return so editor shortcuts (Space, arrows) work again.
            .onSubmit { commit(); focused = false }
            .onExitCommand {
                pending.cancel()
                let v = original ?? value
                if v != value { value = v }
                text = string(v)
                focused = false
            }
            // ↑/↓ step the value and apply it at once (⇧ ×10). Quick presses share one
            // undo step: the editor coalesces changes to the same setting within a second.
            .arrowKeySteps(active: focused) { direction, flags in step(direction, flags) }
            .accessibilityLabel("\(label) value")
            .help("Type a value between \(string(range.lowerBound)) and \(string(range.upperBound)). ↑/↓ change it (⇧ ×10).")
    }

    /// One arrow-key step: the smallest change the field shows ("%.1f" → 0.1; ⇧ ten of them),
    /// never past the range. (No smaller ⌥ step: the field couldn't show it.)
    private func step(_ direction: Int, _ flags: NSEvent.ModifierFlags) {
        let unit = Self.stepSize(for: format)
        let size = flags.contains(.shift) ? unit * 10 : unit
        // Start from what is typed if it is a number, so ↑ after typing "2" gives 2.1, not value + 0.1.
        let base = Self.number(in: text) ?? value
        // Rounded to what the field shows, so 0.07 + 0.1 is 0.17 (not snapped to 0.2) and
        // floating-point dust never piles up.
        let stepped = ((base + Double(direction) * size) / unit).rounded() * unit
        let clamped = min(max(stepped, range.lowerBound), range.upperBound)
        if clamped != value { value = clamped }
        text = string(clamped)
    }

    /// 10^-decimals of a printf format such as "%.2f" or "%.1fx"; 1 for "%.0f" or no decimals.
    static func stepSize(for format: String) -> Double {
        guard let match = format.range(of: #"%\.(\d)f"#, options: .regularExpression),
              let digits = Int(format[match].dropFirst(2).dropLast()) else { return 1 }
        return pow(10, -Double(digits))
    }

    /// Applies what is typed. It runs twice on Return (submit, then losing focus), and right after
    /// setting it `value` can still read the old number (the zoom's binding holds a copy), so the text
    /// must come from the typed number: showing `value` here made the second run put the old one back.
    private func commit() {
        pending.cancel()
        guard text != formatted else { return }
        guard let typed = Self.number(in: text) else { text = formatted; return }
        let clamped = min(max(typed, range.lowerBound), range.upperBound)
        text = string(clamped)
        if clamped != value { value = clamped }
        applied += 1
    }

    /// The first number in the text, accepting "1,5" as well as "1.5" and
    /// ignoring units such as "x", "%", "°" or "s".
    static func number(in text: String) -> Double? {
        let cleaned = text.replacingOccurrences(of: ",", with: ".")
        guard let match = cleaned.range(of: #"-?(\d+(\.\d*)?|\.\d+)"#, options: .regularExpression) else { return nil }
        return Double(cleaned[match])
    }
}

/// While `active` (its text field has the typing cursor), ↑ and ↓ in this window call `onStep`
/// with +1 / -1 and the modifier keys held, instead of moving the text cursor. ⌘ and ⌃ arrows
/// are left alone.
struct ArrowKeyStepper: NSViewRepresentable {
    let active: Bool
    let onStep: (Int, NSEvent.ModifierFlags) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.view = view
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak coordinator] event in
            guard let coordinator, coordinator.active,
                  event.keyCode == 126 || event.keyCode == 125,
                  let window = coordinator.view?.window, event.window === window,
                  event.modifierFlags.intersection([.command, .control]).isEmpty else { return event }
            coordinator.onStep(event.keyCode == 126 ? 1 : -1, event.modifierFlags)
            return nil
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.active = active
        context.coordinator.onStep = onStep
    }

    func makeCoordinator() -> Coordinator { Coordinator(active: active, onStep: onStep) }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    final class Coordinator {
        var active: Bool
        var onStep: (Int, NSEvent.ModifierFlags) -> Void
        weak var view: NSView?
        var monitor: Any?
        init(active: Bool, onStep: @escaping (Int, NSEvent.ModifierFlags) -> Void) {
            self.active = active
            self.onStep = onStep
        }
    }
}

extension View {
    /// ↑/↓ step a number field while it is being edited; see `ArrowKeyStepper`.
    func arrowKeySteps(active: Bool, _ onStep: @escaping (Int, NSEvent.ModifierFlags) -> Void) -> some View {
        background(ArrowKeyStepper(active: active, onStep: onStep))
    }
}

extension Color {
    init(hex: String) {
        self.init(cgColor: CGColor.fromHex(hex))
    }

    func toHex() -> String {
        guard let c = NSColor(self).usingColorSpace(.sRGB) else { return "1E1E1E" }
        return String(format: "%02X%02X%02X", Int(round(c.redComponent * 255)), Int(round(c.greenComponent * 255)), Int(round(c.blueComponent * 255)))
    }
}

/// A Binding into a StyleConfig field on the editor model, with undo
/// coalescing keyed by the field's key path.
@MainActor
func styleBinding<T>(_ model: EditorModel, _ keyPath: WritableKeyPath<StyleConfig, T>) -> Binding<T> {
    Binding(
        get: { model.project.style[keyPath: keyPath] },
        set: { value in model.updateStyle("\(keyPath)") { $0[keyPath: keyPath] = value } }
    )
}

@MainActor
func styleColorBinding(_ model: EditorModel, _ keyPath: WritableKeyPath<StyleConfig, String>) -> Binding<Color> {
    Binding(
        get: { Color(hex: model.project.style[keyPath: keyPath]) },
        set: { value in model.updateStyle("\(keyPath)") { $0[keyPath: keyPath] = value.toHex() } }
    )
}

func formatTime(_ t: Double, tenths: Bool = true) -> String {
    let total = max(0, t)
    let m = Int(total) / 60
    let s = Int(total) % 60
    if tenths {
        return String(format: "%d:%02d.%d", m, s, Int((total - floor(total)) * 10))
    }
    return String(format: "%d:%02d", m, s)
}

/// Grabs single frames from a recording for inspector thumbnails (crop,
/// mask and zoom-point pickers).
actor FrameGrabber {
    private let generator: AVAssetImageGenerator

    init(url: URL) {
        let asset = AVURLAsset(url: url)
        generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 10)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
    }

    func frame(at seconds: Double) async -> CGImage? {
        try? await generator.image(at: CMTime(seconds: max(0, seconds), preferredTimescale: 600)).image
    }
}

/// Shows a recording frame with an editable normalized rect (crop, masks).
/// Drag inside to move; drag any of the 4 corners or 4 edges to resize that side.
/// While resizing, ⇧ keeps the shape (corners) and ⌥ resizes both sides evenly from the centre.
struct RectEditorView: View {
    let image: CGImage?
    let aspect: CGFloat
    @Binding var rect: CGRect
    var tint: Color = Theme.accent
    var dimOutside = true
    /// Off for the crop: while dragging, the box is drawn from a local draft and the binding is set
    /// once, on release (one undo step); the main preview follows `onDraft`.
    var commitWhileDragging = true
    /// Keep the rect's current shape on every drag (corners and edges), as if ⇧ were held.
    var lockAspect = false
    /// With `commitWhileDragging` off: called with the in-progress rect on every drag step, and
    /// nil on release, so numbers next to the editor (the crop's X/Y/W/H) can follow the drag live.
    var onDraft: ((CGRect?) -> Void)? = nil

    @State private var dragStart: CGRect?
    @State private var draft: CGRect?
    /// What is drawn: the draft while dragging, otherwise the bound rect.
    private var shown: CGRect { draft ?? rect }

    private func update(_ n: CGRect) {
        if commitWhileDragging { rect = n } else { draft = n; onDraft?(n) }
    }

    private func endDrag() {
        if let d = draft { rect = d }
        draft = nil
        dragStart = nil
        onDraft?(nil)
    }

    /// Drags are measured in the editor's own space. The box and handles move while they are
    /// dragged, so measured in their own space every step would only count half the pointer's
    /// movement.
    private static let space = "rectEditor"

    /// Which sides a handle moves.
    struct Edges: OptionSet, Hashable {
        let rawValue: Int
        static let left = Edges(rawValue: 1), right = Edges(rawValue: 2), top = Edges(rawValue: 4), bottom = Edges(rawValue: 8)
    }

    private static let handles: [Edges] = [
        [.left, .top], [.top], [.right, .top], [.right],
        [.right, .bottom], [.bottom], [.left, .bottom], [.left],
    ]

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let r = CGRect(x: shown.minX * size.width, y: shown.minY * size.height, width: shown.width * size.width, height: shown.height * size.height)
            ZStack(alignment: .topLeading) {
                if let image {
                    Image(decorative: image, scale: 1).resizable()
                } else {
                    Rectangle().fill(Color.black.opacity(0.6))
                }
                if dimOutside {
                    Path { p in
                        p.addRect(CGRect(origin: .zero, size: size))
                        p.addRect(r)
                    }
                    .fill(Color.black.opacity(0.5), style: FillStyle(eoFill: true))
                }
                Rectangle()
                    .strokeBorder(tint, lineWidth: 2)
                    .background(tint.opacity(dimOutside ? 0 : 0.25))
                    .frame(width: max(4, r.width), height: max(4, r.height))
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space)).onChanged { v in
                        let start = dragStart ?? rect
                        dragStart = start
                        var n = start
                        n.origin.x = min(max(0, start.minX + v.translation.width / size.width), 1 - start.width)
                        n.origin.y = min(max(0, start.minY + v.translation.height / size.height), 1 - start.height)
                        update(n)
                    }.onEnded { _ in endDrag() })
                    .offset(x: r.minX, y: r.minY)
                ForEach(Self.handles, id: \.rawValue) { edges in
                    handle(edges, in: r, size: size)
                }
            }
            .coordinateSpace(name: Self.space)
        }
        .aspectRatio(aspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func handle(_ edges: Edges, in r: CGRect, size: CGSize) -> some View {
        let corner = (edges.contains(.left) || edges.contains(.right)) && (edges.contains(.top) || edges.contains(.bottom))
        let cx = edges.contains(.left) ? r.minX : (edges.contains(.right) ? r.maxX : r.midX)
        let cy = edges.contains(.top) ? r.minY : (edges.contains(.bottom) ? r.maxY : r.midY)
        let vertical = edges == .left || edges == .right
        let hit: CGFloat = 22
        return ZStack {
            Color.white.opacity(0.001)
            if corner {
                Circle().fill(Color.white).overlay(Circle().stroke(tint, lineWidth: 2)).frame(width: 12, height: 12)
            } else {
                Capsule().fill(Color.white).overlay(Capsule().stroke(tint, lineWidth: 1.5))
                    .frame(width: vertical ? 5 : 18, height: vertical ? 18 : 5)
            }
        }
        .frame(width: hit, height: hit)
        .contentShape(Rectangle())
        .onHover { inside in
            let cursor: NSCursor = vertical ? .resizeLeftRight : (edges == .top || edges == .bottom ? .resizeUpDown : .crosshair)
            if inside { cursor.push() } else { NSCursor.pop() }
        }
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.space)).onChanged { v in
            let start = dragStart ?? rect
            dragStart = start
            let flags = NSEvent.modifierFlags
            update(Self.resize(start, edges: edges,
                               dx: v.translation.width / max(1, size.width),
                               dy: v.translation.height / max(1, size.height),
                               keepAspect: lockAspect || (corner && flags.contains(.shift)),
                               fromCenter: flags.contains(.option)))
        }.onEnded { _ in endDrag() })
        .offset(x: cx - hit / 2, y: cy - hit / 2)
    }

    /// The rect after dragging `edges` by (dx, dy), in normalized 0…1 units; stays inside the
    /// frame and at least 3% on each side.
    static func resize(_ start: CGRect, edges: Edges, dx: CGFloat, dy: CGFloat, keepAspect: Bool, fromCenter: Bool) -> CGRect {
        let minSize: CGFloat = 0.03
        var x0 = start.minX, x1 = start.maxX, y0 = start.minY, y1 = start.maxY
        if edges.contains(.left) { x0 += dx; if fromCenter { x1 -= dx } }
        if edges.contains(.right) { x1 += dx; if fromCenter { x0 -= dx } }
        if edges.contains(.top) { y0 += dy; if fromCenter { y1 -= dy } }
        if edges.contains(.bottom) { y1 += dy; if fromCenter { y0 -= dy } }

        if keepAspect, start.width > 0, start.height > 0 {
            // Keep the shape. Corners scale by the larger change; an edge scales by its own
            // change. Each axis grows away from its anchor: the opposite side for a dragged
            // side, or the centre (⌥, or the axis an edge drag doesn't touch).
            let dragX = edges.contains(.left) || edges.contains(.right)
            let dragY = edges.contains(.top) || edges.contains(.bottom)
            let sx = (x1 - x0) / start.width, sy = (y1 - y0) / start.height
            let scale = dragX && dragY ? max(sx, sy) : (dragX ? sx : sy)
            var w = start.width * max(0, scale), h = start.height * max(0, scale)
            let centreX = fromCenter || !dragX, centreY = fromCenter || !dragY
            // The most room each axis has from its anchor; shrink evenly to fit the frame.
            let roomW = centreX ? 2 * min(start.midX, 1 - start.midX) : (edges.contains(.left) ? start.maxX : 1 - start.minX)
            let roomH = centreY ? 2 * min(start.midY, 1 - start.midY) : (edges.contains(.top) ? start.maxY : 1 - start.minY)
            let fit = min(1, roomW / max(0.0001, w), roomH / max(0.0001, h))
            w *= fit; h *= fit
            let grow = max(1, minSize / max(0.0001, min(w, h)))
            w *= grow; h *= grow
            if centreX { x0 = start.midX - w / 2; x1 = start.midX + w / 2 }
            else if edges.contains(.left) { x1 = start.maxX; x0 = x1 - w } else { x0 = start.minX; x1 = x0 + w }
            if centreY { y0 = start.midY - h / 2; y1 = start.midY + h / 2 }
            else if edges.contains(.top) { y1 = start.maxY; y0 = y1 - h } else { y0 = start.minY; y1 = y0 + h }
        }

        x0 = max(0, x0); y0 = max(0, y0); x1 = min(1, x1); y1 = min(1, y1)
        if x1 - x0 < minSize {
            if edges.contains(.left) && !edges.contains(.right) { x0 = x1 - minSize } else { x1 = x0 + minSize }
        }
        if y1 - y0 < minSize {
            if edges.contains(.top) && !edges.contains(.bottom) { y0 = y1 - minSize } else { y1 = y0 + minSize }
        }
        x0 = max(0, min(x0, 1 - minSize)); y0 = max(0, min(y0, 1 - minSize))
        return CGRect(x: x0, y: y0, width: min(1, x1) - x0, height: min(1, y1) - y0)
    }
}

/// Shows a recording frame with a draggable focus point (manual zoom target).
/// While dragging, the point is drawn from a local draft and the editor runs a live edit (like a
/// slider): the main preview follows every step, and the project is published once, on release.
struct PointPickerView: View {
    let image: CGImage?
    let aspect: CGFloat
    @Binding var point: CGPoint
    var zoomScale: Double
    /// Called once when a drag starts (the editor shows this zoom in the main preview).
    var onEditingBegan: (() -> Void)? = nil
    @Environment(\.sliderEditing) private var sliderEditing
    @State private var draft: CGPoint?

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let point = draft ?? self.point
            let w = size.width / CGFloat(max(1, zoomScale)), h = size.height / CGFloat(max(1, zoomScale))
            let cx = min(max(point.x * size.width, w / 2), size.width - w / 2)
            let cy = min(max(point.y * size.height, h / 2), size.height - h / 2)
            ZStack(alignment: .topLeading) {
                if let image {
                    Image(decorative: image, scale: 1).resizable()
                } else {
                    Rectangle().fill(Color.black.opacity(0.6))
                }
                Rectangle()
                    .strokeBorder(Theme.accent, lineWidth: 2)
                    .background(Theme.accent.opacity(0.15))
                    .frame(width: w, height: h)
                    .offset(x: cx - w / 2, y: cy - h / 2)
                Circle().fill(Theme.accent).frame(width: 10, height: 10)
                    .offset(x: point.x * size.width - 5, y: point.y * size.height - 5)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                if draft == nil {
                    sliderEditing(true)
                    onEditingBegan?()
                }
                let p = CGPoint(x: min(max(0, v.location.x / size.width), 1), y: min(max(0, v.location.y / size.height), 1))
                draft = p
                self.point = p
            }.onEnded { _ in
                sliderEditing(false)
                // After the editor has published the final point, so the box doesn't jump back.
                DispatchQueue.main.async { draft = nil }
            })
        }
        .aspectRatio(aspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// Grid of wallpaper thumbnails, loaded lazily off the main thread.
struct WallpaperThumb: View {
    let wallpaper: Wallpaper
    let selected: Bool
    @State private var image: NSImage?

    var body: some View {
        // The shape decides the size; the image only fills it. Letting the
        // image size the thumbnail gave it a preferred width of the picture
        // itself, and after a redraw the inspector form laid out that wide.
        Rectangle()
            .fill(Color.gray.opacity(0.3))
            .frame(minWidth: 0, maxWidth: .infinity)
            .frame(height: 44)
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                }
            }
            .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(selected ? Theme.accent : Color.clear, lineWidth: 2.5))
        .help(wallpaper.name)
        .task(id: wallpaper.thumbnailPath) {
            let path = wallpaper.thumbnailPath
            image = await Task.detached(priority: .utility) { () -> NSImage? in
                guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 220,
                      ] as CFDictionary) else { return nil }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }.value
        }
    }
}

extension View {
    /// Section header styling for inspector groups.
    func inspectorHeader() -> some View {
        self.font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).textCase(.uppercase)
    }
}

/// Called when a slider drag starts (true) and ends (false); the editor uses it
/// to update only the preview mid-drag. A no-op outside the editor.
private struct SliderEditingKey: EnvironmentKey {
    static let defaultValue: (Bool) -> Void = { _ in }
}

extension EnvironmentValues {
    var sliderEditing: (Bool) -> Void {
        get { self[SliderEditingKey.self] }
        set { self[SliderEditingKey.self] = newValue }
    }
}

/// Equal-width tabs in a rounded track, like a segmented control but with a
/// fixed size: it always takes exactly the width it is given.
struct TabStrip<Option: Hashable>: View {
    let options: [Option]
    let label: KeyPath<Option, String>
    @Binding var selection: Option
    /// false = a quieter strip (grey selection) for a second row of tabs under a main one.
    var prominent: Bool = true
    @Environment(\.controlActiveState) private var activeState

    private var accented: Bool { prominent && activeState != .inactive }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let selected = option == selection
                Button {
                    selection = option
                } label: {
                    Text(option[keyPath: label])
                        .font(.callout.weight(selected ? .medium : .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(selected && accented ? Color.white : Color.primary)
                        .frame(minWidth: 0, maxWidth: .infinity)
                        .frame(height: 24)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Theme.isGraphite ? Theme.pressed : (accented ? Theme.accent : Color.primary.opacity(0.15)))
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .frame(minWidth: 0, maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.07)))
    }
}
