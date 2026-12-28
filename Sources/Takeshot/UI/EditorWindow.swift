import SwiftUI
import AVFoundation
import AppKit

struct EditorView: View {
    let folder: URL
    @StateObject private var loader: ProjectLoader

    init(folder: URL) {
        self.folder = folder
        _loader = StateObject(wrappedValue: ProjectLoader(folder: folder))
    }

    var body: some View {
        Group {
            if let model = loader.model {
                EditorContentView(model: model)
            } else if let error = loader.error {
                VStack(spacing: 12) {
                    symbolImage("exclamationmark.triangle", size: 38)
                        .font(.system(size: 32))
                        .foregroundStyle(.orange)
                    Text("Couldn't load project").font(.headline)
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
                .padding(40)
                .frame(minWidth: 400, minHeight: 260)
            } else {
                ProgressView("Opening project…")
                    .frame(minWidth: 400, minHeight: 260)
            }
        }
    }
}

/// Process-wide cache of EditorModel keyed by project folder.
///
/// SwiftUI does not guarantee `@StateObject`'s wrapped-value expression runs
/// exactly once per view identity — under `WindowGroup(for: URL.self)` plus
/// repeated `openWindow(value:)` calls, this app observed 3-5 independent
/// loader/model instances get constructed for what was meant to be a single
/// editor window. Each one's init has real side effects (decoder sessions,
/// preview rendering), and with multiple live instances they starved each
/// other and the exporter of the hardware video decoder. Caching by folder
/// path makes construction idempotent regardless of how many times SwiftUI
/// calls it.
@MainActor
private var editorModelCache: [String: EditorModel] = [:]
@MainActor
private var editorModelLoads: [String: Task<EditorModel, Error>] = [:]

@MainActor
final class ProjectLoader: ObservableObject {
    @Published var model: EditorModel?
    @Published var error: String?

    init(folder: URL) {
        if let cached = editorModelCache[folder.standardizedFileURL.path] {
            model = cached
            return
        }
        Task {
            do { model = try await Self.shared(folder: folder) } catch { self.error = error.localizedDescription }
        }
    }

    /// The one model for a project: the editor and AI apps edit the same one, so each sees the other's changes.
    static func shared(folder: URL) async throws -> EditorModel {
        let key = folder.standardizedFileURL.path
        if let cached = editorModelCache[key] { return cached }
        let task = editorModelLoads[key] ?? Task { try await EditorModel.load(folder: folder) }
        editorModelLoads[key] = task
        defer { editorModelLoads[key] = nil }
        let created = try await task.value
        if let cached = editorModelCache[key] { return cached }
        editorModelCache[key] = created
        return created
    }

    static func evict(folder: URL) {
        editorModelCache[folder.standardizedFileURL.path]?.player.pause()
        editorModelCache[folder.standardizedFileURL.path] = nil
    }
}

private struct EditorContentView: View {
    @ObservedObject var model: EditorModel
    @StateObject private var exportJob = ExportJob()
    @State private var showExport = false
    @State private var inspectorTab: InspectorTab = .background
    @State private var didAutoExport = false
    @ObservedObject private var shortcuts = ShortcutStore.shared
    @Environment(\.openWindow) private var openWindow
    @State private var presetNameDraft = ""
    @State private var showSavePreset = false
    /// Dev hook: TAKESHOT_TEST_CUSTOM_SIZE=1 opens the Custom size dialog with the editor.
    @State private var showCustomSize = ProcessInfo.processInfo.environment["TAKESHOT_TEST_CUSTOM_SIZE"] == "1"
    @State private var presetNames: [String] = PresetStore.names()
    @AppStorage(PanelSize.inspectorKey) private var inspectorWanted = PanelSize.inspectorDefault
    @AppStorage(PanelSize.timelineKey) private var timelineWanted = 1.0
    @State private var contentSize = CGSize(width: 10_000, height: 10_000)

