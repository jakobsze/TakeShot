import SwiftUI
import AppKit
import ScreenCaptureKit
import AVFoundation

/// Process-wide (not per-view-instance) guard for the debug auto-open-editor
/// hook. `@State` on the view was NOT sufficient — multiple RecordControlBar
/// view instances were observed appearing (SwiftUI recreating the view /
/// firing onAppear on more than one instance), each with its own fresh
/// @State, so a per-instance flag didn't dedupe. This top-level var is
/// shared across any number of instances since it isn't tied to view identity.
private var hasAutoOpenedEditor = false
private var hasRunAutoRecordTest = false

enum SourceMode: String, CaseIterable {
    case display = "Display"
    case window = "Window"
    case area = "Area"
    /// An iPhone or iPad connected by cable.
    case phone = "iPhone"
}

@MainActor
final class RecorderViewModel: ObservableObject {
    @Published var sourceMode: SourceMode = .display {
        didSet { if !restoringDevices { waitingForPhone = false } }
    }
    @Published var phones: [PhoneDevice] = []
    @Published var selectedPhoneID: String?
    @Published var displays: [SCDisplay] = []
    @Published var windows: [SCWindow] = []
    @Published var selectedDisplayID: CGDirectDisplayID?
    @Published var selectedWindowID: CGWindowID?
    @Published var selectedAreaDisplay: SCDisplay?
    @Published var selectedAreaRect: CGRect?

    @Published var cameras: [AVCaptureDevice] = []
    @Published var microphones: [AVCaptureDevice] = []
    @Published var selectedCameraID: String? {
        didSet {
            if !restoringDevices { waitingForCamera = false }
            updateCameraPreview()
        }
    }
    @Published var selectedMicrophoneID: String? {
        didSet { if !restoringDevices { waitingForMicrophone = false } }
    }
    @Published var systemAudioEnabled = false

    @Published var isRecording = false
    @Published var isPaused = false
    @Published var elapsed: Double = 0
    /// True while starting or stopping is in flight (stream/writer setup and
    /// teardown both take a moment) — drives a loading state in the UI so
    /// the record button doesn't look unresponsive, and blocks quitting
    /// mid-operation.
    @Published var isBusy = false
    @Published var statusMessage = ""
    @Published var lastRecordingURL: URL?

    /// Called directly (not via SwiftUI's `onChange`, which depends on the
    /// view still being "live" while the bar's window is hidden during
    /// recording) once a recording is saved, so the editor can be opened
    /// reliably.
    var onRecordingFinished: ((URL) -> Void)?

    private var session = RecordingSession()
    private let discoveryEngine = ScreenCaptureEngine()

    func loadDisplays() {
        Task {
            do {
                let displays = try await discoveryEngine.availableDisplays()
                self.displays = displays
                if selectedDisplayID == nil {
                    selectedDisplayID = displays.first { $0.displayID == savedDisplayID }?.displayID ?? displays.first?.displayID
                }
                if let area = savedArea, selectedAreaRect == nil {
                    savedArea = nil
                    if let display = displays.first(where: { $0.displayID == area.displayID }),
                       area.rect.maxX <= CGFloat(display.width) + 1, area.rect.maxY <= CGFloat(display.height) + 1 {
                        selectedAreaDisplay = display
                        selectedAreaRect = area.rect
                    } else if sourceMode == .area {
                        sourceMode = .display
                    }
                }
            } catch {
                statusMessage = "Failed to list displays: \(error.localizedDescription)"
            }
        }
    }

    func loadWindows() {
        Task {
            do {
                let windows = try await discoveryEngine.availableWindows()
                self.windows = windows
                if selectedWindowID == nil {
                    selectedWindowID = windows.first?.windowID
                }
            } catch {
                statusMessage = "Failed to list windows: \(error.localizedDescription)"
            }
        }
    }

    func loadDevices() {
        cameras = WebcamCaptureEngine.availableCameras()
        microphones = WebcamCaptureEngine.availableMicrophones()
        loadPhones()
        applySavedDevices()
    }

    private func loadPhones() {
        phones = PhoneDevices.available()
        if !phones.contains(where: { $0.id == selectedPhoneID }) {
            selectedPhoneID = (phones.first { $0.id == defaults.string(forKey: "lastPhoneID") } ?? phones.first)?.id
        }
    }

    // MARK: - Remembered setup

    // The camera, microphone, source, display/area and system-audio choice of the last recording
    // are saved when it starts and picked again on launch. A saved device that isn't connected
    // (iPhone not nearby, headset off) is skipped quietly and picked as soon as it reappears,
    // unless you choose something else first. "Don't record camera/microphone" is remembered too.

    private struct SavedArea { var displayID: CGDirectDisplayID; var rect: CGRect }
    private let defaults = UserDefaults.standard
    private var restoringDevices = false
    private var waitingForCamera = false
    private var waitingForMicrophone = false
    /// The last recording was of an iPhone: pick it again once it's connected.
    private var waitingForPhone = false
    private var savedDisplayID: CGDirectDisplayID?
    private var savedArea: SavedArea?
    private var deviceObservers: [NSObjectProtocol] = []
    private var setupRestored = false

