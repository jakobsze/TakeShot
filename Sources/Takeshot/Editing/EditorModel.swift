import Foundation
import AVFoundation
import AppKit
import Combine

enum EditorSelection: Hashable {
    case clip(UUID)
    case zoom(UUID)
    case mask(UUID)
    case layout(UUID)
    case caption(UUID)
    case annotation(UUID)
    /// The intro or outro title card.
    case card(TitleCardKind)
}

/// All editor state for one project: the project document with undo/redo,
/// the live AVPlayer preview (driven by the same compositor as export), and
/// every editing operation.
@MainActor
final class EditorModel: ObservableObject {
    @Published private(set) var project: Project
    /// Output (edited timeline) time in seconds.
    @Published private(set) var playhead: Double = 0
    /// Output time under the mouse while it hovers over the timeline. The
    /// preview shows that frame; the playhead stays where it is.
    @Published private(set) var hoverTime: Double?
    private var scrubTarget: Double?
    private var isScrubbing = false
    @Published private(set) var isPlaying = false
    /// The primary selection (what the inspector edits). Setting it directly
    /// replaces any multi-selection; use `select(_:extend:)` to add to it.
    @Published var selection: EditorSelection? {
        didSet {
            if !extendingSelection { multiSelection = selection.map { [$0] } ?? [] }
        }
    }
    /// Everything selected on the timeline (always includes `selection`).
    @Published private(set) var multiSelection: Set<EditorSelection> = []
    private var extendingSelection = false
    @Published private(set) var waveform: [Float] = [] {
        didSet { waveformScale = max(0.002, waveform.max() ?? 1) }
    }
    private var waveformScale: Float = 1
    @Published var busyMessage: String?
    @Published var showPrivateDetails = false
    @Published var errorMessage: String?
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published var loopPlayback = false
    @Published private(set) var renderState: RenderState
    @Published private(set) var previewCanvas: CGSize = CGSize(width: 1280, height: 720)

    let folder: URL
    let events: [InputEvent]
    let player = AVPlayer()
    private let cursorLog: CursorShapeLog?
    private let cursorImages: [Int: CursorImage]
    private let defaultArrow: CursorImage
    private let recordingSize: CGSize
    let box: RenderStateBox

    private var undoStack: [Project] = []
    private var redoStack: [Project] = []
    private var lastCoalesceKey: String?
    private var lastCoalesceTime = Date.distantPast
    private var stateGeneration = 0
    private var compositionGeneration = 0
    private var saveWorkItem: DispatchWorkItem?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?