    private var inspectorWidth: Double { PanelSize.inspector(inspectorWanted, window: contentSize.width) }
    private var timelineScale: Double {
        PanelSize.scale(timelineWanted, window: contentSize.height,
                        natural: EditorTimeline.height(model.project, scale: 1), rows: EditorTimeline.scalingHeight(model.project))
    }

    var body: some View {
        // An inspector with an exact width beside the editor, resized with
        // `PanelResizer`. With an HSplitView, redraws of the left side (e.g. dragging on the timeline)
        // re-proposed the inspector a width that didn't match its actual pane,
        // and its form stayed laid out wider than what was visible.
        HStack(spacing: 0) {
                VStack(spacing: 0) {
                    PreviewWithAddBar(model: model)
                        .frame(minHeight: 200)
                    transport
                        .padding(.horizontal, 14)
                        .padding(.bottom, 6)
                    EditorTimeline(model: model, scale: timelineScale)
                        .frame(height: EditorTimeline.height(model.project, scale: timelineScale))
                        .overlay(alignment: .top) {
                            let height = Double(EditorTimeline.height(model.project, scale: timelineScale))
                            PanelResizer(edge: .top, label: "Timeline height", size: height, onResize: { wanted in
                                let rows = EditorTimeline.scalingHeight(model.project), natural = EditorTimeline.height(model.project, scale: 1)
                                timelineWanted = PanelSize.scale(1 + (wanted - Double(natural)) / Double(rows), window: contentSize.height, natural: natural, rows: rows)
                            }, onReset: { timelineWanted = 1 })
                            .frame(height: 8)
                            .offset(y: -4)
                        }
                }
                .frame(minWidth: 620, maxWidth: .infinity)
                .background(Theme.canvas)

                Divider()

                InspectorPanel(model: model, tab: $inspectorTab)
                    .environment(\.inspectorWidth, inspectorWidth)
                    .frame(width: inspectorWidth)
                    .overlay(alignment: .leading) {
                        PanelResizer(edge: .leading, label: "Settings panel width", size: inspectorWidth, onResize: {
                            inspectorWanted = PanelSize.inspector($0, window: contentSize.width)
                        }, onReset: { inspectorWanted = PanelSize.inspectorDefault })
                        .frame(width: 8)
                        .offset(x: -4.5)
                    }
        }
        // Exactly the window's size, also while the panels are still too big for it: measured here.
        .frame(minWidth: 1080, maxWidth: .infinity, minHeight: 700, maxHeight: .infinity, alignment: .topLeading)
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { contentSize = geo.size }
                .onChange(of: geo.size) { contentSize = $0 }
        })
        .navigationTitle(model.project.name)
        .background(HiddenWindowTitle())
        .toolbar { editorToolbar }
        .flatTitleBar()
        .sheet(isPresented: $showExport) {
            ExportSheet(model: model, job: exportJob, isPresented: $showExport)
        }
        .sheet(isPresented: $model.showPrivateDetails) {
            PrivateDetailsSheet(model: model, isPresented: $model.showPrivateDetails)
        }
        .sheet(isPresented: $showCustomSize) {
            CustomSizeSheet(model: model, isPresented: $showCustomSize)
        }
        .overlay(alignment: .top) { banner }
        .onChange(of: model.selection) { selection in
            if selection != nil { inspectorTab = .selection }
            // Clicking an item on the timeline doesn't take the typing cursor from a number field
            // that still had it, and a focused field swallows ⌫/⌦, Space and the arrows (see
            // `EditorKeyMonitor`), so Delete seemed to do nothing. Leaving the field also applies
            // what was typed in it.
            DispatchQueue.main.async {
                for window in NSApp.windows where window.isKeyWindow && window.firstResponder is NSText {
                    window.makeFirstResponder(nil)
                }
            }
        }
        .onAppear {
            // macOS gives the first text field (a slider's value) the typing
            // cursor when the window opens, which would swallow Space and the
            // arrow keys; start with nothing focused instead.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                for window in NSApp.windows where window.firstResponder is NSText {
                    window.makeFirstResponder(nil)
                }
            }
            // Dev hook: TAKESHOT_TEST_COLOR_CYCLE=1 changes the background colour
            // 20 times, like dragging in the colour picker (layout-jump check).
            if ProcessInfo.processInfo.environment["TAKESHOT_TEST_COLOR_CYCLE"] == "1" {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    // TAKESHOT_TEST_SLIDER_DRAG="x,y,dx" (points from the window's top-left):
                    // drags whatever control is there with in-app mouse events (no
                    // Accessibility needed), to reproduce layout glitches during drags.
                    if let spec = ProcessInfo.processInfo.environment["TAKESHOT_TEST_SLIDER_DRAG"],
                       let window = NSApp.windows.filter({ $0.isVisible }).max(by: { $0.frame.width < $1.frame.width }) {
                        let v = spec.split(separator: ",").compactMap { Double($0) }
                        let h = window.frame.height
                        func event(_ type: NSEvent.EventType, _ x: Double) -> NSEvent? {
                            NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: h - v[1]), modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                        }
                        if v.count == 3 {
                            window.makeKeyAndOrderFront(nil)
                            if let down = event(.leftMouseDown, v[0]) { NSApp.postEvent(down, atStart: false) }
                            for i in 1...40 {
                                try? await Task.sleep(nanoseconds: 50_000_000)
                                if let drag = event(.leftMouseDragged, v[0] + v[2] * Double(i) / 40) { NSApp.postEvent(drag, atStart: false) }
                            }
                            if let up = event(.leftMouseUp, v[0] + v[2]) { NSApp.postEvent(up, atStart: false) }
                        }
                        return
                    }
                    let blurOnly = ProcessInfo.processInfo.environment["TAKESHOT_TEST_BLUR_CYCLE"] == "1"
                    for i in 0..<20 {
                        if blurOnly {
                            // Like dragging the Blur slider.
                            model.updateStyle("test-cycle") { $0.backgroundBlur = 0.3 + Double(i) * 0.01 }
                            try? await Task.sleep(nanoseconds: 150_000_000)
                            continue
                        }
                        let hex = String(format: "%02X%02X%02X", 40 + i * 9, 120, 200 - i * 7)
                        model.updateStyle("test-cycle") { $0.backgroundType = .color; $0.backgroundColorHex = hex }
                        try? await Task.sleep(nanoseconds: 150_000_000)
                    }
                }
            }
            model.runLiveRefreshSelfTest()
            // Dev hook: TAKESHOT_TEST_PRIVATE_SHEET=1 opens the private details sheet with the editor.
            if ProcessInfo.processInfo.environment["TAKESHOT_TEST_PRIVATE_SHEET"] == "1" { model.showPrivateDetails = true }
            model.runMultiSelectSelfTest()
            if let raw = ProcessInfo.processInfo.environment["TAKESHOT_EDITOR_TAB"], let t = InspectorTab(rawValue: raw) { inspectorTab = t }
            // TAKESHOT_TEST_ADD_ANNOTATIONS=<seconds>: adds a text and an arrow there (the last one stays selected).
            if let raw = ProcessInfo.processInfo.environment["TAKESHOT_TEST_ADD_ANNOTATIONS"], let t = Double(raw) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    model.seek(to: t); model.addArrow()
                    model.seek(to: t); model.addText()
                }
            }
            // TAKESHOT_TEST_ADD_MASK=<seconds>: adds a blur there and selects it.
            if let raw = ProcessInfo.processInfo.environment["TAKESHOT_TEST_ADD_MASK"], let t = Double(raw) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { model.seek(to: t); model.addMask(kind: .blur) }
            }
            // TAKESHOT_TEST_ADD_CARD=intro|outro: adds that card with a subtitle and selects it (playhead inside it).
            if let raw = ProcessInfo.processInfo.environment["TAKESHOT_TEST_ADD_CARD"], let kind = TitleCardKind(rawValue: raw) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    model.addCard(kind)
                    model.updateStyle { if kind == .intro { $0.introSubtitle = "A short subtitle" } else { $0.outroSubtitle = "A short subtitle" } }
                }
            }
            // TAKESHOT_TEST_WINDOW_DRAG also takes "keys:1.2<return>" (types into the focused field; <all> selects its
            // text, <up> <down> <esc> <tab>), "wait:0.3" and "seek:2" as steps. TAKESHOT_TEST_PREVIEW_FRAMES=<folder>
            // saves the frame the main preview shows after every step.
            // TAKESHOT_TEST_WINDOW_DRAG="x,y,dx,dy;…" (points from the window's top-left, in-app events): clicks
            // (no movement) or drags there one after the other, 4 s after opening.
            if let spec = ProcessInfo.processInfo.environment["TAKESHOT_TEST_WINDOW_DRAG"] {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    guard let window = NSApp.windows.filter({ $0.isVisible }).max(by: { $0.frame.width < $1.frame.width }) else { return }
                    // TAKESHOT_TEST_WINDOW_SIZE=w,h applies here too, so drag points match a snapshot of that size.
                    if let size = ProcessInfo.processInfo.environment["TAKESHOT_TEST_WINDOW_SIZE"]?.split(separator: ",").compactMap({ Double($0) }), size.count == 2 {
                        window.setContentSize(NSSize(width: size[0], height: size[1]))
                        try? await Task.sleep(nanoseconds: 800_000_000)
                    }
                    EditorTestSteps.acceptFirstClicks(in: window)
                    for (index, step) in spec.split(separator: ";").enumerated() {
                        if await EditorTestSteps.run(String(step), window: window, model: model) {
                            await EditorTestSteps.report(index, step: String(step), model: model)
                            continue
                        }
                        let v = step.split(separator: ",").compactMap { Double($0) }
                        guard v.count == 4 else { continue }
                        let moves = v[2] == 0 && v[3] == 0 ? 0 : 20
                        for i in 0...(moves + 1) {
                            let f = moves == 0 ? 0 : min(1, Double(i) / Double(moves))
                            let type: NSEvent.EventType = i == 0 ? .leftMouseDown : (i == moves + 1 ? .leftMouseUp : .leftMouseDragged)
                            if let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: v[0] + v[2] * f, y: window.frame.height - v[1] - v[3] * f), modifierFlags: [],
                                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                          context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { window.sendEvent(e) }
                            try? await Task.sleep(nanoseconds: 25_000_000)
                            // Half way, still holding: what does the preview show now?
                            if moves > 0, i == moves / 2 { await EditorTestSteps.report(100 + index, step: "holding \(step)", model: model) }
                        }
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        NSLog("DRAGTEST: \(step) cardTitle=\(String(describing: model.project.style.titleCardTitlePlacement)) cardLogo=\(String(describing: model.project.style.titleCardLogoPlacement)) intro=\(model.project.style.introDuration) padding=\(model.project.style.padding) selection=\(String(describing: model.selection)) playing=\(model.isPlaying) tab=\(inspectorTab) annotations=\(model.project.annotations.map { String(format: "%@ %.3f,%.3f tail %.3f,%.3f size %.2f", $0.kind.rawValue, $0.x, $0.y, $0.tailX, $0.tailY, $0.size) })")
                        await EditorTestSteps.report(index, step: String(step), model: model)
                    }
                }
            }
            // TAKESHOT_TEST_SNAPSHOT=<folder>: the app draws its own windows to PNGs there, once per
            // inspector tab, 5 s after opening (works with a locked screen). The preview's video stays empty.
            if let path = ProcessInfo.processInfo.environment["TAKESHOT_TEST_SNAPSHOT"] {
                Task { @MainActor in
                    // TAKESHOT_TEST_WINDOW_SIZE=w,h: the editor window's size first.
                    if let size = ProcessInfo.processInfo.environment["TAKESHOT_TEST_WINDOW_SIZE"]?.split(separator: ",").compactMap({ Double($0) }), size.count == 2,
                       let window = NSApp.windows.filter({ $0.isVisible }).max(by: { $0.frame.width < $1.frame.width }) {
                        window.setContentSize(NSSize(width: size[0], height: size[1]))
                    }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    for tab in InspectorTab.allCases {
                        inspectorTab = tab
                        try? await Task.sleep(nanoseconds: 700_000_000)
                        for window in NSApp.windows where window.isVisible {
                            guard let view = window.contentView?.superview ?? window.contentView,
                                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                            view.cacheDisplay(in: view.bounds, to: rep)
                            let file = "\(tab.rawValue)-\(Int(view.bounds.width)).png"
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path).appendingPathComponent(file))
                        }
                    }
                    NSLog("SNAPSHOT: done")
                }
            }
            // TAKESHOT_TEST_HOVER=<seconds>: hover-preview that time, as if the mouse were over the timeline there.
            if let raw = ProcessInfo.processInfo.environment["TAKESHOT_TEST_HOVER"], let t = Double(raw) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { model.previewHover(at: t) }
            }
            if !didAutoExport, ProcessInfo.processInfo.environment["TAKESHOT_AUTO_EXPORT"] == "1" {
                didAutoExport = true
                let dest = model.folder.appendingPathComponent("export.\(model.project.export.format.fileExtension)")
                exportJob.start(state: model.renderState, settings: model.project.export, destination: dest)
                showExport = true
            }
        }
        .background(EditorKeyMonitor(onKey: handleKey))
        .onDisappear {
            model.pause()
            model.saveNow()
        }
        .alert("Save preset", isPresented: $showSavePreset) {
            TextField("Preset name", text: $presetNameDraft)
            Button("Save") {
                let name = presetNameDraft.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    PresetStore.save(model.project.style, name: name)
                    presetNames = PresetStore.names()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves every style setting (background, frame, cursor, camera, audio…) so you can reuse it.")
        }
    }

    @ViewBuilder
    private var banner: some View {
        if let busy = model.busyMessage {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(busy).font(.callout)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule(style: .continuous))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
            .padding(.top, 12)
        } else if let error = model.errorMessage {
            HStack(spacing: 8) {
                symbolImage("exclamationmark.circle.fill").foregroundStyle(.orange)
                Text(error).font(.callout).lineLimit(2)
                Button {
                    model.errorMessage = nil
                } label: {
                    symbolImage("xmark")
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule(style: .continuous))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
            .padding(.top, 12)
            .task(id: error) {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if model.errorMessage == error { model.errorMessage = nil }
            }
        }
    }

    /// Standard window toolbar (unified with the title bar).
    @ToolbarContentBuilder
    private var editorToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { openWindow(id: "projects") } label: { Label("Recordings", symbol: "folder") }
                .toolbarButton()
                .tip("All recordings")
        }
        .flatItems()
        ToolbarItem(placement: .navigation) { ProjectTitle(model: model) }
            .flatItems()
        // The system's own title pushed the rest to the right edge; without it this does.
        ToolbarItem(placement: .principal) { Spacer() }
            .flatItems()
        ToolbarItemGroup(placement: .primaryAction) {
            toolbarPair {
                Button { model.undo() } label: { Label("Undo", symbol: "arrow.uturn.backward") }
                    .disabled(!model.canUndo)
                    .keyboardShortcut("z", modifiers: .command)
                    .tip("Undo (⌘Z)")
                Button { model.redo() } label: { Label("Redo", symbol: "arrow.uturn.forward") }
                    .disabled(!model.canRedo)
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .tip("Redo (⇧⌘Z)")
            }
            .toolbarButton()

            // A menu with the current choice as its title: on newer macOS a
            // toolbar picker drew an empty field instead of "Auto".
            Menu {
                Picker("Aspect Ratio", selection: styleBinding(model, \.aspectRatio)) {
                    ForEach([AspectRatioOption.auto] + AspectRatioOption.presets, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Divider()
                Button { showCustomSize = true } label: {
                    let style = model.project.style
                    if style.aspectRatio == .custom {
                        Label("Custom size (\(style.customWidth) × \(style.customHeight))…", symbol: "checkmark")
                    } else {
                        Text("Custom size…")
                    }
                }
            } label: {
                Label(model.project.style.aspectShortLabel, symbol: "aspectratio")
                    .labelStyle(.titleAndIcon)
                    .monospacedDigit()
            }
            .labelStyle(.titleAndIcon)
            .fixedSize()
            .toolbarButton()
            .tip("Output aspect ratio")
            .accessibilityLabel("Aspect ratio: \(model.project.style.aspectRatio == .custom ? model.project.style.aspectShortLabel : model.project.style.aspectRatio.label)")

            Menu {
                if presetNames.isEmpty {
                    Text("No presets yet")
                } else {
                    Section("Apply preset") {
                        ForEach(presetNames, id: \.self) { name in
                            Button(name) { model.applyPreset(name) }
                        }
                    }
                }
                Divider()
                Button("Save current style as preset…") {
                    presetNameDraft = ""
                    showSavePreset = true
                }
                if !presetNames.isEmpty {
                    Menu("Default for new recordings") {
                        Button {
                            AppSettings.shared.defaultPresetName = nil
                        } label: {
                            if AppSettings.shared.defaultPresetName == nil { Label("Built-in defaults", symbol: "checkmark") } else { Text("Built-in defaults") }
                        }
                        ForEach(presetNames, id: \.self) { name in
                            Button {
                                AppSettings.shared.defaultPresetName = name
                            } label: {
                                if AppSettings.shared.defaultPresetName == name { Label(name, symbol: "checkmark") } else { Text(name) }
                            }
                        }
                    }
                    Menu("Delete preset") {
                        ForEach(presetNames, id: \.self) { name in
                            Button(name, role: .destructive) {
                                PresetStore.delete(name: name)
                                if AppSettings.shared.defaultPresetName == name { AppSettings.shared.defaultPresetName = nil }
                                presetNames = PresetStore.names()
                            }
                        }
                    }
                }
                Divider()
                Button("Reset style to defaults") {
                    model.updateStyle { s in
                        let crop = s.cropRect
                        s = StyleConfig()
                        s.cropRect = crop
                    }
                }
            } label: {
                Label("Presets", symbol: "square.stack.3d.up")
            }
            .toolbarButton()
            .tip("Style presets")
            .onAppear { presetNames = PresetStore.names() }

            AIToolbarButton()

            Button {
                model.pause()
                exportJob.reset()
                showExport = true
            } label: {
                Text("Export")
                    .padding(.horizontal, 6)
            }
            .prominentButton()
            .controlSize(.regular)
            .keyboardShortcut(shortcuts.combo(.export)?.swiftUI)
            .tip("Export\(shortcuts.hint(.export))")
        }
        .flatItems()
        // Last, so it sits at the far right of the toolbar. A native button like
        // Export, so it gets the same shape; only the colour and icon differ.
        ToolbarItem(placement: .primaryAction) {
            CoffeeToolbarButton()
        }
        .flatItems()
    }

    /// Undo and redo: one segmented control, or two pills in graphite.
    @ViewBuilder
    private func toolbarPair<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if Theme.isGraphite { HStack(spacing: 4) { content() } } else { ControlGroup { content() } }
    }

    private func editButtons(compact: Bool) -> some View {
        HStack(spacing: 14) {
            Button { model.splitAtPlayhead() } label: {
                if compact { symbolImage("scissors") } else { Label("Split", symbol: "scissors") }
            }
            .keyboardShortcut(shortcuts.combo(.split)?.swiftUI)
            .tip("Split at playhead\(shortcuts.hint(.split))")
            Button { model.addZoom() } label: {
                if compact { symbolImage("plus.magnifyingglass") } else { Label("Zoom", symbol: "plus.magnifyingglass") }
            }
            .keyboardShortcut(shortcuts.combo(.addZoom)?.swiftUI)
            .tip("Add zoom at playhead\(shortcuts.hint(.addZoom))")
        }
        .fixedSize()
    }

    private var transport: some View {
        HStack(spacing: 14) {
            Button { model.step(frames: -1) } label: { symbolImage("backward.frame.fill") }
                .buttonStyle(.borderless)
                .tip("Previous frame (←)")
            Button { model.togglePlay() } label: {
                symbolImage(model.isPlaying ? "pause.fill" : "play.fill", size: 22).font(.system(size: 18))
                    .frame(width: 22)
            }
            .buttonStyle(.borderless)
            .tip("Play / pause (Space)")
            Button { model.step(frames: 1) } label: { symbolImage("forward.frame.fill") }
                .buttonStyle(.borderless)
                .tip("Next frame (→)")

            Text("\(formatTime(model.playhead)) / \(formatTime(model.duration))")
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()

            Toggle(isOn: $model.loopPlayback) { symbolImage("repeat") }
                .onOffButton()
                .tip("Loop playback")

            PreviewQualityMenu(model: model)

            Spacer()

            // Icons only when the row is too narrow for the words.
            ViewThatFits(in: .horizontal) {
                editButtons(compact: false)
                editButtons(compact: true)
            }

            Button(role: .destructive) { deleteSelection() } label: { symbolImage("trash") }
                .disabled(model.multiSelection.isEmpty)
                .tip("Delete selected item (⌫)")
        }
        // Playback stays neutral; the accent is for what is selected or on.
        .tint(Theme.isGraphite ? Color.white.opacity(0.9) : nil)
        .controlSize(.regular)
    }

    /// Space / Delete / arrows, handled here rather than as button
    /// shortcuts so they never steal keystrokes from text fields.
    private func handleKey(_ keyCode: UInt16) -> Bool {
        switch keyCode {
        case 49: model.togglePlay()
        case 51, 117: deleteSelection()
        case 123: model.step(frames: -1)
        case 124: model.step(frames: 1)
        default: return false
        }
        return true
    }

    private func deleteSelection() {
        model.deleteSelected()
    }
}