    /// Runs once per model: the pill's view can appear again, and a second run would re-add the
    /// device observers and put the saved devices back over a choice made since.
    func restoreLastSetup() {
        guard !setupRestored, ProcessInfo.processInfo.environment["TAKESHOT_AUTO_RECORD_TEST"] == nil else { return }
        setupRestored = true
        if let raw = defaults.string(forKey: "lastSourceMode"), let mode = SourceMode(rawValue: raw) {
            if mode == .phone { waitingForPhone = true } else { sourceMode = mode }
        }
        systemAudioEnabled = defaults.bool(forKey: "lastSystemAudio")
        if defaults.object(forKey: "lastDisplayID") != nil {
            savedDisplayID = CGDirectDisplayID(defaults.integer(forKey: "lastDisplayID"))
        }
        if let a = defaults.array(forKey: "lastArea") as? [Double], a.count == 5 {
            savedArea = SavedArea(displayID: CGDirectDisplayID(a[0]), rect: CGRect(x: a[1], y: a[2], width: a[3], height: a[4]))
        } else if sourceMode == .area {
            sourceMode = .display
        }
        waitingForCamera = defaults.string(forKey: "lastCameraID") != nil
        waitingForMicrophone = defaults.string(forKey: "lastMicrophoneID") != nil
        applySavedDevices()

        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            deviceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.devicesChanged() }
            })
        }
    }

    private func devicesChanged() {
        guard !isRecording, !isBusy else { return }
        cameras = WebcamCaptureEngine.availableCameras()
        microphones = WebcamCaptureEngine.availableMicrophones()
        loadPhones()
        restoringDevices = true
        if let id = selectedCameraID, !cameras.contains(where: { $0.uniqueID == id }) {
            selectedCameraID = nil
            waitingForCamera = defaults.string(forKey: "lastCameraID").map { !$0.isEmpty } ?? false
        }
        if let id = selectedMicrophoneID, !microphones.contains(where: { $0.uniqueID == id }) {
            selectedMicrophoneID = AVCaptureDevice.default(for: .audio)?.uniqueID
            waitingForMicrophone = defaults.string(forKey: "lastMicrophoneID").map { !$0.isEmpty } ?? false
        }
        restoringDevices = false
        applySavedDevices()
    }

    /// Internal (not private) for the `TAKESHOT_TEST_SETUP` self-test.
    func applySavedDevices() {
        restoringDevices = true
        defer { restoringDevices = false }
        if waitingForPhone, let phone = phones.first(where: { $0.id == defaults.string(forKey: "lastPhoneID") }) {
            selectedPhoneID = phone.id
            sourceMode = .phone
            waitingForPhone = false
        }
        func match(_ list: [AVCaptureDevice], id: String, name: String?) -> AVCaptureDevice? {
            list.first { $0.uniqueID == id } ?? name.flatMap { n in list.first { $0.localizedName == n } }
        }
        if waitingForCamera, let id = defaults.string(forKey: "lastCameraID") {
            if id.isEmpty {
                selectedCameraID = nil
                waitingForCamera = false
            } else if let device = match(cameras, id: id, name: defaults.string(forKey: "lastCameraName")) {
                selectedCameraID = device.uniqueID
                waitingForCamera = false
            }
        }
        if waitingForMicrophone, let id = defaults.string(forKey: "lastMicrophoneID") {
            if id.isEmpty {
                selectedMicrophoneID = nil
                waitingForMicrophone = false
            } else if let device = match(microphones, id: id, name: defaults.string(forKey: "lastMicrophoneName")) {
                selectedMicrophoneID = device.uniqueID
                waitingForMicrophone = false
            }
        }
    }

    private func saveSetup(displayID: CGDirectDisplayID?) {
        guard ProcessInfo.processInfo.environment["TAKESHOT_AUTO_RECORD_TEST"] == nil else { return }
        defaults.set(sourceMode.rawValue, forKey: "lastSourceMode")
        defaults.set(systemAudioEnabled, forKey: "lastSystemAudio")
        if sourceMode == .display, let displayID { defaults.set(Int(displayID), forKey: "lastDisplayID") }
        if sourceMode == .phone { defaults.set(selectedPhoneID, forKey: "lastPhoneID") }
        if sourceMode == .area, let display = selectedAreaDisplay, let r = selectedAreaRect {
            defaults.set([Double(display.displayID), r.minX, r.minY, r.width, r.height], forKey: "lastArea")
        }
        defaults.set(selectedCameraID ?? "", forKey: "lastCameraID")
        defaults.set(cameras.first { $0.uniqueID == selectedCameraID }?.localizedName, forKey: "lastCameraName")
        defaults.set(selectedMicrophoneID ?? "", forKey: "lastMicrophoneID")
        defaults.set(microphones.first { $0.uniqueID == selectedMicrophoneID }?.localizedName, forKey: "lastMicrophoneName")
    }

    func pickArea(startImmediately: Bool = false) {
        let last = selectedAreaDisplay.flatMap { d in selectedAreaRect.map { (d.displayID, $0) } }
        AreaSelectionOverlay.present(initial: last, confirmTitle: startImmediately ? "Record This Area" : "Use This Area") { [weak self] result in
            guard let self, let (display, rect) = result else { return }
            self.selectedAreaDisplay = display
            self.selectedAreaRect = rect
            self.sourceMode = .area
            if startImmediately, !self.isRecording, !self.isBusy {
                self.toggleRecording()
            }
        }
    }

    /// Menu-bar "Record Display" quick action.
    func recordDisplayFromMenu() {
        guard !isRecording, !isBusy else { return }
        sourceMode = .display
        if selectedDisplayID == nil {
            selectedDisplayID = displays.first?.displayID
        }
        if canStartRecording {
            toggleRecording()
        }
    }

    /// Menu-bar "Record Window" quick action — brings the app forward so
    /// the user can pick a window if none is already selected, since there's
    /// no sensible way to guess which window they mean.
    func recordWindowFromMenu() {
        guard !isRecording, !isBusy else { return }
        sourceMode = .window
        if canStartRecording {
            toggleRecording()
        }
    }

    /// Menu-bar "Record iPhone" quick action.
    func recordPhoneFromMenu() {
        guard !isRecording, !isBusy else { return }
        loadPhones()
        sourceMode = .phone
        if canStartRecording {
            toggleRecording()
        } else {
            Self.showProblem("No iPhone or iPad is connected", PhoneCaptureEngine.connectHelp)
        }
    }

    private static func showProblem(_ title: String, _ text: String) {
        // The self-test runs unattended.
        if ProcessInfo.processInfo.environment["TAKESHOT_AUTO_RECORD_TEST"] == "1" { NSLog("AUTOTEST: message \"\(title)\" \"\(text)\""); return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// macOS counts a connected iPhone's screen as a camera, and its sound as a microphone.
    /// Asks the first time; returns false, and says where to change it, when it isn't allowed.
    private func phoneAllowed() async -> Bool {
        if FakePhone.isOn { return true }
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined { _ = await AVCaptureDevice.requestAccess(for: .video) }
        if systemAudioEnabled, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { _ = await AVCaptureDevice.requestAccess(for: .audio) }
        if !Permission.camera.isGranted {
            Self.showProblem("Takeshot isn't allowed to use the camera", "macOS treats a connected iPhone as a camera. Allow Takeshot in System Settings → Privacy & Security → Camera, then try again.")
            Permission.camera.request()
            return false
        }
        if systemAudioEnabled, !Permission.microphone.isGranted {
            Self.showProblem("Takeshot isn't allowed to use the microphone", "macOS treats the iPhone's sound as a microphone. Allow Takeshot in System Settings → Privacy & Security → Microphone, or choose “Don't record iPhone sound”.")
            Permission.microphone.request()
            return false
        }
        return true
    }

    /// The cable came out. What was recorded until then is saved.
    private func phoneLost() {
        if isRecording, !isBusy {
            phoneLostDuringTake = true
            stopRecording()
        } else if isCountingDown {
            phoneLostDuringTake = true
            countdownCancelled = true
        } else if isBusy {
            // Just starting: `begin` looks at this when it's done.
            phoneLostDuringTake = true
        }
    }
    private var phoneLostDuringTake = false

    private func reportLostPhone(saved: Bool) {
        guard phoneLostDuringTake else { return }
        phoneLostDuringTake = false
        // After the editor has opened, so the message isn't behind it.
        DispatchQueue.main.asyncAfter(deadline: .now() + (saved ? 1 : 0)) {
            Self.showProblem("The iPhone was disconnected", saved ? "Everything up to that moment is saved." : "Nothing was recorded. Check the cable and try again.")
        }
    }

    var canStartRecording: Bool {
        switch sourceMode {
        case .display: return selectedDisplayID != nil
        case .window: return !windows.isEmpty && selectedWindowID != nil
        case .area: return selectedAreaDisplay != nil && selectedAreaRect != nil
        case .phone: return phones.contains { $0.id == selectedPhoneID }
        }
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private var elapsedTimer: Timer?
    private var countdownCancelled = false
    private var isCountingDown = false
    private var lastConfig: RecordingConfiguration?
    private var lastDisplayID: CGDirectDisplayID?

    /// Shows/hides the floating camera bubble so you can frame yourself
    /// before and during recording.
    func updateCameraPreview() {
        // The setup self-test picks cameras without turning one on.
        if ProcessInfo.processInfo.environment["TAKESHOT_TEST_SETUP"] != nil { return }
        let engine = WebcamCaptureEngine.shared
        if let cameraID = selectedCameraID, AppSettings.shared.showCameraPreview {
            engine.configure(cameraID: cameraID, microphoneID: isRecording ? selectedMicrophoneID : nil)
            CameraPreviewWindow.show()
        } else {
            CameraPreviewWindow.hide()
            if !isRecording && !isBusy { engine.shutdown() }
        }
    }

    private func makeConfiguration() -> (RecordingConfiguration, CGDirectDisplayID?)? {
        let source: CaptureSource
        switch sourceMode {
        case .display:
            guard let display = displays.first(where: { $0.displayID == selectedDisplayID }) else {
                statusMessage = "No display selected"
                return nil
            }
            source = .display(display)
        case .window:
            guard let window = windows.first(where: { $0.windowID == selectedWindowID }) else {
                statusMessage = "No window selected"
                return nil
            }
            source = .window(window)
        case .area:
            guard let display = selectedAreaDisplay, let rect = selectedAreaRect else {
                statusMessage = "No area selected"
                return nil
            }
            source = .area(display: display, rect: rect)
        case .phone:
            guard let phone = phones.first(where: { $0.id == selectedPhoneID }) else {
                statusMessage = "No iPhone connected"
                return nil
            }
            source = .phone(phone)
        }

        let recordingDisplayID: CGDirectDisplayID?
        switch source {
        case .display(let display): recordingDisplayID = display.displayID
        case .area(let display, _): recordingDisplayID = display.displayID
        case .window, .phone: recordingDisplayID = nil
        }

        let settings = AppSettings.shared
        let config = RecordingConfiguration(
            source: source,
            cameraDeviceID: selectedCameraID,
            microphoneDeviceID: selectedMicrophoneID,
            systemAudioEnabled: systemAudioEnabled,
            fps: settings.recordingFps,
            hideDesktopIcons: settings.hideDesktopIcons,
            recordKeystrokes: settings.recordKeystrokes,
            highQuality: settings.highQualityCapture
        )
        return (config, recordingDisplayID)
    }

    /// Set by the debug auto-record hook to skip the countdown.
    var countdownOverride: Int?

    /// The "Before you record" permissions check runs at most once per launch, so
    /// "Record Anyway" isn't asked again on every take.
    private static var permissionsCheckedThisLaunch = false

    private func startRecording() {
        guard !isCountingDown, let (config, displayID) = makeConfiguration() else { return }
        // The checks below are about the Mac's screen, pointer and keys.
        let isPhone = sourceMode == .phone
        if countdownOverride == nil, !isPhone, !Self.permissionsCheckedThisLaunch,
           !Permission.missingBeforeRecording(recordKeystrokes: config.recordKeystrokes).isEmpty {
            Self.permissionsCheckedThisLaunch = true
            PermissionsWindow.show(mode: .beforeRecording) { [weak self] in self?.startRecording() }
            return
        }
        begin(config: config, displayID: displayID, countdown: countdownOverride ?? AppSettings.shared.countdownSeconds)
    }

    /// What can be recorded right now.
    func freshSources() async throws -> (displays: [SCDisplay], windows: [SCWindow]) {
        (try await discoveryEngine.availableDisplays(), try await discoveryEngine.availableWindows())
    }

    /// Records for an AI app (`AIRecording`): always with a countdown, and without changing the user's own setup.
    func startForAI(source: CaptureSource, camera: String?, microphone: String?, systemAudio: Bool) {
        guard !isRecording, !isBusy else { return }
        let settings = AppSettings.shared
        let config = RecordingConfiguration(source: source, cameraDeviceID: camera, microphoneDeviceID: microphone, systemAudioEnabled: systemAudio,
                                            fps: settings.recordingFps, hideDesktopIcons: settings.hideDesktopIcons,
                                            recordKeystrokes: settings.recordKeystrokes, highQuality: settings.highQualityCapture)
        var displayID: CGDirectDisplayID?
        if case .display(let display) = source { displayID = display.displayID }
        begin(config: config, displayID: displayID, countdown: max(3, settings.countdownSeconds), remember: false)
    }

    private func begin(config: RecordingConfiguration, displayID: CGDirectDisplayID?, countdown: Int, remember: Bool = true) {
        let settings = AppSettings.shared
        AIRecording.takeEnded()
        if remember { saveSetup(displayID: displayID) }
        lastConfig = config
        lastDisplayID = displayID
        session = RecordingSession()
        isBusy = true
        countdownCancelled = false
        phoneLostDuringTake = false
        Task {
            if case .phone = config.source {
                guard await phoneAllowed() else {
                    isBusy = false
                    AppDelegate.shared.exitRecordingMode()
                    return
                }
                do {
                    try await session.prepare(config: config) { [weak self] in self?.phoneLost() }
                } catch {
                    await session.cancel()
                    isBusy = false
                    AppDelegate.shared.exitRecordingMode()
                    statusMessage = "Failed to start: \(error.localizedDescription)"
                    Self.showProblem(error.localizedDescription, (error as? LocalizedError)?.recoverySuggestion ?? "")
                    return
                }
            }
            AppDelegate.shared.hideMainWindow()
            isCountingDown = true
            let proceed = await CountdownOverlay.run(seconds: countdown, displayID: displayID, playSounds: settings.playRecordingSounds) { [weak self] in
                self?.countdownCancelled ?? true
            }
            isCountingDown = false
            guard proceed else {
                if case .phone = config.source { await session.cancel() }
                isBusy = false
                AppDelegate.shared.exitRecordingMode()
                loadPhones()
                reportLostPhone(saved: false)
                return
            }
            do {
                try await session.start(config: config)
                if settings.playRecordingSounds { NSSound(named: "Pop")?.play() }
                isRecording = true
                isPaused = false
                elapsed = 0
                statusMessage = "Recording to \(session.folder?.path ?? "?")"
                switch config.source {
                case .display(let display):
                    NonRecordedDisplayOverlay.show(recordingDisplayID: display.displayID)
                case .area(let display, let rect):
                    NonRecordedDisplayOverlay.show(display: display, area: rect)
                case .window(let window):
                    NonRecordedDisplayOverlay.show(window: window)
                case .phone:
                    break // Nothing on the Mac is recorded.
                }
                if settings.showRecordingWidget {
                    RecordingWidget.show(recorder: self, displayID: displayID)
                }
                // Make sure the controls that just appeared aren't recorded.
                await session.refreshExclusions()
                elapsedTimer?.invalidate()
                let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.elapsed = self.session.elapsed
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                elapsedTimer = timer
                AppDelegate.shared.enterRecordingMode(hideDock: settings.hideDockIconWhileRecording) { [weak self] in
                    self?.toggleRecording()
                }
            } catch {
                if case .phone = config.source {
                    await session.cancel()
                    Self.showProblem(error.localizedDescription, (error as? LocalizedError)?.recoverySuggestion ?? "")
                }
                statusMessage = "Failed to start: \(error.localizedDescription)"
                AppDelegate.shared.exitRecordingMode()
            }
            isBusy = false
            if isRecording, phoneLostDuringTake { stopRecording() }
        }
    }

    private func tearDownRecordingUI() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        NonRecordedDisplayOverlay.hide()
        RecordingWidget.hide()
    }

    func togglePause() {
        guard isRecording, !isBusy else { return }
        if session.isPaused {
            session.resume()
        } else {
            session.pause()
        }
        isPaused = session.isPaused
    }

    /// Discards the current take.
    func cancelRecording() {
        if isCountingDown {
            countdownCancelled = true
            return
        }
        guard isRecording, !isBusy else { return }
        isBusy = true
        tearDownRecordingUI()
        Task {
            await session.cancel()
            isRecording = false
            isPaused = false
            isBusy = false
            statusMessage = "Recording discarded"
            AppDelegate.shared.exitRecordingMode()
            updateCameraPreview()
        }
    }

    /// Discards the current take and immediately starts a fresh one with the
    /// same settings (no countdown).
    func restartRecording() {
        guard isRecording, !isBusy, let config = lastConfig else { return }
        isBusy = true
        tearDownRecordingUI()
        let displayID = lastDisplayID
        Task {
            await session.cancel()
            isRecording = false
            isPaused = false
            isBusy = false
            begin(config: config, displayID: displayID, countdown: 0)
        }
    }

    private func stopRecording() {
        if isCountingDown {
            countdownCancelled = true
            return
        }
        isBusy = true
        tearDownRecordingUI()
        Task {
            do {
                let folder = try await session.stop()
                if AppSettings.shared.playRecordingSounds { NSSound(named: "Pop")?.play() }
                isRecording = false
                isPaused = false
                lastRecordingURL = folder
                statusMessage = "Saved to \(folder.path)"
                AppDelegate.shared.exitRecordingMode()
                isBusy = false
                updateCameraPreview()
                switch AppSettings.shared.afterRecording {
                case .openEditor: onRecordingFinished?(folder)
                case .revealInFinder: NSWorkspace.shared.activateFileViewerSelecting([folder])
                case .nothing: break
                }
                devicesChanged()
                reportLostPhone(saved: true)
            } catch {
                phoneLostDuringTake = false
                statusMessage = "Failed to stop cleanly: \(error.localizedDescription)"
                isRecording = false
                AppDelegate.shared.exitRecordingMode()
                isBusy = false
            }
        }
    }
}

@MainActor
enum ProjectPaths {
    static func moviesRoot() -> URL {
        AppSettings.shared.projectsFolder
    }

    static func latestProjectFolder() -> URL? {
        let root = moviesRoot()
        guard let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
        return folders
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent(Project.fileName).path) }
            .max(by: { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) < ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) })
    }

    static func newProjectFolder() -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let folder = moviesRoot().appendingPathComponent(formatter.string(from: Date()), isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @MainActor
    static func defaultName(for source: CaptureSource) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let stamp = formatter.string(from: Date())
        switch source {
        case .window(let window):
            return "\(window.owningApplication?.applicationName ?? "Window") \(stamp)"
        case .display:
            return "Screen \(stamp)"
        case .area:
            return "Area \(stamp)"
        case .phone(let phone):
            return "\(phone.name) \(stamp)"
        }
    }
}

