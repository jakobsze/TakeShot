import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum InspectorTab: String, CaseIterable {
    case selection, background, frame, cursor, zoom, camera, audio, captions, brand

    var icon: String {
        switch self {
        case .selection: return "hand.tap"
        case .background: return "photo"
        case .frame: return "macwindow"
        case .cursor: return "cursorarrow"
        case .zoom: return "plus.magnifyingglass"
        case .camera: return "video"
        case .audio: return "speaker.wave.2"
        case .captions: return "captions.bubble"
        case .brand: return "seal"
        }
    }

    var title: String {
        switch self {
        case .selection: return "Selected"
        case .background: return "Background"
        case .frame: return "Frame & shadow"
        case .cursor: return "Cursor"
        case .zoom: return "Zoom & motion"
        case .camera: return "Camera"
        case .audio: return "Audio"
        case .captions: return "Captions & keys"
        case .brand: return "Brand"
        }
    }
}

/// The inspector's tabs: a dark rounded bar with a hairline edge and thin outline icons, in both
/// appearances. Drawn rather than a segmented control, which brings its own fill and dividers.
private struct InspectorTabBar: View {
    @Binding var tab: InspectorTab
    @State private var hovered: InspectorTab?

    var body: some View {
        HStack(spacing: 0) {
            ForEach(InspectorTab.allCases, id: \.self) { t in
                let selected = t == tab
                Button { tab = t } label: {
                    icon(t)
                        .foregroundStyle(selected ? Theme.onAccent : Color.white.opacity(hovered == t ? 1 : 0.88))
                        .frame(width: 34, height: 28)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(selected ? Theme.selectedTab : Color.white.opacity(hovered == t ? 0.07 : 0)))
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { hovered = t } else if hovered == t { hovered = nil }
                }
                .tip(t.title)
                .accessibilityLabel(t.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 2)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(white: 0.07)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Inspector")
    }

    @ViewBuilder
    private func icon(_ t: InspectorTab) -> some View {
        if t == .cursor && !IconSet.tabler {
            // The system's pointer symbol is solid; this one is an outline like the others.
            PointerOutline().stroke(style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                .frame(width: 12.5, height: 12.5)
        } else {
            symbolImage(t.icon, size: 16).font(.system(size: 13, weight: .regular))
        }
    }
}

private struct PointerOutline: Shape {
    func path(in r: CGRect) -> Path {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: r.minX + x * r.width, y: r.minY + y * r.height) }
        let corners = [p(0, 0), p(1, 0.36), p(0.55, 0.55), p(0.36, 1)]
        var path = Path()
        path.move(to: p(0.18, 0.5))
        for i in corners.indices { path.addArc(tangent1End: corners[i], tangent2End: corners[(i + 1) % 4], radius: r.width * 0.07) }
        path.closeSubpath()
        return path
    }
}

struct InspectorPanel: View {
    @ObservedObject var model: EditorModel
    @Binding var tab: InspectorTab

    var body: some View {
        VStack(spacing: 0) {
            InspectorTabBar(tab: $tab)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            Text(tab.title)
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
            Form {
                switch tab {
                case .selection: SelectionInspector(model: model)
                case .background: BackgroundInspector(model: model)
                case .frame: FrameInspector(model: model)
                case .cursor: CursorInspector(model: model)
                case .zoom: ZoomInspector(model: model)
                case .camera: CameraInspector(model: model)
                case .audio: AudioInspector(model: model)
                case .captions: CaptionsInspector(model: model)
                case .brand: BrandInspector(model: model)
                }
            }
            .formStyle(.grouped)
            .panelForm()
            .environment(\.sliderEditing) { editing in
                if editing {
                    model.setLiveEditing(true)
                } else {
                    // Apply after the slider has fully finished its mouse
                    // tracking; publishing inside it caused one more flicker.
                    DispatchQueue.main.async { model.setLiveEditing(false) }
                }
            }
        }
        .background(Theme.panel)
    }
}

/// A titled group in the inspector — a native grouped-form Section.
private struct Group2<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        if Theme.isGraphite { FoldingSection(title: title) { content } } else { Section(title) { content } }
    }
}

// MARK: - Background

private struct BackgroundInspector: View {
    @ObservedObject var model: EditorModel
    @ObservedObject private var library = BackgroundLibrary.shared
    /// The wallpaper tab picked by hand; nil shows the tab of the current wallpaper.
    @State private var wallpaperTab: WallpaperTab?

    private struct WallpaperTab: Hashable {
        let id: String
        let title: String
        static let mine = WallpaperTab(id: "mine", title: "Mine")
    }

    private var wallpaperTabs: [WallpaperTab] {
        Wallpaper.collections.map { WallpaperTab(id: $0.id, title: $0.title) } + [.mine]
    }

    private func currentWallpaperTab(_ style: StyleConfig) -> WallpaperTab {
        if let wallpaperTab { return wallpaperTab }
        if let path = style.wallpaperPath, library.wallpapers.contains(path) { return .mine }
        let current = Wallpaper.resolvedPath(style.wallpaperPath)
        let id = Wallpaper.all.first { $0.path == current }?.collection
        return wallpaperTabs.first { $0.id == id } ?? wallpaperTabs[0]
    }

    private func gradientSwatch(_ g: GradientSpec, selected: Bool) -> some View {
        LinearGradient(colors: [Color(hex: g.startHex), Color(hex: g.endHex)],
                       startPoint: UnitPoint(x: 0.5 - cos(g.angle * .pi / 180) / 2, y: 0.5 - sin(g.angle * .pi / 180) / 2),
                       endPoint: UnitPoint(x: 0.5 + cos(g.angle * .pi / 180) / 2, y: 0.5 + sin(g.angle * .pi / 180) / 2))
            .frame(height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(selected ? Theme.accent : .clear, lineWidth: 2.5))
            .onTapGesture { model.updateStyle { $0.gradient = g } }
    }

    private func colorSwatch(_ hex: String, selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color(hex: hex)).frame(height: 24)
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(selected ? Theme.accent : Color.gray.opacity(0.3), lineWidth: selected ? 2.5 : 1))
            .onTapGesture { model.updateStyle { $0.backgroundColorHex = hex } }
    }

    private func chooseFile(_ types: [UTType]) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = types
        return panel.runModal() == .OK ? panel.url : nil
    }

    var body: some View {
        let style = model.project.style
        Group {
            // A drawn tab strip rather than a segmented Picker: on newer macOS the
            // segmented control re-measured itself when the window activated or
            // the editor redrew (e.g. clicking the timeline), changing its own
            // size and widening the whole inspector form.
            TabStrip(options: BackgroundType.allCases, label: \.label, selection: styleBinding(model, \.backgroundType))

            switch style.backgroundType {
            case .wallpaper:
                let tab = currentWallpaperTab(style)
                TabStrip(options: wallpaperTabs, label: \.title,
                         selection: Binding(get: { tab }, set: { wallpaperTab = $0 }), prominent: false)
                if tab == .mine {
                    SwatchGrid(columns: 4, cells:
                        library.wallpapers.map { path in
                            AnyView(WallpaperThumb(wallpaper: Wallpaper(path: path, thumbnailPath: path), selected: style.wallpaperPath == path)
                                .onTapGesture { model.updateStyle { $0.wallpaperPath = path } }
                                .contextMenu { Button("Remove from library", role: .destructive) { library.remove(wallpaper: path) } })
                        }
                        + [AnyView(AddToLibraryTile(height: 40, help: "Add an image from your Mac to your wallpapers") {
                            if let url = chooseFile([.image]), let path = library.addWallpaper(from: url) {
                                model.updateStyle { $0.wallpaperPath = path }
                            }
                        })])
                } else if let collection = Wallpaper.collections.first(where: { $0.id == tab.id }) {
                    let current = Wallpaper.resolvedPath(style.wallpaperPath)
                    SwatchGrid(columns: 4, cells:
                        collection.wallpapers.map { wp in
                            AnyView(WallpaperThumb(wallpaper: wp, selected: current == wp.path)
                                .onTapGesture { model.updateStyle { $0.wallpaperPath = wp.path } })
                        })
                }
            case .gradient:
                SwatchGrid(columns: 4, cells:
                    GradientSpec.presets.map { g in AnyView(gradientSwatch(g, selected: style.gradient == g)) }
                    + library.gradients.map { g in
                        AnyView(gradientSwatch(g, selected: style.gradient == g)
                            .contextMenu { Button("Remove from library", role: .destructive) { library.remove(gradient: g) } })
                    }
                    + [AnyView(AddToLibraryTile(height: 40, help: "Save this gradient to your library") {
                        library.add(gradient: style.gradient)
                    }
                    .disabled(GradientSpec.presets.contains(style.gradient) || library.gradients.contains(style.gradient)))])
                HStack {
                    ColorPicker("From", selection: Binding(get: { Color(hex: style.gradient.startHex) },
                                                           set: { c in model.updateStyle("gstart") { $0.gradient.startHex = c.toHex() } }))
                    ColorPicker("To", selection: Binding(get: { Color(hex: style.gradient.endHex) },
                                                         set: { c in model.updateStyle("gend") { $0.gradient.endHex = c.toHex() } }))
                }
                LabeledSlider(label: "Angle", value: Binding(get: { style.gradient.angle }, set: { v in model.updateStyle("gangle") { $0.gradient.angle = v } }),
                              range: 0...360, format: "%.0f", suffix: "°")
            case .color:
                ColorPicker("Color", selection: styleColorBinding(model, \.backgroundColorHex))
                SwatchGrid(columns: 8, cells:
                    Self.builtInColors.map { hex in AnyView(colorSwatch(hex, selected: style.backgroundColorHex == hex)) }
                    + library.colors.map { hex in
                        AnyView(colorSwatch(hex, selected: style.backgroundColorHex == hex)
                            .contextMenu { Button("Remove from library", role: .destructive) { library.remove(color: hex) } })
                    }
                    + [AnyView(AddToLibraryTile(height: 24, help: "Save this colour to your library") {
                        library.add(color: style.backgroundColorHex)
                    }
                    .disabled(Self.builtInColors.contains(style.backgroundColorHex) || library.colors.contains(style.backgroundColorHex)))])
            case .image:
                HStack {
                    Text(style.backgroundImagePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "No image chosen")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.image]
                        if panel.runModal() == .OK, let url = panel.url {
                            model.updateStyle { $0.backgroundImagePath = url.path }
                        }
                    }
                }
            case .video:
                HStack {
                    Text(style.backgroundVideoPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "No video chosen")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…") {
                        if let url = chooseFile([.movie]) { model.updateStyle { $0.backgroundVideoPath = url.path } }
                    }
                }
                Text("The video loops behind your recording, without sound.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            LabeledSlider(label: "Blur", value: styleBinding(model, \.backgroundBlur), range: 0...1)
        }
    }
}