    static func load(folder: URL) async throws -> EditorModel {
        let project = try Project.load(from: folder)
        let eventsURL = folder.appendingPathComponent("events.json")
        let events = (try? JSONDecoder().decode(InputEventLog.self, from: Data(contentsOf: eventsURL)).events) ?? []
        let (log, images) = RenderAssets.loadRecordedCursors(folder: folder)
        let asset = AVURLAsset(url: folder.appendingPathComponent(project.screenFileName))
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "Editor", code: 1, userInfo: [NSLocalizedDescriptionKey: "The recording has no video track"])
        }
        let size = try await track.load(.naturalSize)
        let model = EditorModel(folder: folder, project: project, events: events, cursorLog: log, cursorImages: images, recordingSize: size)
        await model.rebuildComposition()
        model.loadWaveform()
        return model
    }

    private init(folder: URL, project: Project, events: [InputEvent], cursorLog: CursorShapeLog?, cursorImages: [Int: CursorImage], recordingSize: CGSize) {
        self.folder = folder
        self.project = project
        self.events = events
        self.cursorLog = cursorLog
        self.cursorImages = cursorImages
        self.defaultArrow = RenderAssets.defaultArrow
        self.recordingSize = recordingSize
        let state = RenderState(project: project, folder: folder, events: events, cursorLog: cursorLog, cursorImages: cursorImages,
                                defaultArrow: RenderAssets.defaultArrow, recordingSize: recordingSize)
        self.renderState = state
        self.box = RenderStateBox(state, highQuality: AppSettings.shared.previewQuality.highQualityScaling)
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying else { return }
                self.playhead = CMTimeGetSeconds(time)
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, (note.object as? AVPlayerItem) === self.player.currentItem else { return }
                if self.loopPlayback {
                    self.player.seek(to: .zero)
                    self.player.play()
                } else {
                    self.isPlaying = false
                    self.playhead = self.duration
                }
            }
        }
    }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }

    var duration: Double { renderState.clipMap.outputDuration }
    var style: StyleConfig { project.style }
    var sourceTimeAtPlayhead: Double { renderState.clipMap.sourceTime(atOutput: playhead) }

    // MARK: - Playback

    func togglePlay() {
        if isPlaying {
            player.pause()
            isPlaying = false
            playhead = CMTimeGetSeconds(player.currentTime())
        } else {
            if playhead >= duration - 0.05 {
                seek(to: 0)
            } else if hoverTime != nil {
                // The player is showing the hovered frame; play from the playhead.
                seek(to: playhead)
            }
            hoverTime = nil
            isPlaying = true
            player.play()
        }
    }

    func pause() {
        guard isPlaying else { return }
        player.pause()
        isPlaying = false
    }

    func seek(to t: Double) {
        let clamped = min(max(0, t), max(0, duration))
        playhead = clamped
        seekAfterRebuild = nil
        scrubTarget = nil
        player.seek(to: CompositionBuilder.time(clamped), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Hover preview: shows the frame at `t` without moving the playhead, or
    /// goes back to the playhead's frame when `t` is nil. Does nothing while
    /// playing.
    func previewHover(at t: Double?) {
        // The drag test must not depend on where the real mouse is.
        if ProcessInfo.processInfo.environment["TAKESHOT_TEST_WINDOW_DRAG"] != nil { return }
        guard !isPlaying else {
            if hoverTime != nil { hoverTime = nil }
            return
        }
        let target = t.map { min(max(0, $0), max(0, duration)) }
        guard target != hoverTime else { return }
        hoverTime = target
        scrub(to: target ?? playhead)
    }

    /// Seeks one at a time and skips to the newest target: the mouse moves
    /// faster than the compositor renders frames, and queuing every seek
    /// made the preview lag behind the pointer.
    private func scrub(to t: Double) {
        scrubTarget = t
        guard !isScrubbing else { return }
        isScrubbing = true
        Task { [weak self] in
            while let self, let target = self.scrubTarget {
                self.scrubTarget = nil
                await self.player.seek(to: CompositionBuilder.time(target), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            self?.isScrubbing = false
        }
    }

    func step(frames: Int) {
        pause()
        seek(to: playhead + Double(frames) / 60)
    }

    /// Forces the paused preview to re-render the current frame.
    /// Forces the preview to redraw the current frame with the latest
    /// settings. Seeking to the time the player is already at is a no-op in
    /// AVPlayer (the canvas only updated after scrubbing), so the video
    /// composition is re-assigned instead, which makes AVFoundation request
    /// the frame from our compositor again, paused or playing.
    private func refreshFrame() {
        guard let item = player.currentItem,
              let composition = item.videoComposition?.mutableCopy() as? AVMutableVideoComposition else { return }
        // The crop decides the picture's shape with the Auto ratio; only the size to draw at changes
        // then, not the composition.
        let canvas = box.state.canvasSize(shortSide: AppSettings.shared.previewQuality.shortSide)
        if composition.renderSize != canvas { composition.renderSize = canvas }
        if previewCanvas != canvas { previewCanvas = canvas }
        item.videoComposition = composition
        if !isPlaying {
            player.seek(to: CompositionBuilder.time(hoverTime ?? playhead), toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    // MARK: - Document changes

    /// Applies an edit with undo support. Rapid changes sharing a
    /// `coalesce` key (e.g. a slider drag) collapse into one undo step.
    func mutate(_ coalesce: String? = nil, _ change: (inout Project) -> Void) {
        let current = liveProject ?? project
        var next = current
        change(&next)
        guard !projectsEqual(next, current) else { return }
        let now = Date()
        if !(coalesce != nil && coalesce == lastCoalesceKey && now.timeIntervalSince(lastCoalesceTime) < 1.0) {
            undoStack.append(project)
            if undoStack.count > 200 { undoStack.removeFirst() }
            redoStack.removeAll()
        }
        lastCoalesceKey = coalesce
        lastCoalesceTime = now
        if liveEditing {
            // Mid-drag: only the preview follows; `project` is published on release.
            liveProject = next
            refreshPreview(for: next)
            return
        }
        apply(next)
    }

    // MARK: Live edits (slider drags)

    /// While a slider is dragged, edits update the preview but not the
    /// published `project`. Republishing on every step redrew the whole
    /// inspector mid-drag, and on newer macOS the grouped form then flickered
    /// into an unstyled, wider layout. The final value is applied on release.
    private var liveEditing = false
    private var liveProject: Project?

    func setLiveEditing(_ editing: Bool) {
        if editing {
            liveEditing = true
        } else {
            liveEditing = false
            if let next = liveProject {
                liveProject = nil
                apply(next)
            }
        }
    }

    private func refreshPreview(for next: Project) {
        if needsNewComposition(project, next) {
            Task { await rebuildComposition(using: next) }
        } else {
            rebuildRenderState(using: next)
        }
    }

    // MARK: Crop preview

    private var cropDraft: CGRect?
    private var isPreviewingCrop = false

    /// Shows a crop that isn't applied yet (a drag of the crop box, a number being typed) on the main
    /// preview, without changing the project; nil goes back to the project's own. One frame at a time,
    /// always the newest crop, so a fast drag doesn't queue up.
    func previewCrop(_ rect: CGRect?) {
        guard let rect else {
            let shown = cropDraft != nil || box.state.project.style.cropRect != project.style.cropRect
            cropDraft = nil
            if shown { rebuildRenderState() }
            return
        }
        cropDraft = rect
        guard !isPreviewingCrop else { return }
        isPreviewingCrop = true
        Task { [weak self] in
            while let self, let crop = self.cropDraft, crop != self.box.state.project.style.cropRect {
                var next = self.project
                next.style.cropRect = crop
                self.stateGeneration += 1
                let generation = self.stateGeneration, project = next
                let folder = self.folder, events = self.events, log = self.cursorLog, images = self.cursorImages, arrow = self.defaultArrow, size = self.recordingSize
                let state = await Task.detached(priority: .userInitiated) {
                    RenderState(project: project, folder: folder, events: events, cursorLog: log, cursorImages: images, defaultArrow: arrow, recordingSize: size)
                }.value
                // Something newer (the crop was applied, an undo) is being drawn instead.
                guard generation == self.stateGeneration, self.cropDraft != nil else { continue }
                self.box.state = state
                self.refreshFrame()
                if !self.isPlaying {
                    await self.player.seek(to: CompositionBuilder.time(self.hoverTime ?? self.playhead), toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }
            self?.isPreviewingCrop = false
        }
    }

    func updateStyle(_ coalesce: String? = nil, _ change: (inout StyleConfig) -> Void) {
        mutate(coalesce) { change(&$0.style) }
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(project)
        lastCoalesceKey = nil
        apply(previous)
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(project)
        lastCoalesceKey = nil
        apply(next)
    }

    private func projectsEqual(_ a: Project, _ b: Project) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(a)) == (try? encoder.encode(b))
    }

    private func apply(_ next: Project) {
        let previous = project
        project = next
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        if case .clip(let id)? = selection, !next.clips.contains(where: { $0.id == id }) { selection = nil }
        if case .zoom(let id)? = selection, !next.zoomRanges.contains(where: { $0.id == id }) { selection = nil }
        if case .mask(let id)? = selection, !next.masks.contains(where: { $0.id == id }) { selection = nil }
        if case .layout(let id)? = selection, !next.layouts.contains(where: { $0.id == id }) { selection = nil }
        let surviving = multiSelection.filter { exists($0, in: next) }
        if surviving != multiSelection {
            extendingSelection = true
            multiSelection = surviving
            if let current = selection, !surviving.contains(current) { selection = surviving.first }
            extendingSelection = false
        }
        scheduleSave()
        // The intro's length moves the whole video in output time: keep the playhead on the same
        // video frame (from where it will be once a rebuild still waiting is done).
        let leadChange = next.style.cardLength(.intro) - previous.style.cardLength(.intro)
        let target = seekAfterRebuild ?? playhead
        if abs(leadChange) > 0.0005, target >= previous.style.cardLength(.intro) {
            seekAfterRebuild = max(0, target + leadChange)
        }

        if needsNewComposition(previous, next) {
            Task { await rebuildComposition() }
        } else {
            rebuildRenderState()
        }
    }

    private func needsNewComposition(_ a: Project, _ b: Project) -> Bool {
        let sa = a.style, sb = b.style
        let videoBackgroundChanged = (sa.backgroundType == .video || sb.backgroundType == .video)
            && (sa.backgroundType != sb.backgroundType || sa.backgroundVideoPath != sb.backgroundVideoPath)
        // Cards add their own time before and after the clips; the card video track is laid out at their times.
        let cardVideoChanged = sa.cardLength(.intro) != sb.cardLength(.intro) || sa.cardLength(.outro) != sb.cardLength(.outro)
            || sa.titleCardVideo != sb.titleCardVideo
        return a.clips != b.clips || videoBackgroundChanged || cardVideoChanged
            || sa.aspectRatio != sb.aspectRatio
            || sa.customWidth != sb.customWidth || sa.customHeight != sb.customHeight
            || sa.masterVolume != sb.masterVolume || sa.microphoneVolume != sb.microphoneVolume || sa.systemAudioVolume != sb.systemAudioVolume
            || sa.muteMicrophone != sb.muteMicrophone || sa.muteSystemAudio != sb.muteSystemAudio || sa.improveMicrophone != sb.improveMicrophone
            || sa.backgroundMusicPath != sb.backgroundMusicPath || sa.backgroundMusicVolume != sb.backgroundMusicVolume || sa.muteBackgroundMusic != sb.muteBackgroundMusic
            || sa.duckMusic != sb.duckMusic || sa.duckMusicBy != sb.duckMusicBy
            || sa.clickSound != sb.clickSound || sa.clickSoundVolume != sb.clickSoundVolume || sa.hideCursor != sb.hideCursor
            || (sa.clickSound && (sa.removeCursorShake != sb.removeCursorShake))
    }

    private func makeState(_ project: Project) -> RenderState {
        RenderState(project: project, folder: folder, events: events, cursorLog: cursorLog, cursorImages: cursorImages,
                    defaultArrow: defaultArrow, recordingSize: recordingSize)
    }

    /// Recomputes motion tracks off the main thread, then refreshes the preview.
    private func rebuildRenderState(using override: Project? = nil) {
        stateGeneration += 1
        let generation = stateGeneration
        let project = override ?? self.project
        // A live (mid-drag) preview only feeds the renderer; publishing it would
        // redraw the inspector on every step. It is published on release.
        let live = override != nil
        let folder = self.folder, events = self.events, log = cursorLog, images = cursorImages, arrow = defaultArrow, size = recordingSize
        Task.detached(priority: .userInitiated) {
            let state = RenderState(project: project, folder: folder, events: events, cursorLog: log, cursorImages: images, defaultArrow: arrow, recordingSize: size)
            await MainActor.run {
                guard generation == self.stateGeneration else { return }
                if !live { self.renderState = state }
                self.box.state = state
                self.refreshFrame()
            }
        }
    }

    func rebuildComposition(using override: Project? = nil) async {
        compositionGeneration += 1
        let generation = compositionGeneration
        stateGeneration += 1
        let state = makeState(override ?? project)
        if override == nil { renderState = state }
        box.state = state
        let quality = AppSettings.shared.previewQuality
        box.highQuality = quality.highQualityScaling
        let canvas = state.canvasSize(shortSide: quality.shortSide)
        do {
            let built = try await CompositionBuilder.build(state: state, box: box, renderSize: canvas, fps: 60)
            guard generation == compositionGeneration else { return }
            let item = AVPlayerItem(asset: built.composition)
            // The crop may have changed while this was being built (that doesn't start a new build).
            let canvas = box.state.canvasSize(shortSide: quality.shortSide)
            built.videoComposition.renderSize = canvas
            item.videoComposition = built.videoComposition
            item.audioMix = built.audioMix
            item.audioTimePitchAlgorithm = .spectral
            let wasPlaying = isPlaying
            player.pause()
            player.replaceCurrentItem(with: item)
            previewCanvas = canvas
            playhead = min(seekAfterRebuild ?? playhead, built.outputDuration)
            seekAfterRebuild = nil
            await player.seek(to: CompositionBuilder.time(playhead), toleranceBefore: .zero, toleranceAfter: .zero)
            if wasPlaying { player.play() }
        } catch {
            errorMessage = "Couldn't build preview: \(error.localizedDescription)"
        }
    }

    private func scheduleSave() {
        saveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            try? self.project.save(to: self.folder)
            AppSettings.shared.rememberLastStyle(self.project.style)
        }
        saveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    func saveNow() {
        saveWorkItem?.cancel()
        try? project.save(to: folder)
    }

    // MARK: - Waveform

    private func loadWaveform() {
        let project = self.project
        let folder = self.folder
        Task.detached(priority: .utility) {
            var combined: [Float] = []
            if project.hasSystemAudio {
                combined = await AudioTools.peaks(url: folder.appendingPathComponent(project.screenFileName))
            }
            if let source = project.micSource {
                let mic = await AudioTools.peaks(url: folder.appendingPathComponent(source.fileName))
                if (mic.max() ?? 0) < 0.0005 {
                    await MainActor.run {
                        self.errorMessage = "The microphone recorded silence. Check the mic you picked (Bluetooth headsets often send no audio while playing music) and its input level in System Settings › Sound."
                    }
                }
                let shift = Int((source.offset * AudioTools.peaksPerSecond).rounded())
                let count = max(combined.count, mic.count + max(0, shift))
                if combined.count < count { combined += [Float](repeating: 0, count: count - combined.count) }
                for (i, v) in mic.enumerated() {
                    let j = i + shift
                    if j >= 0 && j < count { combined[j] = max(combined[j], v) }
                }
            }
            let result = combined
            await MainActor.run { self.waveform = result }
        }
    }

    /// Display level (0...1) around source time `s`, normalized to the
    /// recording's own loudest moment so quiet mics still show a shape.
    func waveformPeak(source s: Double) -> Float {
        let i = Int(s * AudioTools.peaksPerSecond)
        guard i >= 0, i < waveform.count else { return 0 }
        return sqrt(min(1, waveform[i] / waveformScale))
    }

    // MARK: - Selection

    private func exists(_ item: EditorSelection, in project: Project) -> Bool {
        switch item {
        case .clip(let id): return project.clips.contains { $0.id == id }
        case .zoom(let id): return project.zoomRanges.contains { $0.id == id }
        case .mask(let id): return project.masks.contains { $0.id == id }
        case .layout(let id): return project.layouts.contains { $0.id == id }
        case .caption(let id): return project.captions.contains { $0.id == id }
        case .annotation(let id): return project.annotations.contains { $0.id == id }
        case .card(let kind): return project.style.hasCard(kind)
        }
    }

    func isSelected(_ item: EditorSelection) -> Bool { multiSelection.contains(item) }

    /// Click selection. With `extend` (Shift or ⌘ held) the item is added to
    /// or removed from the current selection instead of replacing it.
    func select(_ item: EditorSelection, extend: Bool) {
        guard extend else {
            selection = item
            return
        }
        extendingSelection = true
        if multiSelection.contains(item), multiSelection.count > 1 {
            multiSelection.remove(item)
            if selection == item { selection = multiSelection.first }
        } else {
            multiSelection.insert(item)
            selection = item
        }
        extendingSelection = false
    }

    /// Replaces the selection with a set of items (marquee selection).
    func selectMany(_ items: Set<EditorSelection>) {
        guard items != multiSelection else { return }
        extendingSelection = true
        multiSelection = items
        if selection == nil || !items.contains(selection!) { selection = items.first }
        if items.isEmpty { selection = nil }
        extendingSelection = false
    }

    func clearSelection() { selection = nil }

    /// Deletes every selected item as one undo step.
    func deleteSelected() {
        let items = multiSelection
        guard !items.isEmpty else { return }
        var blockedLastClip = false
        mutate { p in
            for item in items {
                switch item {
                case .clip(let id):
                    if p.clips.count > 1 { p.clips.removeAll { $0.id == id } } else { blockedLastClip = true }
                case .zoom(let id): p.zoomRanges.removeAll { $0.id == id }
                case .mask(let id): p.masks.removeAll { $0.id == id }
                case .layout(let id): p.layouts.removeAll { $0.id == id }
                case .caption(let id): p.captions.removeAll { $0.id == id }
                case .annotation(let id): p.annotations.removeAll { $0.id == id }
                case .card(.intro): p.style.introTitle = ""; p.style.introSubtitle = ""
                case .card(.outro): p.style.outroTitle = ""; p.style.outroSubtitle = ""
                }
            }
        }
        if blockedLastClip { errorMessage = "Can't delete the only remaining segment." }
        selection = nil
        seek(to: min(playhead, duration))
    }

    /// Start/end (source time) of a selectable range item; nil for clips.
    func rangeTimes(of item: EditorSelection) -> (start: Double, end: Double)? {
        switch item {
        case .zoom(let id): return project.zoomRanges.first { $0.id == id }.map { ($0.start, $0.end) }
        case .mask(let id): return project.masks.first { $0.id == id }.map { ($0.start, $0.end) }
        case .layout(let id): return project.layouts.first { $0.id == id }.map { ($0.start, $0.end) }
        case .caption(let id): return project.captions.first { $0.id == id }.map { ($0.start, $0.end) }
        case .annotation(let id): return project.annotations.first { $0.id == id }.map { ($0.start, $0.end) }
        case .clip, .card: return nil
        }
    }

    /// Moves several range items together by `delta` seconds from their
    /// drag-start positions (group drag on the timeline).
    func moveRanges(origins: [EditorSelection: (start: Double, end: Double)], delta: Double) {
        guard !origins.isEmpty else { return }
        let d = clampedGroupDelta(origins: origins, delta: delta)
        mutate("group-move") { p in
            for (item, o) in origins {
                switch item {
                case .zoom(let id):
                    if let i = p.zoomRanges.firstIndex(where: { $0.id == id }) { p.zoomRanges[i].start = o.start + d; p.zoomRanges[i].end = o.end + d }
                case .mask(let id):
                    if let i = p.masks.firstIndex(where: { $0.id == id }) { p.masks[i].start = o.start + d; p.masks[i].end = o.end + d }
                case .layout(let id):
                    if let i = p.layouts.firstIndex(where: { $0.id == id }) { p.layouts[i].start = o.start + d; p.layouts[i].end = o.end + d }
                case .caption(let id):
                    if let i = p.captions.firstIndex(where: { $0.id == id }) { p.captions[i].start = o.start + d; p.captions[i].end = o.end + d }
                case .annotation(let id):
                    if let i = p.annotations.firstIndex(where: { $0.id == id }) { p.annotations[i].start = o.start + d; p.annotations[i].end = o.end + d }
                case .clip, .card: break
                }
            }
        }
    }

    // MARK: - Title cards

    /// Adds the card with a placeholder title, selects it and shows it on the preview.
    func addCard(_ kind: TitleCardKind) {
        let added = !project.style.hasCard(kind)
        if added {
            updateStyle {
                if kind == .intro { $0.introTitle = "Title" } else { $0.outroTitle = "Thanks for watching" }
            }
        }
        selectCard(kind)
        // The card adds time: the player only reaches it once the preview is rebuilt.
        if added { seekAfterRebuild = cardEditTime(kind, total: project.clipMap.outputDuration) }
    }

    /// A paused time inside the card, clear of its fade.
    private func cardEditTime(_ kind: TitleCardKind, total: Double) -> Double? {
        guard let r = project.style.cardRange(kind, total: total) else { return nil }
        return kind == .intro ? min(r.end - 0.45, r.start + 0.1) : max(r.start + 0.45, r.end - 0.05)
    }

    /// Where the playhead goes once the pending preview rebuild is done (nil: it stays).
    private var seekAfterRebuild: Double?

    /// Selects a card and moves the playhead into it, so it can be edited on the preview.
    func selectCard(_ kind: TitleCardKind) {
        selection = .card(kind)
        guard let t = cardEditTime(kind, total: duration) else { return }
        pause()
        seek(to: t)
    }

    /// Sets a card's length (seconds), 0.5…30 s. The card adds that much time to the video.
    func setCardLength(_ kind: TitleCardKind, _ seconds: Double, coalesce: String? = nil) {
        let v = min(max(0.5, seconds), 30)
        updateStyle(coalesce) { if kind == .intro { $0.introDuration = v } else { $0.outroDuration = v } }
    }

    // MARK: - Clips

    func splitAtPlayhead() {
        let s = sourceTimeAtPlayhead
        guard let clip = project.clips.first(where: { s > $0.sourceStart + 0.05 && s < $0.sourceEnd - 0.05 }) else { return }
        mutate {
            guard let i = $0.clips.firstIndex(where: { $0.id == clip.id }) else { return }
            var left = clip
            left.sourceEnd = s
            var right = clip
            right.id = UUID()
            right.sourceStart = s
            $0.clips.replaceSubrange(i...i, with: [left, right])
        }
        if let right = project.clips.first(where: { abs($0.sourceStart - s) < 0.0001 }) {
            selection = .clip(right.id)
        }
    }

    func deleteClip(_ id: UUID) {
        guard project.clips.count > 1 else {
            errorMessage = "Can't delete the only remaining segment."
            return
        }
        mutate { $0.clips.removeAll { $0.id == id } }
        seek(to: min(playhead, duration))
    }

    func updateClip(_ id: UUID, coalesce: String? = nil, _ change: (inout Clip) -> Void) {
        mutate(coalesce.map { "\($0)-\(id)" }) { p in
            guard let i = p.clips.firstIndex(where: { $0.id == id }) else { return }
            change(&p.clips[i])
        }
    }

    /// Moves a clip edge, bounded by its neighbours and the recording.
    func trimClip(_ id: UUID, start: Double? = nil, end: Double? = nil) {
        guard let trimmed = clampedTrim(id, start: start, end: end) else { return }
        mutate("trim-\(id)") { p in
            guard let pi = p.clips.firstIndex(where: { $0.id == id }) else { return }
            p.clips[pi].sourceStart = trimmed.start
            p.clips[pi].sourceEnd = trimmed.end
        }
    }

    /// Where a clip's edges end up for a trim, kept between its neighbours and
    /// at least 0.1 s long. Shared by the timeline's live drag preview and `trimClip`.
    func clampedTrim(_ id: UUID, start: Double? = nil, end: Double? = nil) -> (start: Double, end: Double)? {
        let sorted = project.clips.sorted { $0.sourceStart < $1.sourceStart }
        guard let i = sorted.firstIndex(where: { $0.id == id }) else { return nil }
        let lower = i > 0 ? sorted[i - 1].sourceEnd : 0
        let upper = i + 1 < sorted.count ? sorted[i + 1].sourceStart : project.duration
        var s = sorted[i].sourceStart, e = sorted[i].sourceEnd
        if let start { s = min(max(lower, start), e - 0.1) }
        if let end { e = max(min(upper, end), s + 0.1) }
        return (s, e)
    }

    /// The group-move offset `moveRanges` will use: keeps the whole group inside the recording.
    func clampedGroupDelta(origins: [EditorSelection: (start: Double, end: Double)], delta: Double) -> Double {
        // Zooms may sit partly outside the video; everything else stays inside it.
        var low = -Double.infinity, high = Double.infinity
        for (item, o) in origins {
            var extra = 0.0
            if case .zoom = item { extra = ZoomRange.maxOverhang }
            low = max(low, -extra - o.start)
            high = min(high, project.duration + extra - o.end)
        }
        guard low <= high else { return 0 }
        return max(low, min(high, delta))
    }

    func resetCuts() {
        mutate { $0.clips = [Clip(sourceStart: 0, sourceEnd: $0.duration)] }
    }

    /// Removes source span [a, b] from the edit.
    private func cut(_ p: inout Project, from a: Double, to b: Double) {
        guard b - a > 0.02 else { return }
        var result: [Clip] = []
        for clip in p.clips.sorted(by: { $0.sourceStart < $1.sourceStart }) {
            if b <= clip.sourceStart || a >= clip.sourceEnd {
                result.append(clip)
                continue
            }
            if a > clip.sourceStart + 0.05 {
                var left = clip
                left.sourceEnd = a
                result.append(left)
            }
            if b < clip.sourceEnd - 0.05 {
                var right = clip
                right.id = UUID()
                right.sourceStart = b
                result.append(right)
            }
        }
        if !result.isEmpty { p.clips = result }
    }

    /// Applies `speed` to source span [a, b], splitting clips as needed.
    private func setSpeed(_ p: inout Project, from a: Double, to b: Double, speed: Double) {
        guard b - a > 0.05 else { return }
        var result: [Clip] = []
        for clip in p.clips.sorted(by: { $0.sourceStart < $1.sourceStart }) {
            let lo = max(a, clip.sourceStart), hi = min(b, clip.sourceEnd)
            guard hi - lo > 0.05 else {
                result.append(clip)
                continue
            }
            if lo > clip.sourceStart + 0.05 {
                var left = clip
                left.sourceEnd = lo
                result.append(left)
            }
            var mid = clip
            mid.id = UUID()
            mid.sourceStart = lo
            mid.sourceEnd = hi
            mid.speed = speed
            result.append(mid)
            if hi < clip.sourceEnd - 0.05 {
                var right = clip
                right.id = UUID()
                right.sourceStart = hi
                result.append(right)
            }
        }
        p.clips = result
    }

    func removeSilences(thresholdDb: Double, minDuration: Double) {
        guard !waveform.isEmpty else {
            errorMessage = "No audio waveform available for this recording."
            return
        }
        let spans = silentSpans(thresholdDb: thresholdDb, minDuration: minDuration)
        mutate { p in
            for (a, b) in spans.reversed() { self.cut(&p, from: a, to: b) }
        }
        seek(to: min(playhead, duration))
        busyMessage = nil
        if spans.isEmpty { errorMessage = "No silences longer than \(String(format: "%.1f", minDuration))s found." }
    }

    /// Quiet parts, in source time, leaving a little of each so speech doesn't run together.
    func silentSpans(thresholdDb: Double, minDuration: Double) -> [(Double, Double)] {
        let pad = 0.15
        return AudioTools.silences(peaks: waveform, thresholdDb: thresholdDb, minDuration: minDuration).map { ($0.0 + pad, $0.1 - pad) }
    }

    func speedUpTyping(factor: Double) {
        let runs = renderState.keys.typingRuns(events: events, offset: project.screenOffset)
        guard !runs.isEmpty else {
            errorMessage = "No sustained typing found in this recording."
            return
        }
        mutate { p in
            for (a, b) in runs {
                self.setSpeed(&p, from: a, to: b + 0.3, speed: factor)
            }
        }
    }

    // MARK: - For AI apps (`AITools`)

    /// Cuts source spans in one undo step.
    func cutSpans(_ spans: [(Double, Double)]) {
        mutate { p in
            for (a, b) in spans { self.cut(&p, from: a, to: b) }
        }
        seek(to: min(playhead, project.clipMap.outputDuration))
    }

    /// Sets the speed of source spans in one undo step.
    func setSpeed(_ speed: Double, spans: [(Double, Double)]) {
        mutate { p in
            for (a, b) in spans { self.setSpeed(&p, from: a, to: b, speed: speed) }
        }
    }

    var typingSpans: [(Double, Double)] {
        renderState.keys.typingRuns(events: events, offset: project.screenOffset).map { ($0.0, $0.1 + 0.3) }
    }

    /// The project exactly as it is now, ready to render. `renderState` follows an edit a moment later.
    func freshState() async -> RenderState {
        let project = liveProject ?? self.project
        let folder = self.folder, events = self.events, log = cursorLog, images = cursorImages, arrow = defaultArrow, size = recordingSize
        return await Task.detached(priority: .userInitiated) {
            RenderState(project: project, folder: folder, events: events, cursorLog: log, cursorImages: images, defaultArrow: arrow, recordingSize: size)
        }.value
    }

    // MARK: - Zoom ranges

    func addZoom(atOutput t: Double? = nil) {
        let s = renderState.clipMap.sourceTime(atOutput: t ?? playhead)
        if let existing = project.zoomRanges.first(where: { s >= $0.start && s <= $0.end }) {
            selection = .zoom(existing.id)
            return
        }
        let next = project.zoomRanges.filter { $0.start > s }.map(\.start).min() ?? project.duration
        let end = min(next - 0.05, s + 3)
        guard end - s > 0.3 else { return }
        var range = ZoomRange(start: s, end: end, scale: project.style.defaultZoom, mode: .auto)
        if let c = renderState.cursor.position(at: s) {
            range.targetX = c.x
            range.targetY = c.y
        }
        mutate { $0.zoomRanges.append(range); $0.zoomRanges.sort { $0.start < $1.start } }
        selection = .zoom(range.id)
    }

    func updateZoom(_ id: UUID, coalesce: String? = nil, _ change: (inout ZoomRange) -> Void) {
        mutate(coalesce.map { "\($0)-\(id)" }) { p in
            guard let i = p.zoomRanges.firstIndex(where: { $0.id == id }) else { return }
            change(&p.zoomRanges[i])
            // Zooms may reach a little outside the video (see ZoomRange.maxOverhang).
            p.zoomRanges[i].start = max(-ZoomRange.maxOverhang, p.zoomRanges[i].start)
            p.zoomRanges[i].end = min(p.duration + ZoomRange.maxOverhang, max(p.zoomRanges[i].start + 0.2, p.zoomRanges[i].end))
        }
    }

    /// While a zoom's level or target is edited in the inspector, the main preview should show
    /// that zoom: if the playhead isn't well inside it, pause and move the playhead to the zoom's
    /// middle (the zoom-in and zoom-out animations sit at its ends). Does nothing if it's already there.
    func showZoomInPreview(_ id: UUID) {
        guard let zoom = (liveProject ?? project).zoomRanges.first(where: { $0.id == id }) else { return }
        let start = max(0, zoom.start), end = min(project.duration, zoom.end)
        guard end > start else { return }
        let margin = min(0.6, (end - start) / 3)
        let now = sourceTimeAtPlayhead
        if now >= start + margin && now <= end - margin { return }
        pause()
        seek(to: renderState.clipMap.outputTimeClamped(atSource: (start + end) / 2))
    }

    /// Makes one zoom's blur settings the project defaults and clears every
    /// zoom's own overrides, as one undo step.
    func useBlurForAllZooms(_ id: UUID) {
        guard let source = project.zoomRanges.first(where: { $0.id == id }) else { return }
        mutate { p in
            if let v = source.zoomBlur { p.style.motionBlurZoom = v }
            if let v = source.motionBlur { p.style.motionBlurPan = v }
            for i in p.zoomRanges.indices { p.zoomRanges[i].zoomBlur = nil; p.zoomRanges[i].motionBlur = nil }
        }
    }

    func deleteZoom(_ id: UUID) {
        mutate { $0.zoomRanges.removeAll { $0.id == id } }
    }

    func regenerateAutoZooms() {
        mutate { p in p.zoomRanges = AutoZoomGenerator.generate(events: self.events, project: p) }
    }

    func removeAllZooms() {
        mutate { $0.zoomRanges = [] }
    }

    // MARK: - Masks & layouts

    func addMask(kind: MaskKind) {
        let s = sourceTimeAtPlayhead
        let mask = MaskRange(start: s, end: min(project.duration, s + 3), kind: kind)
        mutate { $0.masks.append(mask) }
        selection = .mask(mask.id)
    }

    /// Covers found private details, all in one undo step.
    func cover(_ findings: [PrivateFinding], with kind: MaskKind) {
        let masks = findings.flatMap(\.spans).map { span in
            MaskRange(start: span.start, end: span.end, kind: kind, x: span.rect.minX, y: span.rect.minY, w: span.rect.width, h: span.rect.height)
        }
        guard !masks.isEmpty else { return }
        mutate { $0.masks += masks }
    }

    /// The details that can be seen in the edited video: not only in parts cut out, and not already under a cover.
    func uncovered(_ findings: [PrivateFinding]) -> [PrivateFinding] {
        findings.compactMap { finding in
            let spans = finding.spans.filter { span in
                guard project.clips.contains(where: { $0.sourceStart < span.end && $0.sourceEnd > span.start }) else { return false }
                return !project.masks.contains { mask in
                    mask.kind != .highlight && mask.start <= span.start + 0.05 && mask.end >= span.end - 0.05
                        && mask.rect.insetBy(dx: -0.004, dy: -0.004).contains(span.rect)
                }
            }
            return spans.isEmpty ? nil : PrivateFinding(kind: finding.kind, text: finding.text, spans: spans, picture: finding.picture)
        }
    }

    func updateMask(_ id: UUID, coalesce: String? = nil, _ change: (inout MaskRange) -> Void) {
        mutate(coalesce.map { "\($0)-\(id)" }) { p in
            guard let i = p.masks.firstIndex(where: { $0.id == id }) else { return }
            change(&p.masks[i])
            var r = p.masks[i].rect.standardized
            r.size.width = min(1, max(0.02, r.width))
            r.size.height = min(1, max(0.02, r.height))
            r.origin.x = min(max(0, r.minX), 1 - r.width)
            r.origin.y = min(max(0, r.minY), 1 - r.height)
            p.masks[i].rect = r
            p.masks[i].end = max(p.masks[i].start + 0.2, p.masks[i].end)
        }
    }

    func deleteMask(_ id: UUID) {
        mutate { $0.masks.removeAll { $0.id == id } }
    }

    func addLayout(kind: LayoutKind) {
        let s = sourceTimeAtPlayhead
        let layout = LayoutRange(start: s, end: min(project.duration, s + 4), kind: kind)
        mutate { $0.layouts.append(layout) }
        selection = .layout(layout.id)
    }

    func updateLayout(_ id: UUID, coalesce: String? = nil, _ change: (inout LayoutRange) -> Void) {
        mutate(coalesce.map { "\($0)-\(id)" }) { p in
            guard let i = p.layouts.firstIndex(where: { $0.id == id }) else { return }
            change(&p.layouts[i])
            p.layouts[i].end = max(p.layouts[i].start + 0.3, p.layouts[i].end)
        }
    }

    func deleteLayout(_ id: UUID) {
        mutate { $0.layouts.removeAll { $0.id == id } }
    }

    // MARK: - Annotations

    func addText() {
        addAnnotation(Annotation(start: 0, end: 0, kind: .text, y: 0.16, text: "Your text", background: .dark, animation: .rise))
    }

    /// Points at the cursor when it is there, otherwise at the middle of the recording.
    func addArrow() {
        let s = sourceTimeAtPlayhead
        let space = renderState.annotationSpace(at: s, canvas: previewCanvas)
        let visible = space.content.intersection(CGRect(origin: .zero, size: previewCanvas)).insetBy(dx: 10, dy: 10)
        var tip = CGPoint(x: visible.midX, y: visible.midY)
        if let c = renderState.cursor.position(at: s) {
            let p = space.point(c.x, c.y, follows: true)
            if visible.contains(p) { tip = p }
        }
        // The tail goes towards the middle, so it isn't cut off at the video's edge.
        let reach = min(previewCanvas.width, previewCanvas.height) * 0.17
        let tail = CGPoint(x: tip.x + (tip.x > previewCanvas.width / 2 ? -reach : reach), y: tip.y + (tip.y > previewCanvas.height / 2 ? -reach : reach))
        let a = space.position(of: tip, follows: true), b = space.position(of: tail, follows: true)
        addAnnotation(Annotation(start: 0, end: 0, kind: .arrow, followsRecording: true, x: a.x, y: a.y, tailX: b.x, tailY: b.y,
                                 colorHex: "FF3B30", animation: .typewriter))
    }

    /// Copies the picture into the project, so it stays with it. `replacing`: swaps an existing one's file.
    func addImage(from url: URL, replacing id: UUID? = nil) {
        guard AnnotationRenderer.canRead(url) else {
            errorMessage = "“\(url.lastPathComponent)” isn't a picture Takeshot can read. Use PNG, JPEG or GIF."
            return
        }
        let file = UUID().uuidString + "." + url.pathExtension.lowercased()
        let target = folder.appendingPathComponent(Annotation.imageFolder, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: target.appendingPathComponent(file))
        } catch {
            errorMessage = "Couldn't add the picture: \(error.localizedDescription)"
            return
        }
        if let id {
            // The old file stays, for undo.
            updateAnnotation(id) { $0.imageFile = file; $0.imageName = url.lastPathComponent }
        } else {
            addAnnotation(Annotation(start: 0, end: 0, kind: .image, animation: .pop, imageFile: file, imageName: url.lastPathComponent))
        }
    }

    private func addAnnotation(_ new: Annotation) {
        var a = new
        a.start = min(sourceTimeAtPlayhead, max(0, project.duration - 1))
        a.end = min(project.duration, a.start + 4)
        mutate { $0.annotations.append(a) }
        selection = .annotation(a.id)
        showAnnotationInPreview(a.id)
    }

    func updateAnnotation(_ id: UUID, coalesce: String? = nil, _ change: (inout Annotation) -> Void) {
        mutate(coalesce.map { "\($0)-\(id)" }) { p in
            guard let i = p.annotations.firstIndex(where: { $0.id == id }) else { return }
            change(&p.annotations[i])
            p.annotations[i].start = max(0, min(p.annotations[i].start, p.duration - 0.2))
            p.annotations[i].end = min(p.duration, max(p.annotations[i].start + 0.2, p.annotations[i].end))
        }
    }

    func deleteAnnotation(_ id: UUID) {
        mutate { $0.annotations.removeAll { $0.id == id } }
    }

    func duplicateAnnotation(_ id: UUID) {
        guard var a = project.annotations.first(where: { $0.id == id }) else { return }
        a.id = UUID()
        for key in [\Annotation.x, \Annotation.y, \Annotation.tailX, \Annotation.tailY] { a[keyPath: key] += 0.03 }
        mutate { $0.annotations.append(a) }
        selection = .annotation(a.id)
    }

    /// Later ones are drawn over earlier ones.
    func bringAnnotationToFront(_ id: UUID) {
        mutate { p in
            guard let i = p.annotations.firstIndex(where: { $0.id == id }) else { return }
            p.annotations.append(p.annotations.remove(at: i))
        }
    }

    func setAnnotation(_ id: UUID, followsRecording: Bool) {
        let space = renderState.annotationSpace(at: sourceTimeAtPlayhead, canvas: previewCanvas)
        updateAnnotation(id) { space.setFollows(followsRecording, &$0) }
    }

    /// Moves the playhead to where the annotation is fully shown, unless it already is.
    /// Pauses on the mask when the playhead is outside it, so its box can be dragged.
    func showMaskInPreview(_ id: UUID) {
        guard let m = (liveProject ?? project).masks.first(where: { $0.id == id }) else { return }
        let map = (liveProject ?? project).clipMap
        let begin = map.outputTimeClamped(atSource: m.start), finish = map.outputTimeClamped(atSource: m.end)
        if playhead >= begin - 0.001 && playhead <= finish + 0.001 { return }
        pause()
        seek(to: min(finish, begin + 0.02))
    }

    func showAnnotationInPreview(_ id: UUID) {
        guard let a = (liveProject ?? project).annotations.first(where: { $0.id == id }) else { return }
        let map = (liveProject ?? project).clipMap
        let begin = map.outputTimeClamped(atSource: a.start), finish = map.outputTimeClamped(atSource: a.end)
        // Past the entrance, before the fade-out.
        let from = begin + a.entrance(length: finish - begin) + 0.02
        if playhead >= from - 0.001 && playhead <= max(from, finish - 0.3) { return }
        pause()
        seek(to: from)
    }

    // MARK: - Captions

    func generateCaptions() {
        busyMessage = "Transcribing audio on this Mac…"
        let project = self.project, folder = self.folder
        Task {
            do {
                let captions = try await Transcriber.transcribe(project: project, folder: folder) { done in
                    Task { @MainActor [weak self] in
                        guard let self, self.busyMessage != nil else { return }
                        self.busyMessage = "Transcribing audio on this Mac… \(Int(done * 100))%"
                    }
                }
                busyMessage = nil
                if captions.isEmpty {
                    errorMessage = "No speech was recognised."
                } else {
                    mutate { $0.captions = captions; $0.style.showCaptions = true }
                }
            } catch {
                busyMessage = nil
                errorMessage = error.localizedDescription
            }
        }
    }

    func updateCaption(_ id: UUID, text: String) {
        mutate("caption-\(id)") { p in
            guard let i = p.captions.firstIndex(where: { $0.id == id }) else { return }
            p.captions[i].text = text
        }
    }

    /// Adds a caption of your own at the playhead (2.5 s, or up to the next
    /// caption), turns captions on and selects it for typing.
    func addCaption(text: String = "New caption") {
        let s = sourceTimeAtPlayhead
        var e = min(project.duration, s + 2.5)
        if let next = project.captions.map(\.start).filter({ $0 > s + 0.05 }).min() { e = min(e, next) }
        e = max(e, min(project.duration, s + 0.5))
        let caption = CaptionSegment(start: s, end: e, text: text)
        mutate { p in
            p.captions.append(caption)
            p.captions.sort { $0.start < $1.start }
            p.style.showCaptions = true
        }
        selection = .caption(caption.id)
    }

    func updateCaptionTiming(_ id: UUID, coalesce: String? = nil, start: Double, end: Double) {
        mutate(coalesce.map { "\($0)-\(id)" }) { p in
            guard let i = p.captions.firstIndex(where: { $0.id == id }) else { return }
            p.captions[i].start = max(0, start)
            p.captions[i].end = min(p.duration, max(start + 0.2, end))
            p.captions.sort { $0.start < $1.start }
        }
    }

    /// Loads an SRT or WebVTT file. Its times are taken as times in the edited
    /// video (as exported), so they line up after cuts and speed changes.
    /// Returns the number of captions added.
    @discardableResult
    func importCaptions(from url: URL, replacing: Bool) throws -> Int {
        let cues = try CaptionFiles.parse(String(contentsOf: url, encoding: .utf8))
        let map = renderState.clipMap
        let imported = cues.compactMap { cue -> CaptionSegment? in
            let s = map.sourceTime(atOutput: min(cue.start, map.outputDuration))
            let e = map.sourceTime(atOutput: min(cue.end, map.outputDuration))
            guard e - s > 0.05 else { return nil }
            return CaptionSegment(start: s, end: e, text: cue.text)
        }
        guard !imported.isEmpty else { throw CaptionFiles.ParseError.noCues }
        mutate { p in
            if replacing { p.captions = [] }
            p.captions += imported
            p.captions.sort { $0.start < $1.start }
            p.style.showCaptions = true
        }
        return imported.count
    }

    func deleteCaption(_ id: UUID) {
        mutate { $0.captions.removeAll { $0.id == id } }
    }

    /// All transcribed words in source order.
    var transcriptWords: [CaptionWord] {
        project.captions.sorted { $0.start < $1.start }.flatMap { $0.words ?? [] }
    }

    /// Whether a word is still in the edit (not inside a cut).
    func isWordKept(_ word: CaptionWord) -> Bool {
        renderState.clipMap.outputTime(atSource: (word.start + word.end) / 2) != nil
    }

    /// Cuts the given words out of the video. Each cut reaches into the gaps
    /// around the word (but never into the neighbouring words), so no partial
    /// syllables are left behind. Neighbouring selected words become one cut.
    func cutWords(_ ids: Set<UUID>) {
        let spans = wordSpans(ids)
        guard !spans.isEmpty else { return }
        mutate { p in
            for (a, b) in spans.reversed() { self.cut(&p, from: a, to: b) }
        }
        seek(to: min(playhead, duration))
    }

    private func wordSpans(_ ids: Set<UUID>) -> [(Double, Double)] {
        let words = transcriptWords
        var spans: [(Double, Double)] = []
        for (i, w) in words.enumerated() where ids.contains(w.id) {
            let previousEnd = i > 0 ? words[i - 1].end : 0
            let nextStart = i + 1 < words.count ? words[i + 1].start : project.duration
            let a = max(previousEnd, w.start - 0.08), b = min(nextStart, w.end + 0.08)
            // One cut for words in a row, but never across a short word that stays.
            if let last = spans.last, i > 0, ids.contains(words[i - 1].id), a - last.1 < 0.25 { spans[spans.count - 1].1 = b } else { spans.append((a, b)) }
        }
        return spans
    }

    /// Filler words still in the edit, in source time.
    var fillerSpans: [(Double, Double)] {
        let map = project.clipMap
        return wordSpans(Set(transcriptWords.filter { $0.isFiller && map.outputTime(atSource: ($0.start + $0.end) / 2) != nil }.map(\.id)))
    }

    /// Cuts every filler word ("um", "uh"…) still in the edit. Returns how many.
    @discardableResult
    func removeFillerWords() -> Int {
        guard project.captions.contains(where: { $0.words != nil }) else {
            errorMessage = "Generate captions first: filler words are found in the transcript."
            return 0
        }
        let fillers = transcriptWords.filter { $0.isFiller && isWordKept($0) }
        guard !fillers.isEmpty else {
            errorMessage = "No filler words (um, uh…) found in the transcript."
            return 0
        }
        cutWords(Set(fillers.map(\.id)))
        return fillers.count
    }

    func clearCaptions() {
        mutate { $0.captions = [] }
    }

    // MARK: - Audio

    func setImproveMicrophone(_ enabled: Bool) {
        guard enabled else {
            updateStyle { $0.improveMicrophone = false }
            return
        }
        guard let name = project.micSource?.fileName else {
            errorMessage = "This recording has no microphone audio."
            return
        }
        let enhanced = folder.appendingPathComponent(AudioTools.enhancedMicFileName)
        if FileManager.default.fileExists(atPath: enhanced.path) {
            updateStyle { $0.improveMicrophone = true }
            return
        }
        busyMessage = "Enhancing microphone audio…"
        let folder = self.folder
        Task {
            do {
                try await AudioTools.enhanceMicrophone(folder: folder, micFileName: name)
                busyMessage = nil
                updateStyle { $0.improveMicrophone = true }
            } catch {
                busyMessage = nil
                errorMessage = "Couldn't enhance audio: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Cursor size changes

    func addCursorSize() {
        let s = renderState.clipMap.sourceTime(atOutput: playhead)
        let range = CursorSizeRange(start: s, end: min(project.duration, s + 3), scale: 2)
        mutate { $0.cursorSizes.append(range) }
    }

    func updateCursorSize(_ id: UUID, _ change: (inout CursorSizeRange) -> Void) {
        mutate("cursor-size-\(id)") { p in
            guard let i = p.cursorSizes.firstIndex(where: { $0.id == id }) else { return }
            change(&p.cursorSizes[i])
            p.cursorSizes[i].end = min(p.duration, max(p.cursorSizes[i].start + 0.2, p.cursorSizes[i].end))
        }
    }

    func deleteCursorSize(_ id: UUID) {
        mutate { $0.cursorSizes.removeAll { $0.id == id } }
    }

    // MARK: - Brand

    func applyBrand(_ name: String) {
        guard let (kit, logo) = BrandStore.load(name: name) else { return }
        updateStyle { kit.apply(to: &$0, logoPath: logo) }
    }

    // MARK: - Presets & misc

    /// Uses a music file. The first one in a recording with a voice gets quieter under it, and starts louder:
    /// under speech that is about as loud as music was without this.
    func setBackgroundMusic(_ url: URL) {
        let voice = project.micSource != nil
        updateStyle { style in
            if style.backgroundMusicPath == nil, voice {
                style.duckMusic = true
                if style.backgroundMusicVolume == StyleConfig().backgroundMusicVolume { style.backgroundMusicVolume = 0.3 }
            }
            style.backgroundMusicPath = url.path
        }
    }

    func applyPreset(_ name: String) {
        guard let next = style(project.style, applying: name) else { return }
        updateStyle { $0 = next }
    }

    /// `old` with a saved preset applied; nil when there is no such preset.
    func style(_ old: StyleConfig, applying name: String) -> StyleConfig? {
        guard var style = PresetStore.load(name: name) else { return nil }
        // A preset without music leaves the music, and how it sounds, as it is.
        if style.backgroundMusicPath == nil, old.backgroundMusicPath != nil {
            style.backgroundMusicPath = old.backgroundMusicPath
            style.backgroundMusicVolume = old.backgroundMusicVolume
            style.muteBackgroundMusic = old.muteBackgroundMusic
            style.duckMusic = old.duckMusic
            style.duckMusicBy = old.duckMusicBy
        }
        style.cropRect = old.cropRect
        return style
    }

    /// Dev hook: TAKESHOT_TEST_LIVE_REFRESH=1 flips a visible setting a few
    /// seconds after opening so live refresh can be checked by screenshot.
    /// Dev hook: TAKESHOT_TEST_MULTISELECT=1 selects every zoom/mask/layout, then
    /// group-moves them 0.5 s and logs before/after, to verify multi-select.
    func runMultiSelectSelfTest() {
        guard ProcessInfo.processInfo.environment["TAKESHOT_TEST_MULTISELECT"] == "1" else { return }
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            var items = Set<EditorSelection>()
            project.zoomRanges.forEach { items.insert(.zoom($0.id)) }
            project.masks.forEach { items.insert(.mask($0.id)) }
            project.layouts.forEach { items.insert(.layout($0.id)) }
            selectMany(items)
            var origins: [EditorSelection: (start: Double, end: Double)] = [:]
            for item in items { if let t = rangeTimes(of: item) { origins[item] = t } }
            let before = origins.values.map { String(format: "%.2f", $0.start) }.sorted()
            moveRanges(origins: origins, delta: -0.5)
            let after = items.compactMap { rangeTimes(of: $0) }.map { String(format: "%.2f", $0.start) }.sorted()
            NSLog("MULTITEST: selected=\(multiSelection.count) before=\(before) after=\(after)")
            if ProcessInfo.processInfo.environment["TAKESHOT_TEST_MULTISELECT_DELETE"] == "1" {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                NSLog("MULTITEST: before delete selected=\(multiSelection.count) primary=\(String(describing: selection))")
                deleteSelected()
                NSLog("MULTITEST: after delete zooms=\(project.zoomRanges.count) masks=\(project.masks.count) layouts=\(project.layouts.count) undo=\(canUndo)")
                undo()
                NSLog("MULTITEST: after undo zooms=\(project.zoomRanges.count) masks=\(project.masks.count) layouts=\(project.layouts.count)")
            }
        }
    }

    func runLiveRefreshSelfTest() {
        guard ProcessInfo.processInfo.environment["TAKESHOT_TEST_LIVE_REFRESH"] == "1" else { return }
        Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            NSLog("LIVETEST: changing background")
            updateStyle { $0.backgroundType = .color; $0.backgroundColorHex = "FF2D55" }
        }
    }

    func rename(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mutate("rename") { $0.name = trimmed }
    }

    /// Current preview geometry (canvas pixels) for overlay hit-testing.
    func previewGeometry() -> (geo: FrameGeometry, viewport: CGRect) {
        let state = renderState
        let geo = state.geometry(canvas: previewCanvas)
        let (scale, focal) = state.viewport.state(at: sourceTimeAtPlayhead)
        return (geo, ViewportTrack.viewportRect(scale: scale, focal: focal))
    }
}