struct RecordControlBar: View {
    @StateObject private var recorder = RecorderViewModel()
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        captureBar
            .fixedSize()
            .modifier(SettingsOpenerInstaller())
            .onAppear {
                AIRecording.recorder = recorder
                recorder.restoreLastSetup()
                recorder.loadDisplays()
                recorder.loadWindows()
                recorder.loadDevices()
                AppDelegate.shared.configureMenuActions(MenuBarActions(
                    showMainWindow: {},
                    recordDisplay: { recorder.recordDisplayFromMenu() },
                    recordWindow: { recorder.recordWindowFromMenu() },
                    recordArea: { recorder.pickArea(startImmediately: true) },
                    recordPhone: { recorder.recordPhoneFromMenu() },
                    showPreviousRecordings: { openWindow(id: "projects"); NSApp.activate(ignoringOtherApps: true) },
                    showSettings: { openAppSettings() }
                ))
                VideoOpener.shared.openProject = { openWindow(value: $0) }
                GlobalHotKeys.register { action in
                    switch action {
                    case .toggleRecording:
                        if recorder.isRecording || recorder.canStartRecording { recorder.toggleRecording() }
                    case .togglePause: recorder.togglePause()
                    case .cancelRecording: recorder.cancelRecording()
                    case .split, .addZoom, .export: break
                    }
                }
                URLCommands.handler = { command, params in
                    switch command {
                    case .record:
                        guard !recorder.isRecording else { return }
                        switch params["source"] {
                        case "window": recorder.recordWindowFromMenu()
                        case "area": recorder.pickArea(startImmediately: true)
                        case "iphone": recorder.recordPhoneFromMenu()
                        case "display": recorder.recordDisplayFromMenu()
                        default: if recorder.canStartRecording { recorder.toggleRecording() } else { recorder.recordDisplayFromMenu() }
                        }
                    case .stop: if recorder.isRecording { recorder.toggleRecording() }
                    case .toggle: if recorder.isRecording || recorder.canStartRecording { recorder.toggleRecording() }
                    case .pause: if recorder.isRecording && !recorder.isPaused { recorder.togglePause() }
                    case .resume: if recorder.isRecording && recorder.isPaused { recorder.togglePause() }
                    case .cancel: if recorder.isRecording { recorder.cancelRecording() }
                    case .recordings: openWindow(id: "projects"); NSApp.activate(ignoringOtherApps: true)
                    case .openFolder: NSWorkspace.shared.open(AppSettings.shared.projectsFolder)
                    case .openLast:
                        if let latest = ProjectPaths.latestProjectFolder() {
                            openWindow(value: latest)
                            NSApp.activate(ignoringOtherApps: true)
                        }
                    }
                }
                recorder.updateCameraPreview()
                let env = ProcessInfo.processInfo.environment
                if let id = env["TAKESHOT_OPEN_WINDOW"] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                        if id == "settings" { openAppSettings() } else { openWindow(id: id) }
                    }
                }
                if !hasAutoOpenedEditor,
                   env["TAKESHOT_AUTO_OPEN_EDITOR"] == "1",
                   let latest = env["TAKESHOT_AUTO_OPEN_EDITOR_PATH"].map({ URL(fileURLWithPath: $0) }) ?? ProjectPaths.latestProjectFolder() {
                    hasAutoOpenedEditor = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { openWindow(value: latest) }
                }
                if !hasRunAutoRecordTest, env["TAKESHOT_AUTO_RECORD_TEST"] == "1" {
                    hasRunAutoRecordTest = true
                    Task { await runRecordingSelfTest(env: env) }
                }
                // Nothing else in the UI surfaces a finished recording (the
                // bar is intentionally just the pill, no status text/buttons),
                // so jump straight to the editor once a recording is saved.
                // Called directly rather than via `onChange` since the bar's
                // window is hidden (ordered out) while recording, and a
                // hidden view's `onChange` firing reliably isn't something
                // to depend on.
                recorder.onRecordingFinished = { url in
                    openWindow(value: url)
                }
            }
    }

    /// Development self-test driven by environment variables:
    /// TAKESHOT_TEST_SOURCE=display|window|area, TAKESHOT_TEST_DISPLAY=<index>,
    /// TAKESHOT_TEST_CAMERA_NAME / TAKESHOT_TEST_MIC_NAME (substring), TAKESHOT_TEST_SYSAUDIO=1,
    /// TAKESHOT_TEST_KEYS=1 (posts a harmless F19 key), TAKESHOT_TEST_QUIT=1.
    @MainActor
    private func runRecordingSelfTest(env: [String: String]) async {
        recorder.countdownOverride = 0
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        recorder.loadDevices()
        if let name = env["TAKESHOT_TEST_CAMERA_NAME"] { recorder.selectedCameraID = recorder.cameras.first { $0.localizedName.contains(name) }?.uniqueID }
        if let name = env["TAKESHOT_TEST_MIC_NAME"] { recorder.selectedMicrophoneID = recorder.microphones.first { $0.localizedName.contains(name) }?.uniqueID }
        recorder.systemAudioEnabled = env["TAKESHOT_TEST_SYSAUDIO"] == "1"
        let displayIndex = Int(env["TAKESHOT_TEST_DISPLAY"] ?? "0") ?? 0
        var display = recorder.displays.indices.contains(displayIndex) ? recorder.displays[displayIndex] : recorder.displays.first
        switch env["TAKESHOT_TEST_SOURCE"] ?? "display" {
        case "pick":
            // Real area picker: drag a rectangle on screen within 30 s.
            recorder.selectedAreaRect = nil
            recorder.pickArea()
            for _ in 0..<120 where recorder.selectedAreaRect == nil { try? await Task.sleep(nanoseconds: 250_000_000) }
            display = recorder.selectedAreaDisplay ?? display
            NSLog("AUTOTEST: picked area \(recorder.selectedAreaRect.map { "\($0)" } ?? "nil") on \(recorder.selectedAreaDisplay.map { "\($0.displayID) \($0.frame)" } ?? "nil")")
        case "window":
            recorder.sourceMode = .window
            // TAKESHOT_TEST_WINDOW_TITLE=<substring> picks a specific window.
            if let title = env["TAKESHOT_TEST_WINDOW_TITLE"] {
                recorder.loadWindows()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                // Never fall back to another window: it could be private.
                guard let w = recorder.windows.first(where: { ($0.title ?? "").contains(title) }) else {
                    NSLog("AUTOTEST: no window titled \(title); stopping")
                    NSApp.terminate(nil)
                    return
                }
                recorder.selectedWindowID = w.windowID
            } else {
                recorder.selectedWindowID = recorder.windows.first?.windowID
            }
        case "area":
            recorder.sourceMode = .area
            recorder.selectedAreaDisplay = display
            // TAKESHOT_TEST_AREA=x,y,w,h (display-local points) overrides the default test area.
            let a = (env["TAKESHOT_TEST_AREA"] ?? "").split(separator: ",").compactMap { Double($0) }
            recorder.selectedAreaRect = a.count == 4 ? CGRect(x: a[0], y: a[1], width: a[2], height: a[3])
                                                     : CGRect(x: 200, y: 150, width: 960, height: 600)
        case "phone":
            // Only the pretend iPhone (TAKESHOT_TEST_PHONE=1), never a real one that happens to be connected.
            recorder.selectedPhoneID = FakePhone.device.id
            recorder.sourceMode = .phone
        case "realphone":
            // Its screen is private: only with its owner's OK.
            for _ in 0..<40 where recorder.phones.isEmpty {
                try? await Task.sleep(nanoseconds: 500_000_000)
                recorder.loadDevices()
            }
            guard let phone = recorder.phones.first else { NSLog("AUTOTEST: no phone found"); NSApp.terminate(nil); return }
            recorder.selectedPhoneID = phone.id
            recorder.sourceMode = .phone
        default:
            recorder.sourceMode = .display
            recorder.selectedDisplayID = display?.displayID
        }
        NSLog("AUTOTEST: config source=\(recorder.sourceMode.rawValue) display=\(display.map { "\($0.displayID) \($0.width)x\($0.height) \($0.frame)" } ?? "nil") window=\(recorder.windows.first.map { "\($0.owningApplication?.applicationName ?? "?") \($0.frame)" } ?? "nil") camera=\(recorder.cameras.first { $0.uniqueID == recorder.selectedCameraID }?.localizedName ?? "none") mic=\(recorder.microphones.first { $0.uniqueID == recorder.selectedMicrophoneID }?.localizedName ?? "none") sysAudio=\(recorder.systemAudioEnabled) displays=\(recorder.displays.count)")
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        NSLog("AUTOTEST: starting recording")
        recorder.toggleRecording()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        // Move the cursor across the recorded area (moves only, no clicks).
        var origin = CGEvent(source: nil)?.location ?? .zero
        if let display {
            origin = CGPoint(x: display.frame.midX - 120, y: display.frame.midY - 40)
            if recorder.sourceMode == .area, let r = recorder.selectedAreaRect { origin = CGPoint(x: display.frame.minX + r.minX + 100, y: display.frame.minY + r.minY + 100) }
            if recorder.sourceMode == .window, let w = recorder.windows.first(where: { $0.windowID == recorder.selectedWindowID }) ?? recorder.windows.first { origin = CGPoint(x: w.frame.midX - 120, y: w.frame.midY) }
        }
        // TAKESHOT_TEST_NO_MOVES=1 leaves the pointer alone.
        for i in 0..<(env["TAKESHOT_TEST_NO_MOVES"] == "1" ? 0 : 50) {
            let p = CGPoint(x: origin.x + CGFloat(i) * 5, y: origin.y + CGFloat(i % 10) * 4)
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        if env["TAKESHOT_TEST_KEYS"] == "1" {
            for down in [true, false] {
                CGEvent(keyboardEventSource: nil, virtualKey: 80, keyDown: down)?.post(tap: .cghidEventTap)
            }
        }
        try? await Task.sleep(nanoseconds: 800_000_000)
        NSLog("AUTOTEST: pausing")
        recorder.togglePause()
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        NSLog("AUTOTEST: resuming")
        recorder.togglePause()
        // TAKESHOT_TEST_TAIL=<seconds> records longer after the pause.
        try? await Task.sleep(nanoseconds: UInt64((env["TAKESHOT_TEST_TAIL"].flatMap(Double.init) ?? 2.5) * 1e9))
        NSLog("AUTOTEST: stopping recording")
        if recorder.isRecording { recorder.toggleRecording() }
        if env["TAKESHOT_TEST_QUIT"] == "1" {
            for _ in 0..<40 where recorder.isRecording || recorder.isBusy {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            NSLog("AUTOTEST: finished folder=\(recorder.lastRecordingURL?.path ?? "nil") status=\(recorder.statusMessage)")
            NSApp.terminate(nil)
        }
    }

    /// Docked to the left/right edge of a screen, the pill stands upright.
    private var vertical: Bool { settings.pillDock?.isVertical ?? false }
    /// Upright pills always show icons only.
    private var compact: Bool { settings.pillCompact || vertical }
    /// The side items are spaced on: after them across the pill, below them upright.
    private var along: Edge.Set { vertical ? .bottom : .trailing }

    private var captureBar: some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 0))
        return layout {
            Button {
                NSApp.terminate(nil)
            } label: {
                symbolImage("xmark.circle.fill", size: 21)
                    .symbolRenderingMode(.hierarchical)
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .disabled(recorder.isBusy)
            .tip(recorder.isBusy ? "Please wait…" : "Quit Takeshot")
            .accessibilityLabel("Quit")
            .padding(along, 6)

            // Grip: drag here (or any empty part of the pill) to move it.
            symbolImage("circle.grid.2x3.fill", size: 13)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .rotationEffect(vertical ? .degrees(90) : .zero)
                .frame(width: vertical ? 24 : 16, height: vertical ? 16 : 24)
                .contentShape(Rectangle())
                .tip("Drag to move, or to an edge or corner of the screen to dock")
                .padding(along, 6)

            Group {
                sourceMenuButton(mode: .display, systemImage: "display")
                sourceMenuButton(mode: .window, systemImage: "macwindow")
                areaButton
                phoneMenu

                barDivider

                deviceMenu(
                    systemImage: recorder.selectedCameraID == nil ? "video.slash" : "video",
                    label: recorder.cameras.first(where: { $0.uniqueID == recorder.selectedCameraID })?.localizedName ?? "No camera"
                ) {
                    ForEach(recorder.cameras, id: \.uniqueID) { device in
                        Button(device.localizedName) { recorder.selectedCameraID = device.uniqueID }
                    }
                    if !recorder.cameras.isEmpty { Divider() }
                    Button("Don't record camera") { recorder.selectedCameraID = nil }
                }
                deviceMenu(
                    systemImage: recorder.selectedMicrophoneID == nil ? "mic.slash" : "mic",
                    label: recorder.microphones.first(where: { $0.uniqueID == recorder.selectedMicrophoneID })?.localizedName ?? "No microphone"
                ) {
                    ForEach(recorder.microphones, id: \.uniqueID) { device in
                        Button(device.localizedName) { recorder.selectedMicrophoneID = device.uniqueID }
                    }
                    if !recorder.microphones.isEmpty { Divider() }
                    Button("Don't record microphone") { recorder.selectedMicrophoneID = nil }
                }
                let sound = recorder.sourceMode == .phone ? "iPhone sound" : "system audio"
                deviceMenu(
                    systemImage: recorder.systemAudioEnabled ? "speaker.wave.2" : "speaker.slash",
                    label: recorder.systemAudioEnabled ? (recorder.sourceMode == .phone ? sound : "System audio") : "No \(sound)"
                ) {
                    Button("Record \(sound)") { recorder.systemAudioEnabled = true }
                    Divider()
                    Button("Don't record \(sound)") { recorder.systemAudioEnabled = false }
                }

                barDivider

                Menu {
                    Picker("Countdown", selection: $settings.countdownSeconds) {
                        Text("No countdown").tag(0)
                        Text("3 seconds").tag(3)
                        Text("5 seconds").tag(5)
                        Text("10 seconds").tag(10)
                    }
                    Picker("Frame rate", selection: $settings.recordingFps) {
                        Text("30 fps").tag(30)
                        Text("60 fps").tag(60)
                    }
                    Toggle("Hide desktop icons", isOn: $settings.hideDesktopIcons)
                    Toggle("Show camera preview", isOn: Binding(get: { settings.showCameraPreview }, set: { settings.showCameraPreview = $0; recorder.updateCameraPreview() }))
                    Toggle("Record keystrokes", isOn: $settings.recordKeystrokes)
                    Toggle("Automatic zooms", isOn: $settings.createAutomaticZooms)
                    Divider()
                    Toggle("Compact (icons only)", isOn: $settings.pillCompact)
                        .disabled(vertical)
                    Menu("Dock Pill") {
                        ForEach(PillDock.menuChoices, id: \.title) { choice in
                            Button {
                                AppDelegate.shared.dockBar(side: choice.side, spot: choice.spot)
                            } label: {
                                if settings.pillDock?.side == choice.side && settings.pillDock?.spot == choice.spot {
                                    Label(choice.title, symbol: "checkmark")
                                } else {
                                    Text(choice.title)
                                }
                            }
                        }
                        Divider()
                        Button("Reset to Default Position") { AppDelegate.shared.resetBarPosition() }
                            .disabled(settings.pillCenter == nil && settings.pillDock == nil)
                    }
                    Divider()
                    Button("Recordings…") { openWindow(id: "projects"); NSApp.activate(ignoringOtherApps: true) }
                    Button("Settings…") { openAppSettings() }
                    Button("Permissions…") { PermissionsWindow.show() }
                    Button("Check for Updates…") { AppUpdater.shared.checkForUpdates() }
                    Divider()
                    SupportButton()
                } label: {
                    symbolImage("gearshape", size: 17, baked: .secondaryLabelColor)
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .tip("Recording options")
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            .disabled(recorder.isRecording || recorder.isBusy)
            .opacity((recorder.isRecording || recorder.isBusy) ? 0.5 : 1)

            barDivider

            Button {
                recorder.toggleRecording()
            } label: {
                ZStack {
                    RecordGlyph(stop: recorder.isRecording, outer: Color.primary.opacity(0.14), inner: Theme.record)
                        .opacity(recorder.isBusy ? 0 : 1)
                    if recorder.isBusy {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(recorder.isRecording ? "Stop recording" : "Start recording")
            .disabled(recorder.isBusy || (!recorder.isRecording && !recorder.canStartRecording))
            .tip(recorder.isBusy ? "Please wait…" : (recorder.isRecording ? "Stop Recording" : recorder.sourceMode == .phone && !recorder.canStartRecording ? "Connect your iPhone by cable first" : "Start Recording"))
        }
        .padding(.horizontal, vertical ? 8 : 12)
        .padding(.vertical, vertical ? 12 : 8)
        .floatingSurface(Capsule(style: .continuous))
    }

    @ViewBuilder
    private var barDivider: some View {
        if vertical {
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 22, height: 1)
                .padding(.vertical, 10)
        } else {
            Divider()
                .frame(height: 22)
                .padding(.horizontal, 10)
        }
    }

    /// Selected sources get the standard accent-tinted highlight.
    private func sourceLabel(_ title: String, symbol: String, selected: Bool) -> some View {
        Label(title, symbol: symbol, baked: .labelColor)
            .pillLabel(compact: compact)
            .lineLimit(1)
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .tip(title)
    }

    /// The monitor's real name (e.g. "Built-in Retina Display", "DELL
    /// U2720Q") when macOS can tell us one, via the matching NSScreen —
    /// SCDisplay itself only exposes an opaque numeric ID. Falls back to a
    /// positional "Display N" if no NSScreen matches.
    private func displayLabel(_ display: SCDisplay) -> String {
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  CGDirectDisplayID(number.uint32Value) == display.displayID else { continue }
            let name = screen.localizedName
            if !name.isEmpty { return name }
        }
        if let index = recorder.displays.firstIndex(where: { $0.displayID == display.displayID }) {
            return "Display \(index + 1)"
        }
        return "Display"
    }

    private func windowLabel(_ window: SCWindow) -> String {
        window.owningApplication?.applicationName ?? window.title ?? "Window"
    }

    /// Display/Window: a menu when there's more than one option, otherwise a
    /// plain toggle button that just switches the capture mode. The label
    /// shows the specific chosen display/window once that mode is active,
    /// not just the generic mode name.
    private func sourceMenuButton(mode: SourceMode, systemImage: String) -> some View {
        let isSelected = recorder.sourceMode == mode
        let title: String = {
            guard isSelected else { return mode.rawValue }
            switch mode {
            case .display:
                if let display = recorder.displays.first(where: { $0.displayID == recorder.selectedDisplayID }) {
                    return displayLabel(display)
                }
            case .window:
                if let window = recorder.windows.first(where: { $0.windowID == recorder.selectedWindowID }) {
                    return windowLabel(window)
                }
            case .area, .phone:
                break
            }
            return mode.rawValue
        }()

        let stack = sourceLabel(title, symbol: systemImage, selected: isSelected)

        return Group {
            if mode == .display {
                Menu {
                    ForEach(recorder.displays, id: \.displayID) { display in
                        Button {
                            recorder.sourceMode = .display
                            recorder.selectedDisplayID = display.displayID
                        } label: {
                            if display.displayID == recorder.selectedDisplayID && recorder.sourceMode == .display {
                                Label("\(displayLabel(display)) — \(display.width)×\(display.height)", symbol: "checkmark")
                            } else {
                                Text("\(displayLabel(display)) — \(display.width)×\(display.height)")
                            }
                        }
                    }
                } label: { stack }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .sourceHighlight(isSelected)
            } else {
                Menu {
                    if recorder.windows.isEmpty {
                        Text("No windows found")
                    }
                    ForEach(recorder.windows, id: \.windowID) { window in
                        Button {
                            recorder.sourceMode = .window
                            recorder.selectedWindowID = window.windowID
                        } label: {
                            if window.windowID == recorder.selectedWindowID && recorder.sourceMode == .window {
                                Label(windowLabel(window), symbol: "checkmark")
                            } else {
                                Text(windowLabel(window))
                            }
                        }
                    }
                } label: { stack }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .sourceHighlight(isSelected)
            }
        }
    }

    private var areaButton: some View {
        let isSelected = recorder.sourceMode == .area
        return Button {
            recorder.pickArea()
        } label: {
            sourceLabel("Area", symbol: "rectangle.dashed", selected: isSelected)
        }
        .buttonStyle(.plain)
        .sourceHighlight(isSelected)
        .tip(isSelected ? "Selected area — click to change it" : "Select an area to record, or type its exact size")
    }

    private var phoneMenu: some View {
        let isSelected = recorder.sourceMode == .phone
        let name = isSelected ? recorder.phones.first { $0.id == recorder.selectedPhoneID }?.name : nil
        return Menu {
            if recorder.phones.isEmpty {
                Text("No iPhone or iPad connected")
                Divider()
                Text("1. Connect it to this Mac with a cable")
                Text("2. Unlock it and tap Trust if it asks")
                Text("3. It appears here after a few seconds")
            }
            ForEach(recorder.phones) { phone in
                Button {
                    recorder.selectedPhoneID = phone.id
                    recorder.sourceMode = .phone
                } label: {
                    if isSelected, phone.id == recorder.selectedPhoneID {
                        Label(phone.name, symbol: "checkmark")
                    } else {
                        Text(phone.name)
                    }
                }
            }
        } label: {
            sourceLabel(name ?? SourceMode.phone.rawValue, symbol: "iphone", selected: isSelected)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .sourceHighlight(isSelected)
    }

    @ViewBuilder
    private func deviceMenu<Content: View>(systemImage: String, label: String, @ViewBuilder items: () -> Content) -> some View {
        Menu {
            items()
        } label: {
            Label(label, symbol: systemImage, baked: .labelColor)
                .pillLabel(compact: compact)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .tip(label)
        .padding(along, compact ? 6 : 10)
    }
}

private extension View {
    /// Full "icon + name" label, or icon only in compact mode.
    @ViewBuilder
    func pillLabel(compact: Bool) -> some View {
        if compact {
            self.labelStyle(.iconOnly).font(.body)
        } else {
            self.labelStyle(.titleAndIcon).font(.callout)
        }
    }

    /// Accent-tinted capsule behind the selected capture source.
    func sourceHighlight(_ selected: Bool) -> some View {
        padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule(style: .continuous).fill(selected ? Theme.accent.opacity(0.22) : .clear))
            .overlay(Capsule(style: .continuous).strokeBorder(selected ? Theme.accent.opacity(0.5) : .clear, lineWidth: 1))
    }
}