extension BackgroundInspector {
    static let builtInColors = ["000000", "1E1E1E", "FFFFFF", "F2F2F7", "FF3B30", "FF9500", "FFCC00", "34C759", "00C7BE", "007AFF", "5856D6", "AF52DE", "FF2D55", "A2845E", "8E8E93", "5E5CE6"]
}

// MARK: - Frame

private struct FrameInspector: View {
    @ObservedObject var model: EditorModel
    @State private var frame: CGImage?
    /// "Lock ratio" in the crop group: every drag and W/H edit keeps the crop's current shape.
    @AppStorage("cropLockRatio") private var lockRatio = false
    /// The crop box's in-progress rect while a side or corner is dragged (nil otherwise).
    @State private var liveCrop: CGRect?
    /// The crop being typed in the X/Y/W/H fields, drawn on the box before it is applied.
    @State private var typedCrop: CGRect?
    /// Frames the user loaded.
    @State private var myFrames = CustomFrameStore.names()

    private enum DeviceChoice: Hashable { case builtIn(DeviceFrame), mine(String) }
    private var deviceChoice: Binding<DeviceChoice> {
        Binding(get: {
            let s = model.project.style
            return s.deviceFrame == .custom ? .mine(s.customFrameName) : .builtIn(s.deviceFrame)
        }, set: { choice in
            model.updateStyle {
                switch choice {
                case .builtIn(let d): $0.deviceFrame = d
                case .mine(let name): $0.deviceFrame = .custom; $0.customFrameName = name
                }
            }
        })
    }

