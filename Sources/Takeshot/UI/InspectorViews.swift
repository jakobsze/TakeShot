import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum InspectorTab: String, CaseIterable {
    case selection, background, frame, cursor, zoom, camera, audio, captions, brand

    var icon: String {
        switch self {
        case .selection: return "cursorarrow.click.2"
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

struct InspectorPanel: View {
    @ObservedObject var model: EditorModel
    @Binding var tab: InspectorTab

    var body: some View {
        VStack(spacing: 0) {
            Picker("Inspector", selection: $tab) {
                ForEach(InspectorTab.allCases, id: \.self) { t in
                    Image(systemName: t.icon)
                        .help(t.title)
                        .accessibilityLabel(t.title)
                        .tag(t)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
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
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// A titled group in the inspector — a native grouped-form Section.
private struct Group2<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        Section(title) { content }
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
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(selected ? Color.accentColor : .clear, lineWidth: 2.5))
            .onTapGesture { model.updateStyle { $0.gradient = g } }
    }

    private func colorSwatch(_ hex: String, selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color(hex: hex)).frame(height: 24)
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).stroke(selected ? Color.accentColor : Color.gray.opacity(0.3), lineWidth: selected ? 2.5 : 1))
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
            }
            Group2(title: "Device") {
                Picker("Device frame", selection: styleBinding(model, \.deviceFrame)) {
                    ForEach(DeviceFrame.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if style.deviceFrame != .none {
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
                    get: { style.cropRect },
                    set: { r in model.updateStyle("crop") { $0.cropRect = r } }
                ), commitWhileDragging: false, lockAspect: lockRatio)
                CropPixelFields(rect: style.cropRect, size: model.renderState.recordingSize, lockRatio: lockRatio) { r in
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
                        Label("Lock ratio", systemImage: lockRatio ? "lock.fill" : "lock.open")
                    }
                    .toggleStyle(.button)
                    .help("Keep the crop's shape while you drag a side or corner or type W/H")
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
                            Button { model.deleteCursorSize(range.id) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .help("Remove this size change")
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
                    Button("Regenerate from clicks") { model.regenerateAutoZooms() }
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
                        Label("The camera is hidden, so the settings below have no effect until you show it again.", systemImage: "eye.slash")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                }
                Group2(title: "Position") {
                    Picker("Corner", selection: Binding(
                        get: { style.cameraCorner },
                        set: { v in model.updateStyle { $0.cameraCorner = v } }
                    )) {
                        Image(systemName: "arrow.up.left").help("Top left").tag(CameraCorner.topLeft)
                        Image(systemName: "arrow.up.right").help("Top right").tag(CameraCorner.topRight)
                        Image(systemName: "arrow.down.left").help("Bottom left").tag(CameraCorner.bottomLeft)
                        Image(systemName: "arrow.down.right").help("Bottom right").tag(CameraCorner.bottomRight)
                        Text("Custom").tag(CameraCorner.custom)
                    }
                    .pickerStyle(.segmented)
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
                    Toggle("Remove background", isOn: styleBinding(model, \.cameraRemoveBackground))
                        .help("Cuts you out of your surroundings using on-device person segmentation")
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
                            model.updateStyle { $0.backgroundMusicPath = url.path }
                        }
                    }
                    if style.backgroundMusicPath != nil {
                        Button { model.updateStyle { $0.backgroundMusicPath = nil } } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless)
                    }
                }
                if style.backgroundMusicPath != nil {
                    Toggle("Mute", isOn: styleBinding(model, \.muteBackgroundMusic))
                    LabeledSlider(label: "Volume", value: styleBinding(model, \.backgroundMusicVolume), range: 0...1)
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
                LabeledSlider(label: "Size", value: styleBinding(model, \.captionsSize), range: 0.5...2.5, format: "%.1fx")
                HStack {
                    Button(model.project.captions.isEmpty ? "Generate captions" : "Regenerate") { model.generateCaptions() }
                        .disabled(!(model.project.hasMicrophone || model.project.hasSystemAudio) || model.busyMessage != nil)
                    if !model.project.captions.isEmpty {
                        Button("Clear", role: .destructive) { model.clearCaptions() }
                    }
                }
                HStack {
                    Button { model.addCaption() } label: { Label("Add caption", systemImage: "plus") }
                        .help("Adds a caption at the playhead; type its text below and drag its edges on the timeline")
                    Button("Import SRT/VTT…") { importCaptionFile() }
                }
                if !model.project.captions.isEmpty {
                    HStack {
                        Button("Save SRT…") { saveCaptionFile(.srt) }
                        Button("Save WebVTT…") { saveCaptionFile(.vtt) }
                    }
                }
                Text("Generate them with Apple's speech recognition on this Mac, or add and type your own.").font(.caption).foregroundStyle(.secondary)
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
                        Button { model.deleteCaption(caption.id) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }
                    .padding(4)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(model.selection == .caption(caption.id) ? Color.accentColor.opacity(0.15) : .clear))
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
                        Button { aiTask = task } label: { Label("\(task.label)…", systemImage: task.icon) }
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
            Group2(title: "Masks") {
                Text("Blur, pixelate or spotlight part of the screen:").font(.callout).foregroundStyle(.secondary)
                HStack {
                    ForEach(MaskKind.allCases, id: \.self) { kind in
                        Button(kind.label) { model.addMask(kind: kind) }.controlSize(.small)
                    }
                }
            }
        }
        .sheet(isPresented: $showTranscript) { TranscriptView(model: model, isPresented: $showTranscript) }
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
                            Button { BrandStore.delete(name: name); kits = BrandStore.names() } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .help("Delete this brand kit")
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
                        Button { model.updateStyle { $0.logoPath = nil } } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless)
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
                LabeledSlider(label: "Length", value: styleBinding(model, \.introDuration), range: 1...8, format: "%.1f", suffix: "s")
            }
            Group2(title: "Outro card") {
                TextField("Title", text: styleBinding(model, \.outroTitle))
                TextField("Subtitle", text: styleBinding(model, \.outroSubtitle))
                LabeledSlider(label: "Length", value: styleBinding(model, \.outroDuration), range: 1...8, format: "%.1f", suffix: "s")
            }
            Group2(title: "Card style") {
                ColorPicker("Background", selection: styleColorBinding(model, \.titleCardColorHex))
                ColorPicker("Text", selection: styleColorBinding(model, \.titleCardTextHex))
                Toggle("Show logo on cards", isOn: styleBinding(model, \.titleCardShowsLogo))
                Text("Cards cover the start and end of the video and fade out and in. Leave a title empty for no card.")
                    .font(.caption).foregroundStyle(.secondary)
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

private struct SelectionInspector: View {
    @ObservedObject var model: EditorModel
    @State private var frame: CGImage?
    @State private var frameTime: Double = -1

    var body: some View {
        Group {
            if model.multiSelection.count > 1 {
                Section {
                    Label("\(model.multiSelection.count) items selected", systemImage: "square.stack.3d.up")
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
            case nil:
                Text("Select a segment, zoom, mask or layout on the timeline to edit it here.")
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
            LabeledSlider(label: "Zoom level", value: Binding(get: { zoom.scale }, set: { v in model.updateZoom(zoom.id, coalesce: "scale") { $0.scale = v } }), range: 1.1...5, format: "%.1fx")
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
                PointPickerView(image: frame, aspect: aspect, point: Binding(
                    get: { zoom.target },
                    set: { p in model.updateZoom(zoom.id, coalesce: "target") { $0.targetX = p.x; $0.targetY = p.y } }
                ), zoomScale: zoom.scale)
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
            LabeledSlider(label: "Strength", value: Binding(get: { mask.intensity }, set: { v in model.updateMask(mask.id, coalesce: "int") { $0.intensity = v } }), range: 0...1)
            Text("Drag the box to position it; drag the corner to resize:").font(.callout).foregroundStyle(.secondary)
            RectEditorView(image: frame, aspect: aspect, rect: Binding(
                get: { mask.rect },
                set: { r in model.updateMask(mask.id, coalesce: "rect") { $0.rect = r } }
            ), tint: .orange, dimOutside: false)
            .onAppear { loadFrame(at: mask.start) }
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
        guard size.width > 0, size.height > 0 else { return }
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
        onChange(CGRect(x: CGFloat(nx) / size.width, y: CGFloat(ny) / size.height,
                        width: CGFloat(nw) / size.width, height: CGFloat(nh) / size.height))
    }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                field("X", px.x) { set(x: $0) }
                field("Y", px.y) { set(y: $0) }
            }
            GridRow {
                field("W", px.w) { set(w: $0) }
                field("H", px.h) { set(h: $0) }
            }
        }
        .font(.callout)
        Text("Pixels of the recording (\(Int(size.width)) × \(Int(size.height)))")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func field(_ label: String, _ value: Int, _ commit: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(.secondary).frame(width: 14, alignment: .leading)
            CropPixelField(label: label, value: value, commit: commit)
            Text("px").foregroundStyle(.secondary)
        }
    }
}

/// One crop number. It is applied on Return or when the field loses focus, not on every
/// keystroke: half-typed values ("1" on the way to "1920") briefly made a 16 px crop, and with
/// "Lock ratio" on the rounding at that size turned the crop square.
private struct CropPixelField: View {
    let label: String
    let value: Int
    let commit: (Int) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $text)
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .frame(width: 70)
            .focused($focused)
            .onAppear { text = String(value) }
            .onChange(of: value) { v in if !focused { text = String(v) } }
            .onChange(of: focused) { f in if !f { apply() } }
            .onSubmit { apply() }
    }

    private func apply() {
        let digits = text.filter(\.isNumber)
        if let n = Int(digits), n != value { commit(n) } else { text = String(value) }
    }
}
