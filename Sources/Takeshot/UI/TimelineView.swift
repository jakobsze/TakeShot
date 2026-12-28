import SwiftUI

/// Multi-track timeline in *output* time: ruler, clips (with waveform, trim
/// handles and speed badges), zoom ranges, and overlays (annotations,
/// masks, layouts, captions). Click empty zoom track to add a zoom; drag blocks to move;
/// drag block edges to resize. Shift- or ⌘-click adds to the selection,
/// dragging across empty space rubber-band selects, and dragging one of
/// several selected blocks moves them together. Hovering previews the frame
/// under the mouse (the playhead stays put); clicking moves the playhead there.
struct EditorTimeline: View {
    @ObservedObject var model: EditorModel
    /// Row heights: 1 = the usual ones. Dragging the timeline's top edge changes it.
    var scale: Double = 1
    /// 1 = whole edit fits the visible width.
    // Dev hook: TAKESHOT_TEST_TIMELINE_ZOOM=<1…30> opens the timeline zoomed in.
    @State private var zoomLevel: Double = ProcessInfo.processInfo.environment["TAKESHOT_TEST_TIMELINE_ZOOM"].flatMap(Double.init).map { min(max($0, 1), 30) } ?? 1
    @State private var visibleWidth: CGFloat = 800
    @State private var dragOrigin: (start: Double, end: Double)?
    /// Drag-start positions of every selected range item, for group moves.
    @State private var groupOrigins: [EditorSelection: (start: Double, end: Double)] = [:]
    /// Rubber-band selection rectangle, in timeline coordinates.
    @State private var marquee: CGRect?
    /// Live drag preview. Dragging only moves things on the timeline; the edit
    /// is applied to the project once, on release. Applying it on every mouse
    /// move re-ran the motion tracks (or rebuilt the whole player for trims)
    /// dozens of times a second, which made dragging stutter.
    @State private var liveRanges: [EditorSelection: (start: Double, end: Double)] = [:]
    @State private var liveTrim: (id: UUID, start: Double, end: Double)?
    @State private var pendingCommit: (() -> Void)?
    /// Live length of a card while its edge is dragged.
    @State private var liveCard: (kind: TitleCardKind, length: Double)?

    /// Output/source time mapping for drawing: the project's clips, with a
    /// clip being trimmed shown at its live edges, and a card being resized at its live length.
    private var displayMap: ClipMap {
        guard liveTrim != nil || liveCard != nil else { return model.project.clipMap }
        var clips = model.project.clips
        if let trim = liveTrim, let i = clips.firstIndex(where: { $0.id == trim.id }) {
            clips[i].sourceStart = trim.start
            clips[i].sourceEnd = trim.end
        }
        let style = model.project.style
        func length(_ kind: TitleCardKind) -> Double { liveCard?.kind == kind ? liveCard!.length : style.cardLength(kind) }
        return ClipMap(clips: clips, lead: length(.intro), tail: length(.outro))
    }

    /// Ends any drag: applies the previewed edit once, then drops the preview.
    private func finishDrag() {
        let commit = pendingCommit
        pendingCommit = nil
        commit?()
        liveRanges = [:]
        liveTrim = nil
        liveCard = nil
        dragOrigin = nil
        groupOrigins = [:]
    }

    private let rulerHeight: CGFloat = 22
    private var clipHeight: CGFloat { (64 * scale).rounded() }
    private var zoomHeight: CGFloat { (34 * scale).rounded() }
    private var overlayHeight: CGFloat { (28 * scale).rounded() }
    private var captionHeight: CGFloat { (22 * scale).rounded() }
    private let gutter: CGFloat = 12
    private var annotationHeight: CGFloat { (24 * scale).rounded() }

    private static func hasLayoutRow(_ project: Project) -> Bool { project.hasCameraVideo || !project.layouts.isEmpty }

    /// The rows' own height at scale 1, without the space between them: clips, zooms, overlays, captions and
    /// title cards, plus the rows that aren't always there: annotations (a row for each one shown at the
    /// same time, up to five) and the camera layouts.
    static func scalingHeight(_ project: Project) -> CGFloat {
        64 + 34 + 28 + 22 + 28 + (hasLayoutRow(project) ? 28 : 0) + CGFloat(Annotation.lanes(project.annotations).count) * 24
    }