/// The composited live preview: an AVPlayerLayer showing the player whose
/// video composition runs our custom compositor.
struct PreviewArea: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        PlayerLayerView(player: model.player)
            .aspectRatio(model.previewCanvas.width / max(1, model.previewCanvas.height), contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: Theme.isGraphite ? 14 : 8, style: .continuous))
            .shadow(color: .black.opacity(Theme.isGraphite ? 0 : 0.35), radius: 10, y: 4)
            .contentShape(Rectangle())
            .onTapGesture { model.togglePlay() }
            // Over the tap above, so clicking an annotation selects it instead of playing.
            .overlay(AnnotationOverlay(model: model))
            .overlay(CardOverlay(model: model))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerNSView {
        let view = PlayerNSView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: PlayerNSView, context: Context) {
        if nsView.playerLayer.player !== player { nsView.playerLayer.player = player }
    }

    final class PlayerNSView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer = CALayer()
            layer?.backgroundColor = NSColor.black.cgColor
            playerLayer.videoGravity = .resizeAspect
            layer?.addSublayer(playerLayer)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }
}

/// Window-scoped key handler that ignores events while a text field is
/// being edited.
struct EditorKeyMonitor: NSViewRepresentable {
    let onKey: (UInt16) -> Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.view = view
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let window = context.coordinator.view?.window, event.window === window,
                  event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                  !(window.firstResponder is NSText) else { return event }
            return context.coordinator.onKey(event.keyCode) ? nil : event
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onKey = onKey
    }

    func makeCoordinator() -> Coordinator { Coordinator(onKey: onKey) }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    final class Coordinator {
        var onKey: (UInt16) -> Bool
        weak var view: NSView?
        var monitor: Any?
        init(onKey: @escaping (UInt16) -> Bool) { self.onKey = onKey }
    }
}

