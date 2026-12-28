import Foundation
import QuartzCore
import ScreenCaptureKit
import AVFoundation

/// Orchestrates screen capture, camera/mic capture, cursor-shape sampling
/// and input-event tracking as one recording, writing everything into a
/// single project folder: screen.mov, webcam.mov (if any), events.json,
/// cursors.json + cursors/, project.json.
@MainActor
final class RecordingSession {
    private let screenEngine = ScreenCaptureEngine()
    private let phoneEngine = PhoneCaptureEngine()
    /// The one of the two that writes screen.mov.
    private var screen: any ScreenRecorder { isPhone ? phoneEngine : screenEngine }
    private var isPhone = false
    private let webcamEngine = WebcamCaptureEngine.shared
    private let inputRecorder = InputEventRecorder()
    private let cursorRecorder = CursorShapeRecorder()

    private(set) var folder: URL?
    private var hasWebcam = false
    private var config: RecordingConfiguration?
    private var displayFrame: CGRect = .zero
    private var sessionStart: CFTimeInterval = 0
    private(set) var isPaused = false
    private var pausedTotal: CFTimeInterval = 0
    private var pauseStartedAt: CFTimeInterval?
    /// Saves events and a draft project every few seconds, so a take can be
    /// recovered if the app stops mid-recording (see `ProjectRecovery`).
    private var checkpointTimer: Timer?
    /// Window recordings: samples the window's position ~30×/s (see `InputEventLog.windowFrames`).
    private var windowTimer: Timer?

    /// Seconds recorded so far, excluding pauses.
    var elapsed: Double {
        guard sessionStart > 0 else { return 0 }
        let now = CACurrentMediaTime()
        let currentPause = pauseStartedAt.map { now - $0 } ?? 0
        return now - sessionStart - pausedTotal - currentPause
    }

    /// iPhone recordings: connects to the phone, before the countdown. `onLost` is called if it's
    /// unplugged after that. Does nothing for the Mac's screen.
    func prepare(config: RecordingConfiguration, onLost: @escaping () -> Void) async throws {
        guard case .phone(let device) = config.source else { return }
        isPhone = true
        phoneEngine.onLost = onLost
        try await phoneEngine.open(device, sound: config.systemAudioEnabled)
    }