    /// The whole timeline: header, ruler, scroller and the space between the rows stay the same size.
    static func height(_ project: Project, scale: Double) -> CGFloat {
        let gaps = 4 * CGFloat(1 + (hasLayoutRow(project) ? 1 : 0) + Annotation.lanes(project.annotations).count)
        return (106 + gaps + scalingHeight(project) * scale).rounded(.up)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Timeline").inspectorHeader()
                Spacer()
                symbolImage("minus.magnifyingglass").foregroundStyle(.secondary).tip("Zoom the timeline out")
                Slider(value: $zoomLevel, in: 1...30).frame(width: 140)
                symbolImage("plus.magnifyingglass").foregroundStyle(.secondary).tip("Zoom the timeline in")
                Button("Fit") { zoomLevel = 1 }.controlSize(.small).tip("Show the whole video")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)

            GeometryReader { geo in
                ScrollViewReader { _ in
                    ScrollView(.horizontal, showsIndicators: true) {
                        let width = max(geo.size.width, CGFloat(displayMap.outputDuration * pixelsPerSecond) + gutter * 2)
                        ZStack(alignment: .topLeading) {
                            VStack(alignment: .leading, spacing: 4) {
                                ruler(width: width)
                                clipsTrack.frame(height: clipHeight)
                                zoomTrack(width: width).frame(height: zoomHeight)
                                if !model.project.annotations.isEmpty { annotationTrack }
                                overlayTrack.frame(height: overlayHeight)
                                if model.project.hasCameraVideo || !model.project.layouts.isEmpty {
                                    layoutTrack.frame(height: overlayHeight)
                                }
                                captionTrack.frame(height: captionHeight)
                                cardTrack(width: width).frame(height: overlayHeight)
                            }
                            if let marquee {
                                Rectangle()
                                    .fill(Theme.accent.opacity(0.15))
                                    .overlay(Rectangle().strokeBorder(Theme.accent, lineWidth: 1))
                                    .frame(width: marquee.width, height: marquee.height)
                                    .offset(x: marquee.minX, y: marquee.minY)
                                    .allowsHitTesting(false)
                            }
                            hoverLine
                            playheadLine
                        }
                        .frame(width: width, alignment: .leading)
                        .contentShape(Rectangle())
                        .coordinateSpace(name: "timeline")
                        .onContinuousHover(coordinateSpace: .local) { phase in
                            switch phase {
                            case .active(let p):
                                // Not while a block is being dragged: the preview follows the edit then.
                                guard marquee == nil, liveRanges.isEmpty, liveTrim == nil else { return }
                                model.previewHover(at: time(atX: p.x))
                            case .ended:
                                model.previewHover(at: nil)
                            }
                        }
                        .onTapGesture(coordinateSpace: .local) { p in
                            model.pause()
                            model.seek(to: time(atX: p.x))
                        }
                        .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .named("timeline"))
                            .onChanged { v in
                                let rect = CGRect(x: min(v.startLocation.x, v.location.x), y: min(v.startLocation.y, v.location.y),
                                                  width: abs(v.location.x - v.startLocation.x), height: abs(v.location.y - v.startLocation.y))
                                marquee = rect
                                model.selectMany(Set(itemFrames().filter { $0.frame.intersects(rect) }.map(\.item)))
                            }
                            .onEnded { _ in marquee = nil })
                        .padding(.vertical, 2)
                        .background(FullSizeScroller())
                    }
                }
                .onAppear { visibleWidth = geo.size.width }
                .onChange(of: geo.size.width) { visibleWidth = $0 }
            }
        }
        .background(Theme.timeline)
    }

    private var pixelsPerSecond: Double {
        Double(max(100, visibleWidth - gutter * 2)) / max(0.1, model.duration) * zoomLevel
    }

    private var extendSelection: Bool {
        !NSEvent.modifierFlags.intersection([.shift, .command]).isEmpty
    }

    /// Frames of every selectable block in timeline coordinates, mirroring
    /// the row layout in `body` (used for rubber-band selection).
    private func itemFrames() -> [(item: EditorSelection, frame: CGRect)] {
        var result: [(EditorSelection, CGRect)] = []
        let spacing: CGFloat = 4
        var y = rulerHeight + spacing
        for entry in displayMap.entries {
            result.append((.clip(entry.clip.id), CGRect(x: x(entry.outputStart), y: y, width: x(entry.outputEnd) - x(entry.outputStart), height: clipHeight)))
        }
        y += clipHeight + spacing
        func span(_ start: Double, _ end: Double, _ height: CGFloat) -> CGRect {
            CGRect(x: outX(source: start), y: y, width: max(10, outX(source: end) - outX(source: start)), height: height)
        }
        for z in model.project.zoomRanges { result.append((.zoom(z.id), span(z.start, z.end, zoomHeight))) }
        y += zoomHeight + spacing
        let lanes = Annotation.lanes(model.project.annotations)
        for a in model.project.annotations {
            var f = span(a.start, a.end, annotationHeight)
            f.origin.y += CGFloat(lanes.lane[a.id] ?? 0) * (annotationHeight + spacing)
            result.append((.annotation(a.id), f))
        }
        y += CGFloat(lanes.count) * (annotationHeight + spacing)
        for m in model.project.masks { result.append((.mask(m.id), span(m.start, m.end, overlayHeight))) }
        y += overlayHeight + spacing
        if model.project.hasCameraVideo || !model.project.layouts.isEmpty {
            for l in model.project.layouts { result.append((.layout(l.id), span(l.start, l.end, overlayHeight))) }
            y += overlayHeight + spacing
        }
        for c in model.project.captions { result.append((.caption(c.id), span(c.start, c.end, captionHeight))) }
        return result
    }

    private func x(_ outputTime: Double) -> CGFloat { gutter + CGFloat(outputTime * pixelsPerSecond) }
    private func time(atX x: CGFloat) -> Double { max(0, min(model.duration, Double(x - gutter) / pixelsPerSecond)) }
    private func outX(source s: Double) -> CGFloat { x(displayMap.outputTimeClamped(atSource: s)) }

    // MARK: - Ruler & playhead

    private func ruler(width: CGFloat) -> some View {
        Canvas { ctx, size in
            let step = tickStep()
            var i = 0
            while Double(i) * step <= model.duration + 0.001 {
                let t = Double(i) * step
                let px = x(t)
                let major = i % 5 == 0
                ctx.fill(Path(CGRect(x: px, y: major ? 10 : 15, width: 1, height: major ? 12 : 7)), with: .color(.secondary.opacity(0.6)))
                if major {
                    ctx.draw(Text(formatTime(t, tenths: step < 1)).font(.system(size: 9, design: .monospaced)).foregroundColor(.secondary),
                             at: CGPoint(x: px + 3, y: 5), anchor: .leading)
                }
                i += 1
            }
        }
        .frame(width: width, height: rulerHeight)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { v in
            model.pause()
            model.seek(to: time(atX: v.location.x))
        })
    }

    private func tickStep() -> Double {
        let candidates = [0.1, 0.2, 0.5, 1, 2, 5, 10, 15, 30, 60]
        return candidates.first { $0 * pixelsPerSecond >= 14 } ?? 60
    }

    /// Faint line at the hovered time, the frame the preview is showing.
    @ViewBuilder private var hoverLine: some View {
        if let t = model.hoverTime, !model.isPlaying, abs(t - model.playhead) > 0.001 {
            ZStack(alignment: .top) {
                Rectangle().fill(TrackColor.playhead.opacity(0.4)).frame(width: 1)
                Text(formatTime(t, tenths: true))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TrackColor.onPlayhead)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule(style: .continuous).fill(TrackColor.playhead.opacity(0.85)))
                    .fixedSize()
                    .offset(y: 2)
            }
            .frame(width: 1)
            .offset(x: x(t) - 0.5)
            .allowsHitTesting(false)
        }
    }

    private var playheadLine: some View {
        let px = x(model.playhead)
        return ZStack(alignment: .top) {
            Rectangle().fill(TrackColor.playhead).frame(width: 2)
            Path { p in
                // Drawn inside its own 12×8 frame so its tip sits exactly on the line.
                p.move(to: CGPoint(x: 0, y: 0))
                p.addLine(to: CGPoint(x: 12, y: 0))
                p.addLine(to: CGPoint(x: 6, y: 8))
                p.closeSubpath()
            }
            .fill(TrackColor.playhead)
            .frame(width: 12, height: 8)
        }
        .frame(width: 12)
        .offset(x: px - 6)
        .allowsHitTesting(false)
    }

    // MARK: - Clips

    private var clipsTrack: some View {
        ZStack(alignment: .topLeading) {
            ForEach(displayMap.entries, id: \.clip.id) { entry in
                clipBlock(entry)
            }
        }
    }

    private func clipBlock(_ entry: ClipMap.Entry) -> some View {
        let clip = entry.clip
        let x0 = x(entry.outputStart), x1 = x(entry.outputEnd)
        let w = max(4, x1 - x0)
        let selected = model.isSelected(.clip(clip.id))
        let speedColor: Color = clip.speed > 1.01 ? TrackColor.clipFast : (clip.speed < 0.99 ? TrackColor.clipSlow : TrackColor.clip)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(speedColor.opacity(Theme.isGraphite ? 0.12 : 0.22))
            Canvas { ctx, size in
                let mid = size.height / 2 + 6
                var px: CGFloat = 0
                while px < size.width {
                    let s = clip.sourceStart + Double(px) / pixelsPerSecond * clip.speed
                    let peak = CGFloat(model.waveformPeak(source: s))
                    let h = max(1, peak * (size.height - 24))
                    ctx.fill(Path(CGRect(x: px, y: mid - h / 2, width: 1.5, height: h)), with: .color(speedColor.opacity(0.75)))
                    px += 3
                }
            }
            HStack(spacing: 4) {
                symbolImage("film", size: 11).font(.system(size: 9))
                if abs(clip.speed - 1) > 0.01 {
                    Text(String(format: "%.2gx", clip.speed)).font(.system(size: 10, weight: .bold))
                }
                if clip.hideCursor { symbolImage("cursorarrow.slash", size: 11).font(.system(size: 9)) }
                Text(formatTime(clip.outputDuration)).font(.system(size: 9, design: .monospaced))
            }
            .foregroundStyle(.primary.opacity(0.8))
            .padding(.horizontal, 7).padding(.top, 4)
            .lineLimit(1)
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(selected ? (Theme.isGraphite ? Theme.accent : Color.white) : speedColor.opacity(Theme.isGraphite ? 0.2 : 0.7), lineWidth: selected ? 2 : 1)
            edgeHandle(alignment: .leading) { dx in
                let origin = dragOrigin ?? (clip.sourceStart, clip.sourceEnd)
                dragOrigin = origin
                guard let t = model.clampedTrim(clip.id, start: origin.start + Double(dx) / pixelsPerSecond * clip.speed) else { return }
                liveTrim = (clip.id, t.start, t.end)
                pendingCommit = { model.trimClip(clip.id, start: t.start) }
            }
            edgeHandle(alignment: .trailing) { dx in
                let origin = dragOrigin ?? (clip.sourceStart, clip.sourceEnd)
                dragOrigin = origin
                guard let t = model.clampedTrim(clip.id, end: origin.end + Double(dx) / pixelsPerSecond * clip.speed) else { return }
                liveTrim = (clip.id, t.start, t.end)
                pendingCommit = { model.trimClip(clip.id, end: t.end) }
            }
            .offset(x: w - 8)
        }
        .frame(width: w, height: clipHeight)
        // contentShape and the tap must come before .offset: after it, the hit area stays at
        // x = 0, so every segment's clickable area sat at the start of the track and the last
        // (topmost) segment swallowed clicks meant for the others.
        .contentShape(Rectangle())
        .onTapGesture(coordinateSpace: .named("timeline")) { p in
            model.select(.clip(clip.id), extend: extendSelection)
            model.pause()
            model.seek(to: time(atX: p.x))
        }
        .help("Segment: drag edges to trim, ⌘B to split, ⌫ to delete. Shift-click to select several.")
        .offset(x: x0)
    }

    private func edgeHandle(alignment: Alignment, onDrag: @escaping (CGFloat) -> Void) -> some View {
        Rectangle()
            .fill(Color.white.opacity(0.001))
            .frame(width: 8)
            .overlay(Capsule(style: .continuous).fill(Theme.isGraphite ? Color.gray : Color.white.opacity(0.7)).frame(width: Theme.isGraphite ? 2 : 3, height: Theme.isGraphite ? 12 : 18))
            .frame(maxHeight: .infinity)
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            // Measured in timeline space: the block moves/resizes during the drag,
            // and measuring in its own space fed that movement back into the drag.
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("timeline"))
                .onChanged { v in onDrag(v.translation.width) }
                .onEnded { _ in finishDrag() })
    }

    // MARK: - Zooms

    private func zoomTrack(width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(TrackColor.lane(TrackColor.zoom, 0.06))
                .frame(width: width - gutter * 2 + 2)
                .offset(x: gutter)
                .contentShape(Rectangle())
                .onTapGesture(count: 1, coordinateSpace: .local) { location in
                    model.addZoom(atOutput: time(atX: location.x + gutter))
                }
                .help("Click to add a zoom here")
            if model.project.zoomRanges.isEmpty {
                Text("Click to add zoom")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                    .frame(height: zoomHeight)
                    .offset(x: gutter + 8)
                    .allowsHitTesting(false)
            }
            ForEach(model.project.zoomRanges) { range in
                rangeBlock(
                    start: range.start, end: range.end, height: zoomHeight,
                    color: range.disabled ? TrackColor.caption : TrackColor.zoom,
                    item: .zoom(range.id),
                    label: "\(range.scaleLabel) \(range.mode == .auto ? "Auto" : "Manual")\(range.instant ? " · Instant" : "")",
                    icon: "plus.magnifyingglass",
                    overhang: true,
                    update: { s, e in model.updateZoom(range.id, coalesce: "drag") { $0.start = s; $0.end = e } }
                )
            }
        }
    }

    // MARK: - Overlays

    private var annotationTrack: some View {
        let lanes = Annotation.lanes(model.project.annotations)
        return ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            ForEach(model.project.annotations) { a in
                rangeBlock(start: a.start, end: a.end, height: annotationHeight, color: TrackColor.annotation,
                           item: .annotation(a.id), label: a.label, icon: a.kind.icon,
                           update: { s, e in model.updateAnnotation(a.id, coalesce: "drag") { $0.start = s; $0.end = e } })
                    .offset(y: CGFloat(lanes.lane[a.id] ?? 0) * (annotationHeight + 4))
            }
        }
        .frame(height: CGFloat(lanes.count) * (annotationHeight + 4) - 4)
    }

    private var overlayTrack: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(TrackColor.lane(TrackColor.mask, 0.05))
                .offset(x: gutter)
                .allowsHitTesting(false)
            ForEach(model.project.masks) { mask in
                rangeBlock(start: mask.start, end: mask.end, height: overlayHeight, color: TrackColor.mask,
                           item: .mask(mask.id), label: mask.kind.label, icon: "eye.slash",
                           update: { s, e in model.updateMask(mask.id, coalesce: "drag") { $0.start = s; $0.end = e } })
            }
        }
    }

    private var layoutTrack: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(TrackColor.lane(TrackColor.layout, 0.05))
                .offset(x: gutter)
                .allowsHitTesting(false)
            ForEach(model.project.layouts) { layout in
                rangeBlock(start: layout.start, end: layout.end, height: overlayHeight, color: TrackColor.layout,
                           item: .layout(layout.id), label: layout.kind.label, icon: "rectangle.split.2x1",
                           update: { s, e in model.updateLayout(layout.id, coalesce: "drag") { $0.start = s; $0.end = e } })
            }
        }
    }

    private var captionTrack: some View {
        ZStack(alignment: .topLeading) {
            ForEach(model.project.captions) { caption in
                rangeBlock(start: caption.start, end: caption.end, height: captionHeight, color: TrackColor.caption,
                           item: .caption(caption.id), label: model.renderState.captions.first { $0.id == caption.id }?.text ?? caption.text, icon: "captions.bubble",
                           update: { s, e in model.updateCaptionTiming(caption.id, coalesce: "drag", start: s, end: e) })
            }
        }
    }

    // MARK: - Title cards (output time: their own time before the first clip and after the last)

    private func cardTrack(width: CGFloat) -> some View {
        let style = model.project.style
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(TrackColor.lane(TrackColor.card, 0.05))
                .frame(width: width - gutter * 2 + 2)
                .offset(x: gutter)
                .allowsHitTesting(false)
            ForEach(TitleCardKind.allCases, id: \.self) { kind in
                if style.hasCard(kind) {
                    cardBlock(kind)
                } else {
                    Button { model.addCard(kind) } label: {
                        Label(kind == .intro ? "Intro" : "Outro", symbol: "plus").font(.system(size: 10, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .frame(height: overlayHeight)
                    .tip(kind == .intro ? "Add a title card at the start" : "Add a title card at the end")
                    .frame(width: 90, alignment: kind == .intro ? .leading : .trailing)
                    .offset(x: kind == .intro ? gutter : width - gutter - 90)
                }
            }
        }
    }

    private func cardBlock(_ kind: TitleCardKind) -> some View {
        let style = model.project.style
        let map = displayMap
        let start = kind == .intro ? 0 : map.clipsEnd
        let length = kind == .intro ? map.clipsStart : map.outputDuration - map.clipsEnd
        let x0 = x(start), w = max(10, x(start + length) - x0)
        let item = EditorSelection.card(kind)
        let selected = model.isSelected(item)
        let color = TrackColor.card
        let title = style.cardTitle(kind).isEmpty ? style.cardSubtitle(kind) : style.cardTitle(kind)
        func resize(_ dx: CGFloat) {
            let origin = dragOrigin ?? (0, style.cardDuration(kind))
            dragOrigin = origin
            let v = min(max(0.5, origin.end + Double(dx) / pixelsPerSecond), 30)
            liveCard = (kind, v)
            pendingCommit = { model.setCardLength(kind, v) }
        }
        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(TrackColor.fill(color, selected: selected))
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(TrackColor.border(color, selected: selected), style: StrokeStyle(lineWidth: selected ? 2 : 1))
            HStack(spacing: 4) {
                symbolImage("textformat", size: 11).font(.system(size: 9)).foregroundStyle(TrackColor.icon(color, selected: selected))
                Text(title).font(.system(size: 10, weight: .medium)).lineLimit(1)
                Text(String(format: "%.1fs", length)).font(.system(size: 9, design: .monospaced)).opacity(0.7)
            }
            .foregroundStyle(TrackColor.text(selected: selected))
            .padding(.horizontal, 10)
            HStack {
                Spacer()
                edgeHandle(alignment: .trailing) { resize($0) }
            }
        }
        .frame(width: w, height: overlayHeight)
        .contentShape(Rectangle())
        .onTapGesture { model.selectCard(kind) }
        .help("\(kind.label): adds its own time \(kind == .intro ? "before" : "after") the video. Drag its right edge to change its length; edit it on the preview. ⌫ removes it.")
        .offset(x: x0)
    }

    /// A draggable/resizable block for a source-time range.
    /// `overhang`: the block may reach up to `ZoomRange.maxOverhang` seconds before the video
    /// starts or after it ends (zooms). Only the part inside the video is drawn; the label says
    /// how far it reaches outside ("◀ 0.8s", "1.2s ▶").
    private func rangeBlock(start modelStart: Double, end modelEnd: Double, height: CGFloat, color: Color, item: EditorSelection, label: String, icon: String,
                           overhang: Bool = false,
                           update: @escaping (Double, Double) -> Void) -> some View {
        let selected = model.isSelected(item)
        // While dragging, draw at the live position (the project is updated on release).
        let (start, end) = liveRanges[item] ?? (modelStart, modelEnd)
        let map = displayMap
        let extra = overhang ? ZoomRange.maxOverhang : 0
        func out(_ s: Double) -> Double { overhang ? map.outputTimeExtended(atSource: s) : map.outputTimeClamped(atSource: s) }
        let lead = max(0, map.clipsStart - out(start)), tail = max(0, out(end) - map.clipsEnd)
        let x0 = x(max(map.clipsStart, out(start))), x1 = x(min(map.clipsEnd, out(end)))
        let w = max(10, x1 - x0)
        func shifted(_ s: Double, by dx: CGFloat) -> Double {
            let o = max(map.clipsStart - extra, min(map.clipsEnd + extra, out(s) + Double(dx) / pixelsPerSecond))
            return overhang ? map.sourceTimeExtended(atOutput: o) : map.sourceTime(atOutput: o)
        }
        let lowest = overhang ? map.sourceTimeExtended(atOutput: map.clipsStart - extra) : 0
        let highest = overhang ? map.sourceTimeExtended(atOutput: map.clipsEnd + extra) : model.project.duration
        return ZStack(alignment: .leading) {
            UnevenRoundedRectangle(cornerRadii: .init(topLeading: lead > 0 ? 0 : 6, bottomLeading: lead > 0 ? 0 : 6,
                                                      bottomTrailing: tail > 0 ? 0 : 6, topTrailing: tail > 0 ? 0 : 6), style: .continuous)
                .fill(TrackColor.fill(color, selected: selected))
            UnevenRoundedRectangle(cornerRadii: .init(topLeading: lead > 0 ? 0 : 6, bottomLeading: lead > 0 ? 0 : 6,
                                                      bottomTrailing: tail > 0 ? 0 : 6, topTrailing: tail > 0 ? 0 : 6), style: .continuous)
                .strokeBorder(TrackColor.border(color, selected: selected), style: StrokeStyle(lineWidth: selected ? 2 : 1))
            HStack(spacing: 4) {
                if lead > 0.05 { Text("◀ \(String(format: "%.1fs", lead))").font(.system(size: 9, weight: .semibold)).help("Starts \(String(format: "%.1f", lead)) s before the video") }
                symbolImage(icon, size: 11).font(.system(size: 9)).foregroundStyle(TrackColor.icon(color, selected: selected))
                Text(label).font(.system(size: 10, weight: .medium)).lineLimit(1)
                if tail > 0.05 { Text("\(String(format: "%.1fs", tail)) ▶").font(.system(size: 9, weight: .semibold)).help("Ends \(String(format: "%.1f", tail)) s after the video") }
            }
            .foregroundStyle(TrackColor.text(selected: selected))
            .padding(.horizontal, 10)
            HStack {
                edgeHandle(alignment: .leading) { dx in
                    let origin = dragOrigin ?? (start, end)
                    dragOrigin = origin
                    let s = max(lowest, min(shifted(origin.start, by: dx), origin.end - 0.2))
                    liveRanges = [item: (s, origin.end)]
                    pendingCommit = { update(s, origin.end) }
                }
                Spacer()
                edgeHandle(alignment: .trailing) { dx in
                    let origin = dragOrigin ?? (start, end)
                    dragOrigin = origin
                    let e = min(highest, max(shifted(origin.end, by: dx), origin.start + 0.2))
                    liveRanges = [item: (origin.start, e)]
                    pendingCommit = { update(origin.start, e) }
                }
            }
        }
        .frame(width: w, height: height)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .named("timeline"))
            .onChanged { v in
                if dragOrigin == nil {
                    // Dragging an unselected block selects just it; dragging one
                    // of several selected blocks moves the whole group.
                    if !model.isSelected(item) { model.select(item, extend: extendSelection) }
                    var origins: [EditorSelection: (start: Double, end: Double)] = [:]
                    for other in model.multiSelection {
                        if let times = model.rangeTimes(of: other) { origins[other] = times }
                    }
                    groupOrigins = origins
                }
                let origin = dragOrigin ?? (start, end)
                dragOrigin = origin
                let length = origin.end - origin.start
                var s = shifted(origin.start, by: v.translation.width)
                s = max(lowest, min(highest - length, s))
                if groupOrigins.count > 1 {
                    let origins = groupOrigins
                    let d = model.clampedGroupDelta(origins: origins, delta: s - origin.start)
                    liveRanges = origins.mapValues { ($0.start + d, $0.end + d) }
                    pendingCommit = { model.moveRanges(origins: origins, delta: d) }
                } else {
                    liveRanges = [item: (s, s + length)]
                    pendingCommit = { update(s, s + length) }
                }
            }
            .onEnded { _ in finishDrag() })
        .simultaneousGesture(TapGesture().onEnded { model.select(item, extend: extendSelection) })
        .offset(x: x0)
    }
}


/// Gives the timeline's scroll view the full-size scroller. With a trackpad
/// macOS uses the thin overlay one, which is hard to see and to grab once
/// the timeline is zoomed in. It still hides when everything fits.
private struct FullSizeScroller: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? Probe)?.apply() }

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            // macOS puts the overlay style back when the mouse/trackpad setting changes.
            NotificationCenter.default.addObserver(self, selector: #selector(apply),
                name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
        }

        @objc func apply() {
            DispatchQueue.main.async { [weak self] in
                guard let scroll = self?.enclosingScrollView else { return }
                if scroll.scrollerStyle != .legacy { scroll.scrollerStyle = .legacy }
                scroll.autohidesScrollers = true
                scroll.horizontalScroller?.controlSize = .regular
            }
        }
    }
}