/// Preview sharpness in the playback bar. Lower it if playback stutters; it
/// never changes the exported video.
private struct PreviewQualityMenu: View {
    @ObservedObject var model: EditorModel
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        Menu {
            Picker("Preview quality", selection: Binding(
                get: { settings.previewQuality },
                set: { quality in
                    settings.previewQuality = quality
                    Task { await model.rebuildComposition() }
                })) {
                ForEach(PreviewQuality.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
            Divider()
            Text("Only changes the preview. Exports always use full quality.")
        } label: {
            Label("Preview \(settings.previewQuality.shortLabel)", symbol: "sparkles.tv", baked: .labelColor)
                .labelStyle(.titleAndIcon)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .tip("Preview quality: lower it if playback stutters. Exports are not affected.")
    }
}


/// "Custom size…" from the toolbar's aspect ratio menu: the exact pixel size of the
/// exported video. Applying it switches the project to the custom size (one undo step).
struct CustomSizeSheet: View {
    @ObservedObject var model: EditorModel
    @Binding var isPresented: Bool
    @State private var widthText = ""
    @State private var heightText = ""
    @FocusState private var focus: SizeField?
    private enum SizeField { case width, height }

    /// ↑/↓ (⇧ for 10) in a size field steps the typed number; OK applies it as before.
    private func stepped(_ text: String, _ direction: Int, _ flags: NSEvent.ModifierFlags) -> String {
        let n = (Int(text.filter(\.isNumber)) ?? 0) + direction * (flags.contains(.shift) ? 10 : 1)
        return String(min(max(n, range.lowerBound), range.upperBound))
    }

    private static let quickPicks: [(String, Int, Int)] = [
        ("1920 × 1080", 1920, 1080), ("1080 × 1920", 1080, 1920), ("1080 × 1080", 1080, 1080),
        ("1080 × 1350", 1080, 1350), ("1280 × 720", 1280, 720), ("2560 × 1440", 2560, 1440),
    ]

    private var range: ClosedRange<Int> { StyleConfig.customSizeRange }
    private var width: Int { Int(widthText.filter(\.isNumber)) ?? 0 }
    private var height: Int { Int(heightText.filter(\.isNumber)) ?? 0 }
    private var isValid: Bool { range.contains(width) && range.contains(height) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Custom size").font(.headline)
            HStack(spacing: 8) {
                Text("Width")
                TextField("Width", text: $widthText)
                    .textFieldStyle(.roundedBorder).frame(width: 80).multilineTextAlignment(.trailing)
                    .focused($focus, equals: .width)
                    .arrowKeySteps(active: focus == .width) { d, f in widthText = stepped(widthText, d, f) }
                Button {
                    swap(&widthText, &heightText)
                } label: { symbolImage("arrow.left.arrow.right") }
                .buttonStyle(.borderless)
                .tip("Swap width and height")
                Text("Height")
                TextField("Height", text: $heightText)
                    .textFieldStyle(.roundedBorder).frame(width: 80).multilineTextAlignment(.trailing)
                    .focused($focus, equals: .height)
                    .arrowKeySteps(active: focus == .height) { d, f in heightText = stepped(heightText, d, f) }
                Text("px").foregroundStyle(.secondary)
            }
            Menu("Common sizes") {
                ForEach(Self.quickPicks, id: \.0) { pick in
                    Button(pick.0) { widthText = String(pick.1); heightText = String(pick.2) }
                }
            }
            .fixedSize()
            Text(isValid
                 ? "The video is exported at exactly this size\((width % 2 == 1 || height % 2 == 1) ? ", odd numbers rounded up by 1 px" : "")."
                 : "Width and height must be between \(String(range.lowerBound)) and \(String(range.upperBound)) px.")
                .font(.caption)
                .foregroundStyle(isValid ? Color.secondary : Color.orange)
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button("Apply") {
                    model.updateStyle { s in
                        s.customWidth = width
                        s.customHeight = height
                        s.aspectRatio = .custom
                    }
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid)
            }
        }
        .padding(20)
        .frame(width: 420)
        .panelBackground()
        .appStyle()
        .onAppear {
            let style = model.project.style
            if style.aspectRatio == .custom {
                widthText = String(style.customWidth); heightText = String(style.customHeight)
            } else {
                // Start from the size the video has now at 1080p.
                let size = model.renderState.canvasSize(shortSide: 1080)
                widthText = String(Int(size.width)); heightText = String(Int(size.height))
            }
        }
    }
}