    private func loadFrame() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png]
        panel.message = "Choose a PNG of a device with a see-through screen."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let name = try CustomFrameStore.add(url)
            myFrames = CustomFrameStore.names()
            deviceChoice.wrappedValue = .mine(name)
        } catch { NSAlert(error: error).runModal() }
    }

    private func removeFrame(_ name: String) {
        let alert = NSAlert()
        alert.messageText = "Remove “\(name)”?"
        alert.informativeText = "The frame moves to the Trash. Other projects that use it will show no frame."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try CustomFrameStore.remove(name)
            myFrames = CustomFrameStore.names()
            deviceChoice.wrappedValue = .builtIn(.none)
        } catch { NSAlert(error: error).runModal() }
    }

    var body: some View {
        let style = model.project.style
        Group {
            Group2(title: "Layout") {
                LabeledSlider(label: "Padding", value: styleBinding(model, \.padding), range: 0...0.3)
                LabeledSlider(label: "Roundness", value: styleBinding(model, \.cornerRadius), range: 0...80, format: "%.0f")
                Picker("Window frame", selection: styleBinding(model, \.windowFrame)) {
                    ForEach(WindowFrameStyle.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Picker("Aspect ratio", selection: styleBinding(model, \.aspectRatio)) {
                    ForEach(AspectRatioOption.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if style.aspectRatio == .custom {
                    CustomSizeFields(model: model)
                }
            }
            Group2(title: "Device") {
                Picker("Device frame", selection: deviceChoice) {
                    Text(DeviceFrame.none.label).tag(DeviceChoice.builtIn(.none))
                    // No longer offered, but shown while a project still uses it.
                    if style.deviceFrame != .none, style.deviceFrame != .custom {
                        Text(style.deviceFrame.label).tag(DeviceChoice.builtIn(style.deviceFrame))
                    }
                    if !myFrames.isEmpty || style.deviceFrame == .custom { Divider() }
                    ForEach(myFrames, id: \.self) { Text($0).tag(DeviceChoice.mine($0)) }
                    if style.deviceFrame == .custom, !myFrames.contains(style.customFrameName) {
                        Text("\(style.customFrameName) (missing)").tag(DeviceChoice.mine(style.customFrameName))
                    }
                }
                HStack {
                    Button("Load my own frame…") { loadFrame() }
                        .help("Use a PNG of a device with a see-through screen")
                    Spacer()
                    if style.deviceFrame == .custom, myFrames.contains(style.customFrameName) {
                        Button { removeFrame(style.customFrameName) } label: { symbolImage("trash") }
                            .buttonStyle(.borderless)
                            .tip("Remove this frame from Takeshot")
                    }
                }
                if style.deviceFrame == .custom, !myFrames.contains(style.customFrameName) {
                    Text("This frame isn't on this Mac, so the video is shown without it. Load it again or choose another.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                // The laptop, phone and tablet are artwork in their own colours.
                if style.deviceFrame == .display {
                    ColorPicker("Device color", selection: styleColorBinding(model, \.deviceColorHex))
                }
            }
            Group2(title: "Inset") {
                LabeledSlider(label: "Size", value: styleBinding(model, \.insetPadding), range: 0...80, format: "%.0f")
                ColorPicker("Color", selection: styleColorBinding(model, \.insetColorHex))
                LabeledSlider(label: "Opacity", value: styleBinding(model, \.insetAlpha), range: 0...1)
            }
            Group2(title: "Shadow") {
                LabeledSlider(label: "Intensity", value: styleBinding(model, \.shadowIntensity), range: 0...1)
                LabeledSlider(label: "Angle", value: styleBinding(model, \.shadowAngle), range: 0...360, format: "%.0f", suffix: "°")
                LabeledSlider(label: "Distance", value: styleBinding(model, \.shadowDistance), range: 0...80, format: "%.0f")
                LabeledSlider(label: "Blur", value: styleBinding(model, \.shadowBlur), range: 0...120, format: "%.0f")
            }
            Group2(title: "Crop recording") {
                RectEditorView(image: frame, aspect: aspect, rect: Binding(
                    get: { typedCrop ?? style.cropRect },
                    set: { r in model.updateStyle("crop") { $0.cropRect = r } }
                ), commitWhileDragging: false, lockAspect: lockRatio, onDraft: { liveCrop = $0; model.previewCrop($0) })
                // While a side or corner is dragged the numbers follow the box live.
                // Typing (or ↑/↓) in them moves the box at once and the main preview with it; the project
                // changes when the number is applied.
                CropPixelFields(rect: liveCrop ?? style.cropRect, size: model.renderState.recordingSize, lockRatio: lockRatio,
                                onDraft: { typedCrop = $0; if $0 == nil { model.previewCrop(nil) } },
                                onPreview: { model.previewCrop($0) }) { r in
                    model.updateStyle("crop") { $0.cropRect = r }
                }
                HStack {
                    Menu("Ratio") {
                        ForEach(CropPixelFields.ratios, id: \.title) { ratio in
                            Button(ratio.title) {
                                lockRatio = true
                                model.updateStyle {
                                    $0.cropRect = CropPixelFields.fit(ratio: ratio.value, around: style.cropRect, size: model.renderState.recordingSize)
                                }
                            }
                        }
                    }
                    .fixedSize()
                    Toggle(isOn: $lockRatio) {
                        Label("Lock ratio", symbol: lockRatio ? "lock.fill" : "lock.open")
                    }
                    .toggleStyle(.button)
                    .tip("Keep the crop's shape while you drag a side or corner or type W/H")
                    Spacer()
                    Button("Reset crop") { model.updateStyle { $0.cropRect = CGRect(x: 0, y: 0, width: 1, height: 1) } }
                        .disabled(style.cropRect == CGRect(x: 0, y: 0, width: 1, height: 1))
                }
                Text(lockRatio
                     ? "Drag a side or corner; the shape stays. ⌥ crops both sides evenly."
                     : "Drag a side or corner. ⇧ keeps the shape, ⌥ crops both sides evenly.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task {
            frame = await FrameGrabber(url: model.folder.appendingPathComponent(model.project.screenFileName)).frame(at: min(1, model.project.duration / 2))
        }
    }

    private var aspect: CGFloat {
        let s = model.renderState.recordingSize
        return s.height > 0 ? s.width / s.height : 16 / 9
    }
}

// MARK: - Cursor

private struct CursorInspector: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        let style = model.project.style
        Group {
            if model.events.isEmpty {
                Text("This video has no separate cursor to change; any cursor you see is part of the picture. These settings work on recordings of your Mac’s screen.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Toggle("Hide cursor", isOn: styleBinding(model, \.hideCursor))
            Group2(title: "Appearance") {
                Picker("Style", selection: styleBinding(model, \.cursorStyle)) {
                    ForEach(CursorStyle.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if style.cursorStyle.usesColor {
                    ColorPicker("Cursor color", selection: styleColorBinding(model, \.cursorColorHex))
                }
                LabeledSlider(label: "Size", value: styleBinding(model, \.cursorSize), range: 0.5...5, format: "%.1fx")
                LabeledSlider(label: "Tilt on move", value: styleBinding(model, \.cursorTilt), range: 0...1)
                LabeledSlider(label: "Motion blur", value: styleBinding(model, \.motionBlurCursor), range: 0...1)
            }
            Group2(title: "Size changes") {
                ForEach(model.project.cursorSizes.sorted { $0.start < $1.start }) { range in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("\(formatTime(model.renderState.clipMap.outputTimeClamped(atSource: range.start), tenths: true)) – \(formatTime(model.renderState.clipMap.outputTimeClamped(atSource: range.end), tenths: true))")
                                .font(.callout.monospacedDigit())
                            Spacer()
                            Button { model.deleteCursorSize(range.id) } label: { symbolImage("minus.circle") }
                                .buttonStyle(.borderless)
                                .tip("Remove this size change")
                        }
                        LabeledSlider(label: "Size", value: Binding(get: { range.scale }, set: { v in model.updateCursorSize(range.id) { $0.scale = v } }),
                                      range: 0.3...4, format: "%.1fx")
                        LabeledSlider(label: "Length", value: Binding(get: { range.end - range.start }, set: { v in model.updateCursorSize(range.id) { $0.end = $0.start + v } }),
                                      range: 0.5...20, format: "%.1f", suffix: "s")
                    }
                }
                Button("Add size change at playhead") { model.addCursorSize() }
                Text("Makes the cursor bigger or smaller for part of the video.").font(.caption).foregroundStyle(.secondary)
            }
            Group2(title: "Movement") {
                Toggle("Smooth movement", isOn: styleBinding(model, \.smoothCursor))
                if style.smoothCursor {
                    springPicker(binding: styleBinding(model, \.cursorSpring), presets: SpringConfig.cursorPresets)
                }
                Toggle("Remove cursor shake", isOn: styleBinding(model, \.removeCursorShake))
                Toggle("Hide when idle", isOn: styleBinding(model, \.hideIdleCursor))
                if style.hideIdleCursor {
                    LabeledSlider(label: "After", value: styleBinding(model, \.idleCursorDelay), range: 0.5...10, format: "%.1f", suffix: "s")
                }
                Toggle("Return to start at end (loop)", isOn: styleBinding(model, \.loopCursorAtEnd))
            }
            Group2(title: "Clicks") {
                Picker("Effect", selection: styleBinding(model, \.clickEffect)) {
                    ForEach(ClickEffect.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if style.clickEffect.ripple {
                    ColorPicker("Ripple color", selection: styleColorBinding(model, \.rippleColorHex))
                }
                Toggle("Click sound", isOn: styleBinding(model, \.clickSound))
                if style.clickSound {
                    LabeledSlider(label: "Volume", value: styleBinding(model, \.clickSoundVolume), range: 0...1)
                }
            }
        }
    }
}

@MainActor
private func springPicker(binding: Binding<SpringConfig>, presets: [(String, SpringConfig)]) -> some View {
    VStack(alignment: .leading, spacing: 6) {
        Picker("Feel", selection: Binding(
            get: { presets.first(where: { $0.1 == binding.wrappedValue })?.0 ?? "Custom" },
            set: { name in if let p = presets.first(where: { $0.0 == name }) { binding.wrappedValue = p.1 } }
        )) {
            ForEach(presets, id: \.0) { Text($0.0).tag($0.0) }
            Text("Custom").tag("Custom")
        }
        DisclosureGroup("Spring physics") {
            LabeledSlider(label: "Stiffness", value: Binding(get: { binding.wrappedValue.stiffness }, set: { binding.wrappedValue.stiffness = $0 }), range: 20...1200, format: "%.0f")
            LabeledSlider(label: "Damping", value: Binding(get: { binding.wrappedValue.damping }, set: { binding.wrappedValue.damping = $0 }), range: 2...150, format: "%.0f")
            LabeledSlider(label: "Mass", value: Binding(get: { binding.wrappedValue.mass }, set: { binding.wrappedValue.mass = $0 }), range: 0.2...8, format: "%.1f")
        }
        .font(.callout)
    }
}

// MARK: - Zoom

private struct ZoomInspector: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        Group {
            Group2(title: "Zooms") {
                Text("\(model.project.zoomRanges.count) zoom\(model.project.zoomRanges.count == 1 ? "" : "s") in this project. Click the purple track on the timeline to add one; select one to edit it.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Regenerate from clicks") { model.regenerateAutoZooms() }.disabled(model.events.isEmpty)
                    Button("Remove all", role: .destructive) { model.removeAllZooms() }
                        .disabled(model.project.zoomRanges.isEmpty)
                }
                LabeledSlider(label: "Default zoom", value: styleBinding(model, \.defaultZoom), range: 1.2...5, format: "%.1fx")
                Toggle("Always keep zoomed in", isOn: styleBinding(model, \.alwaysKeepZoomedIn))
                Toggle("Zoom the whole scene", isOn: styleBinding(model, \.zoomWholeScene))
                    .help("On: the background, frame and recording zoom together. Off: only the recording zooms, inside its frame.")
                LabeledSlider(label: "Follow margin", value: styleBinding(model, \.followEdgeMargin), range: 0...0.45)
            }
            Group2(title: "Camera movement") {
                springPicker(binding: styleBinding(model, \.zoomSpring), presets: SpringConfig.cameraPresets)
            }
            Group2(title: "Motion blur") {
                LabeledSlider(label: "Panning", value: styleBinding(model, \.motionBlurPan), range: 0...1)
                LabeledSlider(label: "Zooming", value: styleBinding(model, \.motionBlurZoom), range: 0...1)
                LabeledSlider(label: "Cursor", value: styleBinding(model, \.motionBlurCursor), range: 0...1)
            }
        }
    }
}

// MARK: - Camera

private struct CameraInspector: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        let style = model.project.style
        Group {
            if !model.project.hasCameraVideo {
                Text("This recording has no camera video. Pick a camera in the recording bar before recording to add a camera bubble.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Section {
                    Toggle("Show camera", isOn: Binding(get: { !style.hideCamera }, set: { v in model.updateStyle { $0.hideCamera = !v } }))
                } footer: {
                    if style.hideCamera {
                        Label("The camera is hidden, so the settings below have no effect until you show it again.", symbol: "eye.slash")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                }
                Group2(title: "Position") {
                    Picker("Corner", selection: Binding(
                        get: { style.cameraCorner },
                        set: { v in model.updateStyle { $0.cameraCorner = v } }
                    )) {
                        symbolImage("arrow.up.left").help("Top left").tag(CameraCorner.topLeft)
                        symbolImage("arrow.up.right").help("Top right").tag(CameraCorner.topRight)
                        symbolImage("arrow.down.left").help("Bottom left").tag(CameraCorner.bottomLeft)
                        symbolImage("arrow.down.right").help("Bottom right").tag(CameraCorner.bottomRight)
                        Text("Custom").tag(CameraCorner.custom)
                    }
                    .pickerStyle(.segmented)
                    .tip("Corner the camera sits in, or Custom to place it yourself")
                    if style.cameraCorner == .custom {
                        LabeledSlider(label: "Horizontal", value: styleBinding(model, \.cameraCustomX), range: 0...1)
                        LabeledSlider(label: "Vertical", value: styleBinding(model, \.cameraCustomY), range: 0...1)
                    }
                }
                .disabled(style.hideCamera)
                Group2(title: "Shape") {
                    LabeledSlider(label: "Size", value: styleBinding(model, \.cameraSize), range: 0.1...0.6)
                    LabeledSlider(label: "Roundness", value: styleBinding(model, \.cameraRoundness), range: 0...1)
                    Picker("Aspect", selection: styleBinding(model, \.cameraAspect)) {
                        ForEach(CameraAspect.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    LabeledSlider(label: "Shadow", value: styleBinding(model, \.cameraShadow), range: 0...1)
                    LabeledSlider(label: "Border", value: styleBinding(model, \.cameraBorderWidth), range: 0...16, format: "%.0f")
                        .disabled(style.cameraRemoveBackground)
                        .help(style.cameraRemoveBackground ? "Borders don't apply when the background is removed" : "")
                    if style.cameraBorderWidth > 0 && !style.cameraRemoveBackground {
                        ColorPicker("Border colour", selection: styleColorBinding(model, \.cameraBorderColorHex), supportsOpacity: false)
                    }
                }
                .disabled(style.hideCamera)
                Group2(title: "Behavior") {
                    Toggle("Mirror", isOn: styleBinding(model, \.mirrorCamera))
                    Toggle("Resize with zooms", isOn: styleBinding(model, \.cameraResizesWithZoom))
                        .help("Off: the camera keeps its size while the screen zooms in and out")
                    if style.cameraResizesWithZoom {
                        LabeledSlider(label: "Size when zoomed", value: styleBinding(model, \.cameraScaleDuringZoom), range: 0.3...1.2, format: "%.1fx")
                    }
                    Toggle("Auto-frame (keep face centred)", isOn: styleBinding(model, \.cameraAutoFrame))
                    LabeledSlider(label: "Camera zoom", value: styleBinding(model, \.cameraZoom), range: 1...2.5, format: "%.1fx")
                    Picker("Background", selection: Binding(
                        get: { CameraBackgroundMode(style) },
                        set: { mode in model.updateStyle { mode.apply(to: &$0) } }
                    )) {
                        ForEach(CameraBackgroundMode.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .help("Blur the room behind you, or cut yourself out of it. Done on this Mac.")
                    if CameraBackgroundMode(style) == .blur {
                        LabeledSlider(label: "Background blur", value: styleBinding(model, \.cameraBackgroundBlur), range: 0.05...1)
                    }
                    if style.cameraRemoveBackground {
                        Text("Shows just you, trimmed to the camera shape. The shadow follows your outline; the border is off.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(style.hideCamera)
                Group2(title: "Layouts") {
                    Text("Switch layout for part of the video:").font(.callout).foregroundStyle(.secondary)
                    HStack {
                        ForEach(LayoutKind.allCases, id: \.self) { kind in
                            Button(kind.label) { model.addLayout(kind: kind) }.controlSize(.small)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Audio

private struct AudioInspector: View {
    @ObservedObject var model: EditorModel
    @State private var silenceThreshold: Double = -38
    @State private var silenceMin: Double = 1.0
    @State private var typingFactor: Double = 3

    var body: some View {
        let style = model.project.style
        Group {
            LabeledSlider(label: "Master volume", value: styleBinding(model, \.masterVolume), range: 0...2)
            if model.project.hasMicrophone {
                Group2(title: "Microphone") {
                    Toggle("Mute", isOn: styleBinding(model, \.muteMicrophone))
                    LabeledSlider(label: "Volume", value: styleBinding(model, \.microphoneVolume), range: 0...2)
                    Toggle("Improve audio (EQ, noise gate, leveling)", isOn: Binding(get: { style.improveMicrophone }, set: { model.setImproveMicrophone($0) }))
                }
            }
            if model.project.hasSystemAudio {
                Group2(title: "System audio") {
                    Toggle("Mute", isOn: styleBinding(model, \.muteSystemAudio))
                    LabeledSlider(label: "Volume", value: styleBinding(model, \.systemAudioVolume), range: 0...2)
                }
            }
            Group2(title: "Background music") {
                HStack {
                    Text(style.backgroundMusicPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "None")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.audio]
                        if panel.runModal() == .OK, let url = panel.url {
                            model.setBackgroundMusic(url)
                        }
                    }
                    if style.backgroundMusicPath != nil {
                        Button { model.updateStyle { $0.backgroundMusicPath = nil } } label: { symbolImage("xmark.circle.fill") }
                            .buttonStyle(.borderless)
                            .tip("Remove the music")
                    }
                }
                if style.backgroundMusicPath != nil {
                    Toggle("Mute", isOn: styleBinding(model, \.muteBackgroundMusic))
                    LabeledSlider(label: "Volume", value: styleBinding(model, \.backgroundMusicVolume), range: 0...1)
                    Toggle("Quieter when someone speaks", isOn: styleBinding(model, \.duckMusic))
                        .help("Follows the microphone, or the recording's own sound when there is no microphone")
                    if style.duckMusic {
                        LabeledSlider(label: "Lower by", value: styleBinding(model, \.duckMusicBy), range: 3...30, format: "%.0f", suffix: "dB")
                    }
                }
            }
            Group2(title: "Click sounds") {
                Toggle("Play a click on every mouse click", isOn: styleBinding(model, \.clickSound))
                if style.clickSound {
                    LabeledSlider(label: "Volume", value: styleBinding(model, \.clickSoundVolume), range: 0...1)
                }
            }
            Group2(title: "Smart edits") {
                Text("Remove silences").font(.callout.weight(.medium))
                LabeledSlider(label: "Threshold", value: $silenceThreshold, range: -60 ... -20, format: "%.0f", suffix: "dB")
                LabeledSlider(label: "Longer than", value: $silenceMin, range: 0.4...4, format: "%.1f", suffix: "s")
                Button("Cut silent parts") { model.removeSilences(thresholdDb: silenceThreshold, minDuration: silenceMin) }
                    .disabled(model.waveform.isEmpty)
                Divider()
                Text("Speed up typing").font(.callout.weight(.medium))
                LabeledSlider(label: "Speed", value: $typingFactor, range: 1.5...8, format: "%.1fx")
                Button("Speed up typing segments") { model.speedUpTyping(factor: typingFactor) }
                Divider()
                Text("Remove filler words").font(.callout.weight(.medium))
                Button("Cut “um”, “uh” and similar") { model.removeFillerWords() }
                    .disabled(!model.project.captions.contains { $0.words != nil })
                Text("Uses the transcript (Captions tab).").font(.caption).foregroundStyle(.secondary)
                Divider()
                Button("Restore all cut/sped-up parts") { model.resetCuts() }
                    .disabled(model.project.clips.count == 1 && model.project.clips.first?.speed == 1)
            }
        }
    }
}

// MARK: - Captions & keystrokes

/// The speech model's download, and the spoken language once it is there.
private struct WhisperControls: View {
    @ObservedObject private var whisper = WhisperModel.shared
    @AppStorage("captionLanguage") private var language = "auto"

    var body: some View {
        if let progress = whisper.progress {
            HStack {
                ProgressView(value: progress) { Text("Downloading the speech model… \(Int(progress * 100))%").font(.caption) }
                Button("Cancel") { whisper.cancel() }
            }
        } else if whisper.installed {
            HStack {
                Picker("Spoken language", selection: $language) {
                    Text("Detect automatically").tag("auto")
                    Divider()
                    ForEach(WhisperTranscriber.languages, id: \.code) { Text($0.name).tag($0.code) }
                }
                Button { confirmRemove() } label: { symbolImage("trash") }
                    .buttonStyle(.borderless)
                    .tip("Remove the downloaded speech model (264 MB)")
            }
            Text("Made with the Whisper speech model. Your audio stays on this Mac.").font(.caption).foregroundStyle(.secondary)
        } else {
            Button("Get better captions (264 MB download)") { whisper.download() }
                .help("Downloads the Whisper speech model once. It knows 99 languages and works offline.")
            Text("Until then captions use Apple's speech recognition. With the model, they are made on this Mac in 99 languages and work offline.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let error = whisper.error { Text(error).font(.caption).foregroundStyle(.red) }
    }

    private func confirmRemove() {
        let alert = NSAlert()
        alert.messageText = "Remove the speech model?"
        alert.informativeText = "This frees 264 MB. Captions you already made stay. New ones use Apple's speech recognition until you download the model again."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { whisper.remove() }
    }
}

private struct CaptionsInspector: View {
    @ObservedObject var model: EditorModel
    @State private var showTranscript = false
    @State private var aiTask: AIAssistant.Task?

    var body: some View {
        let style = model.project.style
        let hasWords = model.project.captions.contains { $0.words != nil }
        Group {
            Group2(title: "Captions") {
                Toggle("Show captions", isOn: styleBinding(model, \.showCaptions))
                HStack {
                    Button(model.project.captions.isEmpty ? "Generate captions" : "Regenerate") { model.generateCaptions() }
                        .disabled(!(model.project.hasMicrophone || model.project.hasSystemAudio) || model.busyMessage != nil)
                    if !model.project.captions.isEmpty {
                        Button("Clear", role: .destructive) { model.clearCaptions() }
                    }
                }
                HStack {
                    Button { model.addCaption() } label: { Label("Add caption", symbol: "plus") }
                        .help("Adds a caption at the playhead; type its text below and drag its edges on the timeline")
                    Button("Import SRT/VTT…") { importCaptionFile() }
                }
                if !model.project.captions.isEmpty {
                    HStack {
                        Button("Save SRT…") { saveCaptionFile(.srt) }
                        Button("Save WebVTT…") { saveCaptionFile(.vtt) }
                    }
                }
                WhisperControls()
            }
            if style.showCaptions { CaptionStyleSection(model: model) }
            if !model.project.captions.isEmpty {
                Group2(title: "Caption text") {
                    ForEach(model.project.captions) { caption in
                        HStack(alignment: .top, spacing: 6) {
                            Text(formatTime(model.renderState.clipMap.outputTimeClamped(atSource: caption.start), tenths: false))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .frame(width: 34, alignment: .leading)
                                .onTapGesture { model.seek(to: model.renderState.clipMap.outputTimeClamped(atSource: caption.start)) }
                            TextField("", text: Binding(get: { caption.text }, set: { model.updateCaption(caption.id, text: $0) }), axis: .vertical)
                                .textFieldStyle(.plain)
                                .font(.callout)
                                .labelsHidden()
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button { model.deleteCaption(caption.id) } label: { symbolImage("minus.circle") }
                                .buttonStyle(.borderless)
                                .tip("Delete this caption")
                        }
                        .padding(4)
                        .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(model.selection == .caption(caption.id) ? Theme.accent.opacity(0.15) : .clear))
                    }
                }
            }
            // Needs word timings, which only generated captions have.
            if hasWords {
                Group2(title: "Transcript") {
                    Button("Edit video by transcript…") { showTranscript = true }
                    Button("Remove filler words (um, uh…)") { model.removeFillerWords() }
                }
            }
            if !model.project.captions.isEmpty {
                Group2(title: "Write with Apple Intelligence") {
                    ForEach(AIAssistant.Task.allCases) { task in
                        Button { aiTask = task } label: { Label("\(task.label)…", symbol: task.icon) }
                    }
                    Text(AIAssistant.unavailableReason ?? "Runs on this Mac from the transcript; nothing is uploaded.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Group2(title: "Keyboard shortcuts") {
                Toggle("Show pressed shortcuts", isOn: styleBinding(model, \.showShortcuts))
                if style.showShortcuts {
                    Toggle("Include regular typing", isOn: styleBinding(model, \.shortcutsSingleLetters))
                    LabeledSlider(label: "Size", value: styleBinding(model, \.shortcutsSize), range: 0.5...2.5, format: "%.1fx")
                }
                if !model.events.contains(where: { $0.kind == .keyDown }) {
                    Text("No keystrokes were recorded (enable “Record keystrokes” in Settings).").font(.caption).foregroundStyle(.secondary)
                }
            }
            Group2(title: "Text, arrows and images") {
                HStack {
                    Button("Text") { model.addText() }
                    Button("Arrow") { model.addArrow() }
                    Button("Image…") { model.chooseAnnotationImage() }
                }
                .controlSize(.small)
            }
            Group2(title: "Masks") {
                Text("Blur, pixelate, cover or spotlight part of the screen:").font(.callout).foregroundStyle(.secondary)
                HStack {
                    ForEach(MaskKind.allCases, id: \.self) { kind in
                        Button(kind.label) { model.addMask(kind: kind) }.controlSize(.small)
                    }
                }
            }
        }
        .sheet(isPresented: $showTranscript) { TranscriptView(model: model, isPresented: $showTranscript) }
        // Dev hook: TAKESHOT_TEST_TRANSCRIPT_SHEET=1 opens the transcript with the captions tab.
        .onAppear { if ProcessInfo.processInfo.environment["TAKESHOT_TEST_TRANSCRIPT_SHEET"] == "1" { showTranscript = true } }
        .sheet(item: $aiTask) { task in
            AIResultView(task: task, state: model.renderState, projectName: model.project.name,
                         isPresented: Binding(get: { aiTask != nil }, set: { if !$0 { aiTask = nil } }))
        }
    }

    private func importCaptionFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var replacing = false
        if !model.project.captions.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Replace the current captions?"
            alert.informativeText = "The file's captions can replace the ones you have, or be added to them."
            alert.addButton(withTitle: "Replace")
            alert.addButton(withTitle: "Add to them")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: replacing = true
            case .alertSecondButtonReturn: replacing = false
            default: return
            }
        }
        do { try model.importCaptions(from: url, replacing: replacing) } catch { model.errorMessage = error.localizedDescription }
    }

    private func saveCaptionFile(_ format: CaptionFileFormat) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(model.project.name).\(format.rawValue)"
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = CaptionFiles.text(CaptionFiles.cues(state: model.renderState), format: format)
        do { try text.write(to: url, atomically: true, encoding: .utf8) } catch { model.errorMessage = error.localizedDescription }
    }
}

// MARK: - Title cards

/// Font, background and colours shared by the intro and outro cards.
struct TitleCardStyleControls: View {
    @ObservedObject var model: EditorModel
    @State private var families: [String] = []

    var body: some View {
        let style = model.project.style
        Picker("Font", selection: styleBinding(model, \.brandFontName)) {
            Text("System").tag("")
            if !style.brandFontName.isEmpty, !families.contains(style.brandFontName) {
                Text(style.brandFontName).tag(style.brandFontName) // saved font that isn't installed here
            }
            Divider()
            ForEach(families, id: \.self) { Text($0).tag($0) }
        }
        .onAppear { if families.isEmpty { families = BrandFont.families } }
        Picker("Background", selection: styleBinding(model, \.titleCardBackground)) {
            ForEach(TitleCardBackground.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        switch style.titleCardBackground {
        case .color:
            EmptyView()
        case .image:
            fileRow(style.titleCardImagePath, types: [.image], tip: "Choose the card's background picture") { p in model.updateStyle { $0.titleCardImagePath = p } }
        case .video:
            fileRow(style.titleCardVideoPath, types: [.movie], tip: "Choose the card's background video (muted, plays from its start)") { p in model.updateStyle { $0.titleCardVideoPath = p } }
        }
        ColorPicker(style.titleCardBackground == .color ? "Background colour" : "Colour behind", selection: styleColorBinding(model, \.titleCardColorHex))
        ColorPicker("Text", selection: styleColorBinding(model, \.titleCardTextHex))
        Toggle("Show logo on cards", isOn: styleBinding(model, \.titleCardShowsLogo))
        if style.titleCardLogoPlacement != nil || style.titleCardTitlePlacement != nil || style.titleCardSubtitlePlacement != nil {
            Button("Centre logo and text again") {
                model.updateStyle { s in TitleCardPart.allCases.forEach { s.setCardPlacement($0, nil) } }
            }
        }
    }

    private func fileRow(_ path: String?, types: [UTType], tip: String, set: @escaping (String?) -> Void) -> some View {
        HStack {
            Text(path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "None")
                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            Spacer()
            Button("Choose…") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = types
                if panel.runModal() == .OK, let url = panel.url { set(url.path) }
            }
            .tip(tip)
            if path != nil {
                Button { set(nil) } label: { symbolImage("xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .tip("Remove it")
            }
        }
    }
}

/// Shown when a card is selected on the timeline.
struct TitleCardInspector: View {
    @ObservedObject var model: EditorModel
    let kind: TitleCardKind

    var body: some View {
        let intro = kind == .intro
        Section {
            Label(kind.label, symbol: "textformat").font(.headline)
            TextField("Title", text: styleBinding(model, intro ? \.introTitle : \.outroTitle))
            TextField("Subtitle", text: styleBinding(model, intro ? \.introSubtitle : \.outroSubtitle))
            LabeledSlider(label: "Length", value: Binding(get: { model.project.style.cardDuration(kind) },
                                                          set: { model.setCardLength(kind, $0, coalesce: "card-length") }),
                          range: 0.5...15, format: "%.1f", suffix: "s")
            Text("Drag the logo, title or subtitle on the preview to move it; drag its corner to resize it.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Section("Look (both cards)") {
            TitleCardStyleControls(model: model)
        }
        Section {
            Button("Remove \(kind == .intro ? "intro" : "outro") card", role: .destructive) { model.deleteSelected() }
        }
    }
}

// MARK: - Brand

private struct BrandInspector: View {
    @ObservedObject var model: EditorModel
    @State private var kits = BrandStore.names()
    @State private var savingName = ""
    @State private var showSave = false

    var body: some View {
        let style = model.project.style
        Group {
            Group2(title: "Brand kits") {
                if kits.isEmpty {
                    Text("Save your logo, colours and title cards as a kit to reuse them in other recordings.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(kits, id: \.self) { name in
                        HStack {
                            Text(name).lineLimit(1)
                            Spacer()
                            Button("Apply") { model.applyBrand(name) }
                            Button { BrandStore.delete(name: name); kits = BrandStore.names() } label: { symbolImage("trash") }
                                .buttonStyle(.borderless)
                                .tip("Delete this brand kit")
                        }
                    }
                }
                Button("Save current brand as kit…") { savingName = ""; showSave = true }
            }
            Group2(title: "Logo") {
                HStack {
                    Text(style.logoPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "None")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.image]
                        if panel.runModal() == .OK, let url = panel.url {
                            model.updateStyle { $0.logoPath = url.path }
                        }
                    }
                    if style.logoPath != nil {
                        Button { model.updateStyle { $0.logoPath = nil } } label: { symbolImage("xmark.circle.fill") }
                            .buttonStyle(.borderless)
                            .tip("Remove the logo")
                    }
                }
                if style.logoPath != nil {
                    Picker("Corner", selection: styleBinding(model, \.logoCorner)) {
                        ForEach(CameraCorner.allCases.filter { $0 != .custom }, id: \.self) { Text($0.label).tag($0) }
                    }
                    LabeledSlider(label: "Size", value: styleBinding(model, \.logoSize), range: 0.04...0.4)
                    LabeledSlider(label: "Opacity", value: styleBinding(model, \.logoOpacity), range: 0...1)
                }
            }
            Group2(title: "Intro card") {
                TextField("Title", text: styleBinding(model, \.introTitle))
                TextField("Subtitle", text: styleBinding(model, \.introSubtitle))
                LabeledSlider(label: "Length", value: styleBinding(model, \.introDuration), range: 0.5...15, format: "%.1f", suffix: "s")
            }
            Group2(title: "Outro card") {
                TextField("Title", text: styleBinding(model, \.outroTitle))
                TextField("Subtitle", text: styleBinding(model, \.outroSubtitle))
                LabeledSlider(label: "Length", value: styleBinding(model, \.outroDuration), range: 0.5...15, format: "%.1f", suffix: "s")
            }
            Group2(title: "Card style") {
                TitleCardStyleControls(model: model)
                Text("Cards add their own time before and after the video, then fade into and out of it. Leave a title empty for no card. They also show on the timeline, where you can drag their length, and on the paused preview, where you can move and resize the logo, title and subtitle.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .alert("Save brand kit", isPresented: $showSave) {
            TextField("Name", text: $savingName)
            Button("Save") {
                let name = savingName.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { BrandStore.save(style: model.project.style, name: name); kits = BrandStore.names() }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

// MARK: - Selection

/// The zoom level while its slider is dragged, for the target picker only. A plain reference held
/// in `@State` so changing it redraws just the picker, not the whole inspector form (redrawing the
/// form on every drag step made it flicker; see `EditorModel.setLiveEditing`).
final class LiveZoomScale: ObservableObject {
    @Published private(set) var id: UUID?
    @Published private(set) var value: Double?
    func update(id: UUID, value: Double) {
        if self.id != id { self.id = id }
        if self.value != value { self.value = value }
    }
    func value(for id: UUID) -> Double? { self.id == id ? value : nil }
}

/// The manual zoom target picker, sized by the live zoom level when the slider is being dragged.
private struct ZoomTargetPicker: View {
    @ObservedObject var live: LiveZoomScale
    let zoomID: UUID
    let scale: Double
    let image: CGImage?
    let aspect: CGFloat
    @Binding var point: CGPoint
    let onEditingBegan: () -> Void

    var body: some View {
        PointPickerView(image: image, aspect: aspect, point: $point,
                        zoomScale: live.value(for: zoomID) ?? scale, onEditingBegan: onEditingBegan)
            // Once the level is published, the project's value is the truth again (undo, other zooms).
            .onChange(of: scale) { s in live.update(id: zoomID, value: s) }
    }
}

private struct SelectionInspector: View {
    @ObservedObject var model: EditorModel
    @State private var frame: CGImage?
    @State private var frameTime: Double = -1
    @State private var liveZoomScale = LiveZoomScale()

    var body: some View {
        Group {
            if model.multiSelection.count > 1 {
                Section {
                    Label("\(model.multiSelection.count) items selected", symbol: "square.stack.3d.up")
                        .font(.headline)
                    Text("Drag one of them on the timeline to move the group (zooms, masks and layouts move together), or delete them all. Shift-click an item to add or remove it.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Delete \(model.multiSelection.count) items", role: .destructive) { model.deleteSelected() }
                }
            } else {
            switch model.selection {
            case .clip(let id):
                if let clip = model.project.clips.first(where: { $0.id == id }) { clipEditor(clip) }
            case .zoom(let id):
                if let zoom = model.project.zoomRanges.first(where: { $0.id == id }) { zoomEditor(zoom) }
            case .mask(let id):
                if let mask = model.project.masks.first(where: { $0.id == id }) { maskEditor(mask) }
            case .layout(let id):
                if let layout = model.project.layouts.first(where: { $0.id == id }) { layoutEditor(layout) }
            case .caption(let id):
                if let caption = model.project.captions.first(where: { $0.id == id }) {
                    TextField("Caption", text: Binding(get: { caption.text }, set: { model.updateCaption(caption.id, text: $0) }), axis: .vertical)
                    Button("Delete caption", role: .destructive) { model.deleteCaption(caption.id) }
                }
            case .annotation(let id):
                if let a = model.project.annotations.first(where: { $0.id == id }) {
                    Section {
                        AnnotationInspector(model: model, annotation: a)
                        timeRangeFields(start: a.start, end: a.end) { s, e in model.updateAnnotation(id, coalesce: "times") { $0.start = s; $0.end = e } }
                    }
                }
            case .card(let kind):
                if model.project.style.hasCard(kind) { TitleCardInspector(model: model, kind: kind) }
            case nil:
                Text("Select something on the timeline (a segment, zoom, text, mask, layout, caption or card) to edit it here.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            }
        }
    }

    private var aspect: CGFloat {
        let s = model.renderState.recordingSize
        return s.height > 0 ? s.width / s.height : 16 / 9
    }

    private func loadFrame(at s: Double) {
        guard abs(s - frameTime) > 0.25 else { return }
        frameTime = s
        let url = model.folder.appendingPathComponent(model.project.screenFileName)
        Task { frame = await FrameGrabber(url: url).frame(at: s) }
    }

    private func clipEditor(_ clip: Clip) -> some View {
        Section {
            Text("Segment · \(formatTime(clip.sourceStart)) – \(formatTime(clip.sourceEnd)) of recording").font(.callout).foregroundStyle(.secondary)
            Picker("Speed", selection: Binding(get: { clip.speed }, set: { v in model.updateClip(clip.id) { $0.speed = v } })) {
                ForEach([0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 3, 4, 6, 8], id: \.self) { Text(String(format: "%gx", $0)).tag($0) }
            }
            LabeledSlider(label: "Volume", value: Binding(get: { clip.volume }, set: { v in model.updateClip(clip.id, coalesce: "vol") { $0.volume = v } }), range: 0...2)
            Toggle("Hide cursor in this segment", isOn: Binding(get: { clip.hideCursor }, set: { v in model.updateClip(clip.id) { $0.hideCursor = v } }))
            HStack {
                Button("Split at playhead") { model.splitAtPlayhead() }
                Button("Delete segment", role: .destructive) { model.deleteClip(clip.id) }
                    .disabled(model.project.clips.count < 2)
            }
        }
    }

    private func zoomEditor(_ zoom: ZoomRange) -> some View {
        Section {
            LabeledSlider(label: "Zoom level", value: Binding(get: { zoom.scale }, set: { v in
                // The target picker below follows the level while the slider is dragged (the
                // project is only published on release); the main preview shows this zoom.
                liveZoomScale.update(id: zoom.id, value: v)
                model.showZoomInPreview(zoom.id)
                model.updateZoom(zoom.id, coalesce: "scale") { $0.scale = v }
            }), range: 1...5, format: "%.2fx")
            LabeledSlider(label: "Zoom blur", value: Binding(
                get: { zoom.zoomBlur ?? model.project.style.motionBlurZoom },
                set: { v in model.updateZoom(zoom.id, coalesce: "zoomBlur") { $0.zoomBlur = v } }), range: 0...1)
                .help("Blur while zooming in and out, for this zoom")
            LabeledSlider(label: "Motion blur", value: Binding(
                get: { zoom.motionBlur ?? model.project.style.motionBlurPan },
                set: { v in model.updateZoom(zoom.id, coalesce: "motionBlur") { $0.motionBlur = v } }), range: 0...1)
                .help("Blur while the camera moves to follow you, for this zoom")
            if zoom.zoomBlur != nil || zoom.motionBlur != nil {
                HStack {
                    Button("Reset to defaults") { model.updateZoom(zoom.id) { $0.zoomBlur = nil; $0.motionBlur = nil } }
                    Button("Use for all zooms") { model.useBlurForAllZooms(zoom.id) }
                        .help("Makes these the project's defaults (saved with presets) and applies them to every zoom")
                }
                .controlSize(.small)
            }
            Picker("Focus", selection: Binding(get: { zoom.mode }, set: { v in model.updateZoom(zoom.id) { $0.mode = v } })) {
                ForEach(ZoomMode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            if zoom.mode == .manual {
                Text("Drag to choose the zoom target:").font(.callout).foregroundStyle(.secondary)
                ZoomTargetPicker(live: liveZoomScale, zoomID: zoom.id, scale: zoom.scale, image: frame, aspect: aspect, point: Binding(
                    get: { zoom.target },
                    set: { p in model.updateZoom(zoom.id, coalesce: "target") { $0.targetX = p.x; $0.targetY = p.y } }
                ), onEditingBegan: { model.showZoomInPreview(zoom.id) })
                .onAppear { loadFrame(at: zoom.start) }
            }
            Toggle("Instant (no animation)", isOn: Binding(get: { zoom.instant }, set: { v in model.updateZoom(zoom.id) { $0.instant = v } }))
            Toggle("Disabled", isOn: Binding(get: { zoom.disabled }, set: { v in model.updateZoom(zoom.id) { $0.disabled = v } }))
            timeRangeFields(start: zoom.start, end: zoom.end) { s, e in model.updateZoom(zoom.id, coalesce: "times") { $0.start = s; $0.end = e } }
            Button("Delete zoom", role: .destructive) { model.deleteZoom(zoom.id) }
        }
    }

    private func maskEditor(_ mask: MaskRange) -> some View {
        Section {
            Picker("Type", selection: Binding(get: { mask.kind }, set: { v in model.updateMask(mask.id) { $0.kind = v } })) {
                ForEach(MaskKind.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            if mask.kind == .solid {
                ColorPicker("Colour", selection: Binding(get: { Color(hex: mask.colorHex ?? "000000") }, set: { v in model.updateMask(mask.id, coalesce: "color") { $0.colorHex = v.toHex() } }), supportsOpacity: false)
                Text("Nothing under a solid cover can be read in the exported video. Best for passwords and keys.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                LabeledSlider(label: "Strength", value: Binding(get: { mask.intensity }, set: { v in model.updateMask(mask.id, coalesce: "int") { $0.intensity = v } }), range: 0...1)
            }
            Text("Drag it on the preview to move it, or a corner to resize it.").font(.caption).foregroundStyle(.secondary)
                .onAppear { model.showMaskInPreview(mask.id) }
            timeRangeFields(start: mask.start, end: mask.end) { s, e in model.updateMask(mask.id, coalesce: "times") { $0.start = s; $0.end = e } }
            Button("Delete mask", role: .destructive) { model.deleteMask(mask.id) }
        }
    }

    private func layoutEditor(_ layout: LayoutRange) -> some View {
        Section {
            Picker("Layout", selection: Binding(get: { layout.kind }, set: { v in model.updateLayout(layout.id) { $0.kind = v } })) {
                ForEach(LayoutKind.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            if layout.kind == .cameraOnly {
                LabeledSlider(label: "Fill screen", value: Binding(
                    get: { layout.cameraFill * 100 },
                    set: { v in model.updateLayout(layout.id, coalesce: "fill") { $0.cameraFill = v / 100 } }),
                    range: 0...100, format: "%.0f", suffix: "%")
                    .help("0% keeps the camera framed like the recording; 100% fills the whole video edge to edge")
                HStack {
                    Button("Framed") { model.updateLayout(layout.id) { $0.cameraFill = 0 } }
                    Button("Full screen") { model.updateLayout(layout.id) { $0.cameraFill = 1 } }
                }
                .controlSize(.small)
            }
            timeRangeFields(start: layout.start, end: layout.end) { s, e in model.updateLayout(layout.id, coalesce: "times") { $0.start = s; $0.end = e } }
            Button("Delete layout", role: .destructive) { model.deleteLayout(layout.id) }
        }
    }

    private func timeRangeFields(start: Double, end: Double, set: @escaping (Double, Double) -> Void) -> some View {
        Group {
            LabeledSlider(label: "Starts", value: Binding(get: { start }, set: { set(min($0, end - 0.2), end) }), range: 0...max(0.1, model.project.duration), format: "%.1f", suffix: "s")
            LabeledSlider(label: "Ends", value: Binding(get: { end }, set: { set(start, max($0, start + 0.2)) }), range: 0...max(0.1, model.project.duration), format: "%.1f", suffix: "s")
            HStack {
                Button("Start at playhead") { set(min(model.sourceTimeAtPlayhead, end - 0.2), end) }
                Button("End at playhead") { set(start, max(model.sourceTimeAtPlayhead, start + 0.2)) }
            }
            .controlSize(.small)
        }
    }
}


/// The crop in pixels of the recording: X, Y, width, height. Typing a value changes the crop;
/// dragging the handles updates the fields. Values are clamped to the recording.
struct CropPixelFields: View {
    let rect: CGRect
    let size: CGSize
    /// Typing W changes H (and the other way round) so the shape stays.
    var lockRatio = false
    /// The crop being typed (not applied yet), for the box above to show; nil when there is none.
    var onDraft: ((CGRect?) -> Void)? = nil
    /// The crop being typed, for the main preview.
    var onPreview: ((CGRect) -> Void)? = nil
    let onChange: (CGRect) -> Void

    static let ratios: [(title: String, value: CGFloat)] = [
        ("16:9", 16.0 / 9), ("9:16", 9.0 / 16), ("1:1", 1), ("4:3", 4.0 / 3), ("3:4", 3.0 / 4),
    ]

    /// The largest rect with this pixel ratio that fits the recording, centred on the current crop.
    static func fit(ratio: CGFloat, around current: CGRect, size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return current }
        var w = size.width, h = w / ratio
        if h > size.height { h = size.height; w = h * ratio }
        let cx = current.midX * size.width, cy = current.midY * size.height
        let x = min(max(0, cx - w / 2), size.width - w), y = min(max(0, cy - h / 2), size.height - h)
        return CGRect(x: x / size.width, y: y / size.height, width: w / size.width, height: h / size.height)
    }

    private var px: (x: Int, y: Int, w: Int, h: Int) {
        (Int((rect.minX * size.width).rounded()), Int((rect.minY * size.height).rounded()),
         Int((rect.width * size.width).rounded()), Int((rect.height * size.height).rounded()))
    }

    private func set(x: Int? = nil, y: Int? = nil, w: Int? = nil, h: Int? = nil) {
        if let r = rect(x: x, y: y, w: w, h: h) { onChange(r) }
    }

    /// The crop these numbers would make, clamped to the recording (as `set` would apply it).
    private func rect(x: Int? = nil, y: Int? = nil, w: Int? = nil, h: Int? = nil) -> CGRect? {
        guard size.width > 0, size.height > 0 else { return nil }
        let W = Int(size.width), H = Int(size.height), minPx = 16
        var nw = min(max(minPx, w ?? px.w), W), nh = min(max(minPx, h ?? px.h), H)
        if lockRatio, px.w > 0, px.h > 0 {
            let ratio = Double(px.w) / Double(px.h)
            if w != nil { nh = Int((Double(nw) / ratio).rounded()) } else if h != nil { nw = Int((Double(nh) * ratio).rounded()) }
            // Too big for the recording: shrink both, keeping the shape.
            let fit = min(1, Double(W) / Double(nw), Double(H) / Double(nh))
            nw = max(minPx, Int((Double(nw) * fit).rounded())); nh = max(minPx, Int((Double(nh) * fit).rounded()))
        }
        var nx = min(max(0, x ?? px.x), W - nw), ny = min(max(0, y ?? px.y), H - nh)
        nw = min(nw, W - nx); nh = min(nh, H - ny)
        nx = max(0, nx); ny = max(0, ny)
        return CGRect(x: CGFloat(nx) / size.width, y: CGFloat(ny) / size.height,
                      width: CGFloat(nw) / size.width, height: CGFloat(nh) / size.height)
    }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                field("X", px.x, draft: { rect(x: $0) }) { set(x: $0) }
                field("Y", px.y, draft: { rect(y: $0) }) { set(y: $0) }
            }
            GridRow {
                field("W", px.w, draft: { rect(w: $0) }) { set(w: $0) }
                field("H", px.h, draft: { rect(h: $0) }) { set(h: $0) }
            }
        }
        .font(.callout)
        Text("Pixels of the recording (\(String(Int(size.width))) × \(String(Int(size.height))))")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func field(_ label: String, _ value: Int, draft: @escaping (Int) -> CGRect?, _ commit: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(.secondary).frame(width: 14, alignment: .leading)
            CropPixelField(label: label, value: value, onDraft: { n in onDraft?(n.flatMap(draft)) },
                           onPreview: { n in if let r = draft(n) { onPreview?(r) } }, commit: commit)
            Text("px").foregroundStyle(.secondary)
        }
    }
}

/// One crop number. It is applied on Return or when the field loses focus, not on every
/// keystroke: half-typed values ("1" on the way to "1920") briefly made a 16 px crop, and with
/// "Lock ratio" on the rounding at that size turned the crop square.
///
/// While typing (and with ↑/↓, ⇧ for ×10) the number is reported to `onDraft` so a box next to it
/// can follow live without rebuilding the video; nil means "no draft". Arrow presses are applied
/// once they pause for a moment, so a burst of presses is one change and one undo step.
struct CropPixelField: View {
    let label: String
    let value: Int
    var onDraft: ((Int?) -> Void)? = nil
    /// The same number for the main preview: at once with ↑/↓, after a short pause while typing, so a
    /// half-typed one ("1" on the way to "1920") isn't shown there.
    var onPreview: ((Int) -> Void)? = nil
    let commit: (Int) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool
    @State private var pending = PendingCommit()
    @State private var pendingPreview = PendingCommit()
    /// Goes up when a number is applied, to show the value as it was kept (it may be limited).
    @State private var applied = 0

    private struct Shown: Equatable { let value: Int, applied: Int }

    private var typed: Int? { Int(text.filter(\.isNumber)) }

    var body: some View {
        TextField(label, text: $text)
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .frame(width: 70)
            .focused($focused)
            .onAppear { text = String(value) }
            // Follows outside changes (dragging the crop box, Ratio presets) even while focused:
            // typing only applies on Return or leaving the field, so it never moves `value` itself. The number
            // comes with the change, since `value` in this closure can still be the old one.
            .onChange(of: Shown(value: value, applied: applied)) { new in text = String(new.value) }
            // A draft only while the text differs from the applied value: text set from outside
            // (a drag, undo) equals the value and clears it.
            .onChange(of: text) { _ in
                guard focused else { return }
                pendingPreview.cancel()
                if let n = typed, n != value {
                    onDraft?(n)
                    pendingPreview.schedule(after: 0.35) { onPreview?(n) }
                } else { onDraft?(nil) }
            }
            .onChange(of: focused) { f in if !f { apply() } }
            .onSubmit { apply() }
            .arrowKeySteps(active: focused) { direction, flags in
                let n = max(0, (typed ?? value) + direction * (flags.contains(.shift) ? 10 : 1))
                text = String(n)
                onPreview?(n)
                pending.schedule(after: 0.6) { apply() }
            }
            .help("Type a number and press Return, or use ↑/↓ (⇧ for 10)")
    }

    private func apply() {
        pending.cancel()
        pendingPreview.cancel()
        if let n = typed, n != value { commit(n); applied += 1 } else { text = String(value) }
        onDraft?(nil)
    }
}


/// Width and height of a custom output size, in pixels of the exported video.
/// Each number is applied on Return or when its field loses focus.
struct CustomSizeFields: View {
    @ObservedObject var model: EditorModel

    private func set(width: Int? = nil, height: Int? = nil) {
        let range = StyleConfig.customSizeRange
        model.updateStyle { s in
            if let width { s.customWidth = min(max(width, range.lowerBound), range.upperBound) }
            if let height { s.customHeight = min(max(height, range.lowerBound), range.upperBound) }
            s.aspectRatio = .custom
        }
    }

    var body: some View {
        let style = model.project.style
        HStack(spacing: 6) {
            Text("W").foregroundStyle(.secondary)
            CropPixelField(label: "Width", value: style.customWidth) { set(width: $0) }
            Text("H").foregroundStyle(.secondary)
            CropPixelField(label: "Height", value: style.customHeight) { set(height: $0) }
            Text("px").foregroundStyle(.secondary)
            Button {
                set(width: style.customHeight, height: style.customWidth)
            } label: { symbolImage("arrow.left.arrow.right") }
            .buttonStyle(.borderless)
            .tip("Swap width and height")
        }
        .font(.callout)
        Text("The video is exported at exactly this size.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

/// How captions look: ready-made looks first, then every setting.
private struct CaptionStyleSection: View {
    @ObservedObject var model: EditorModel
    @State private var families: [String] = []

    var body: some View {
        let style = model.project.style
        Group2(title: "Caption style") {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(CaptionLook.allCases) { look in
                    CaptionLookButton(look: look, selected: look.matches(style)) { model.updateStyle { look.apply(to: &$0) } }
                }
            }
            LabeledSlider(label: "Size", value: styleBinding(model, \.captionsSize), range: 0.5...2.5, format: "%.1fx")
            Picker("Font", selection: styleBinding(model, \.captionFontName)) {
                Text("System").tag("")
                if !style.captionFontName.isEmpty, !families.contains(style.captionFontName) {
                    Text(style.captionFontName).tag(style.captionFontName) // saved font that isn't installed here
                }
                Divider()
                ForEach(families, id: \.self) { Text($0).tag($0) }
            }
            .onAppear { if families.isEmpty { families = BrandFont.families } }
            Picker("Weight", selection: styleBinding(model, \.captionWeight)) {
                ForEach(CaptionWeight.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("Capital letters", isOn: styleBinding(model, \.captionUppercase))
            ColorPicker("Text colour", selection: styleColorBinding(model, \.captionColorHex), supportsOpacity: false)
            ColorPicker("Background colour", selection: styleColorBinding(model, \.captionBackgroundHex), supportsOpacity: false)
                .help("Also the colour of the outline")
            LabeledSlider(label: "Background", value: styleBinding(model, \.captionBackgroundOpacity), range: 0...1)
            LabeledSlider(label: "Outline", value: styleBinding(model, \.captionOutline), range: 0...1)
        }
        Group2(title: "Caption position") {
            Picker("Height", selection: styleBinding(model, \.captionVertical)) {
                ForEach(CaptionVertical.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Side", selection: styleBinding(model, \.captionHorizontal)) {
                ForEach(CaptionHorizontal.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            if style.captionVertical != .middle {
                LabeledSlider(label: "Distance from edge", value: styleBinding(model, \.captionOffset), range: 0...0.4)
            }
        }
        Group2(title: "Spoken word and animation") {
            Picker("Highlight word", selection: styleBinding(model, \.captionHighlight)) {
                ForEach(CaptionHighlight.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            if style.captionHighlight != .none {
                ColorPicker("Highlight colour", selection: styleColorBinding(model, \.captionHighlightHex), supportsOpacity: false)
                if model.project.captions.contains(where: { $0.words == nil }) {
                    Text("Captions you typed or imported have no word times, so the highlight follows the length of the words.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Picker("Show at a time", selection: styleBinding(model, \.captionAmount)) {
                ForEach(CaptionAmount.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Picker("Animation", selection: styleBinding(model, \.captionAnimation)) {
                ForEach(CaptionAnimation.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        }
    }
}

/// A caption look drawn by the same code as the video.
private struct CaptionLookButton: View {
    let look: CaptionLook
    let selected: Bool
    let action: () -> Void

    private static let samples: [CaptionLook: CGImage] = Dictionary(uniqueKeysWithValues: CaptionLook.allCases.compactMap { look in
        var style = StyleConfig()
        look.apply(to: &style)
        let tokens = [CaptionRenderer.Token(text: "Your", glue: "", start: 0), CaptionRenderer.Token(text: "words", glue: " ", start: 1)]
        return CaptionRenderer.image(tokens, active: style.captionHighlight == .none ? nil : 1, style: style, fontSize: 30, maxWidth: 600).map { (look, $0) }
    })

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LinearGradient(colors: [Color(hex: "5B6B8C"), Color(hex: "8C7A9E")], startPoint: .topLeading, endPoint: .bottomTrailing))
                    if let image = Self.samples[look] { Image(decorative: image, scale: 2) }
                }
                .frame(height: 52)
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(selected ? Theme.accent : .clear, lineWidth: 2))
                Text(look.label).font(.caption).foregroundStyle(selected ? .primary : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(look.label) caption look")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// What happens to the room behind the person in the camera picture.
private enum CameraBackgroundMode: CaseIterable {
    case keep, blur, remove

    init(_ style: StyleConfig) {
        self = style.cameraRemoveBackground ? .remove : style.cameraBackgroundBlur > 0.001 ? .blur : .keep
    }

    var label: String {
        switch self {
        case .keep: return "As recorded"
        case .blur: return "Blur"
        case .remove: return "Remove"
        }
    }

    func apply(to style: inout StyleConfig) {
        style.cameraRemoveBackground = self == .remove
        style.cameraBackgroundBlur = self == .blur ? 0.5 : 0
    }
}