    func start(config: RecordingConfiguration) async throws {
        var config = config
        // The window list can be minutes old: if the window was moved or resized since,
        // its stored frame is wrong and every click would land off by that much.
        if case .window(let stale) = config.source,
           let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
           let fresh = content.windows.first(where: { $0.windowID == stale.windowID }) {
            config.source = .window(fresh)
        }
        let folder = ProjectPaths.newProjectFolder()
        self.folder = folder
        self.config = config
        switch config.source {
        case .display(let display):
            displayFrame = display.frame
        case .window(let window):
            displayFrame = window.frame
        case .area(let display, let rect):
            displayFrame = CGRect(
                x: display.frame.origin.x + rect.origin.x,
                y: display.frame.origin.y + rect.origin.y,
                width: rect.width,
                height: rect.height
            )
        case .phone:
            displayFrame = .zero // Its size is known once it records.
        }

        // No system prompts here: they used to pop up mid-countdown. Permissions are asked for
        // in the Permissions window (first launch, and before Record when something is missing).

        sessionStart = CACurrentMediaTime()
        pausedTotal = 0
        pauseStartedAt = nil
        isPaused = false
        let screenURL = folder.appendingPathComponent("screen.mov")
        if isPhone {
            // The Mac's pointer and keys have nothing to do with the phone, so neither is recorded.
            try phoneEngine.start(outputURL: screenURL, sound: config.systemAudioEnabled, highQuality: config.highQuality)
            displayFrame = CGRect(origin: .zero, size: phoneEngine.videoSize)
        } else {
            inputRecorder.start(sessionStart: sessionStart, recordKeystrokes: config.recordKeystrokes)
            cursorRecorder.start(folder: folder) { [inputRecorder] in inputRecorder.sessionTime() }
            try await screenEngine.start(source: config.source, config: config, outputURL: screenURL)
        }
        if case .window(let window) = config.source { startWindowTracking(windowID: window.windowID) }
        writeCheckpoint()
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.writeCheckpoint() }
        }
        RunLoop.main.add(timer, forMode: .common)
        checkpointTimer = timer

        hasWebcam = false
        if config.cameraDeviceID != nil || config.microphoneDeviceID != nil {
            do {
                try await webcamEngine.start(cameraID: config.cameraDeviceID, microphoneID: config.microphoneDeviceID,
                                             videoURL: folder.appendingPathComponent("webcam.mov"), audioURL: folder.appendingPathComponent("mic.m4a"))
                hasWebcam = true
            } catch {
                NSLog("Webcam/mic capture unavailable, continuing without: \(error)")
            }
        }
    }

    /// Writes events.json and the recovery draft (`ProjectRecovery.draftFileName`).
    private func writeCheckpoint() {
        guard let folder, let config else { return }
        if let data = try? JSONEncoder().encode(Self.windowCompensated(inputRecorder.log, start: displayFrame)) {
            try? data.write(to: folder.appendingPathComponent("events.json"), options: .atomic)
        }
        var draft = Project(name: ProjectPaths.defaultName(for: config.source), duration: 0,
                            displayFrameX: displayFrame.origin.x, displayFrameY: displayFrame.origin.y,
                            displayFrameWidth: displayFrame.width, displayFrameHeight: displayFrame.height)
        draft.screenOffset = (screen.firstFramePTSSeconds ?? sessionStart) - sessionStart
        draft.hasSystemAudio = screen.hasAudio
        draft.style = newStyle()
        if let data = try? JSONEncoder().encode(draft) {
            try? data.write(to: folder.appendingPathComponent(ProjectRecovery.draftFileName), options: .atomic)
        }
    }

    private func newStyle() -> StyleConfig {
        let style = AppSettings.shared.styleForNewProject()
        return isPhone ? Self.phoneStyle(style, size: displayFrame.size) : style
    }

    /// The usual look for new projects, without a device frame made for a wide screen (a laptop's,
    /// say) around an upright phone, or the other way round.
    static func phoneStyle(_ style: StyleConfig, size: CGSize) -> StyleConfig {
        var style = style
        let upright = size.height > size.width
        switch style.deviceFrame {
        case .laptop, .display:
            style.deviceFrame = .none
        case .custom:
            guard let screen = CustomFrameStore.frame(style.customFrameName)?.screen, (screen.height > screen.width) == upright else {
                style.deviceFrame = .none
                break
            }
        case .none, .phone, .tablet:
            break
        }
        return style
    }

    private func stopCheckpoints() {
        checkpointTimer?.invalidate()
        checkpointTimer = nil
        windowTimer?.invalidate()
        windowTimer = nil
    }

    private func startWindowTracking(windowID: CGWindowID) {
        let sample = { [inputRecorder] in
            guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]])?.first,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: dict) else { return }
            inputRecorder.recordWindowFrame(r)
        }
        sample()
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { _ in sample() }
        RunLoop.main.add(timer, forMode: .common)
        windowTimer = timer
    }

    /// The window capture keeps the window at the video's top-left wherever it goes, so
    /// pointer positions are shifted by how far the window moved since the recording began
    /// (`displayFrame` is its frame at the start). Raw positions stay in `windowFrames`' frame of reference.
    static func windowCompensated(_ log: InputEventLog, start: CGRect) -> InputEventLog {
        guard let frames = log.windowFrames, !frames.isEmpty else { return log }
        var out = log
        var i = 0
        out.events = log.events.map { e in
            while i + 1 < frames.count, frames[i + 1].t <= e.t { i += 1 }
            let dx = frames[i].x - start.minX, dy = frames[i].y - start.minY
            guard dx != 0 || dy != 0 else { return e }
            return InputEvent(t: e.t, x: e.x - dx, y: e.y - dy, kind: e.kind, chars: e.chars, keyCode: e.keyCode, modifiers: e.modifiers)
        }
        return out
    }

    /// Leaves out Takeshot windows opened after recording started.
    func refreshExclusions() async { await screenEngine.refreshExclusions() }

    func pause() {
        guard !isPaused else { return }
        isPaused = true
        pauseStartedAt = CACurrentMediaTime()
        screen.pause()
        webcamEngine.pause()
        inputRecorder.pause()
        cursorRecorder.setPaused(true)
    }

    func resume() {
        guard isPaused else { return }
        isPaused = false
        if let started = pauseStartedAt { pausedTotal += CACurrentMediaTime() - started }
        pauseStartedAt = nil
        screen.resume()
        webcamEngine.resume()
        inputRecorder.resume()
        cursorRecorder.setPaused(false)
    }

    /// Stops everything and deletes the project folder.
    func cancel() async {
        stopCheckpoints()
        inputRecorder.stop()
        cursorRecorder.stop()
        await screen.cancel()
        if hasWebcam { await webcamEngine.stop() }
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
    }

    func stop() async throws -> URL {
        guard let folder, let config else { throw NSError(domain: "RecordingSession", code: 1) }
        if isPaused { resume() }
        stopCheckpoints()

        inputRecorder.stop()
        cursorRecorder.stop()
        try await screen.stop()
        var webcamResult = WebcamCaptureEngine.Result()
        if hasWebcam {
            webcamResult = await webcamEngine.stop()
        }

        let events = Self.windowCompensated(inputRecorder.log, start: displayFrame)
        let data = try JSONEncoder().encode(events)
        try data.write(to: folder.appendingPathComponent("events.json"))

        let screenAsset = AVURLAsset(url: folder.appendingPathComponent("screen.mov"))
        let duration = try await CMTimeGetSeconds(screenAsset.load(.duration))

        // Offsets that line the separate clocks up. Events and the camera
        // are both relative to `sessionStart` on the host clock; the screen
        // file's t=0 is its first captured frame.
        let screenOffset = (screen.firstFramePTSSeconds ?? sessionStart) - sessionStart
        let webcamOffset = webcamResult.videoStartHostTime.map { ($0 - sessionStart) - screenOffset } ?? 0
        let micOffset = webcamResult.audioStartHostTime.map { ($0 - sessionStart) - screenOffset } ?? 0
        if config.cameraDeviceID != nil && webcamResult.videoURL == nil {
            NSLog("RecordingSession: camera was selected but no camera video was recorded")
        }

        var project = Project(
            name: ProjectPaths.defaultName(for: config.source),
            webcamFileName: webcamResult.videoURL?.lastPathComponent,
            duration: duration,
            displayFrameX: displayFrame.origin.x,
            displayFrameY: displayFrame.origin.y,
            displayFrameWidth: displayFrame.width,
            displayFrameHeight: displayFrame.height
        )
        project.screenOffset = screenOffset
        project.webcamOffset = webcamOffset
        project.micFileName = webcamResult.audioURL?.lastPathComponent
        project.micOffset = micOffset
        project.hasSystemAudio = screen.hasAudio
        project.hasMicrophone = webcamResult.audioURL != nil
        project.hasCameraVideo = webcamResult.videoURL != nil
        project.style = newStyle()
        project.clips = [Clip(sourceStart: 0, sourceEnd: duration)]
        // Nothing tells where an iPhone was tapped.
        if AppSettings.shared.createAutomaticZooms, !isPhone {
            project.zoomRanges = AutoZoomGenerator.generate(events: events.events, project: project)
        }
        try project.save(to: folder)
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(ProjectRecovery.draftFileName))

        return folder
    }
}
