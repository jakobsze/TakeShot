import AVFoundation
import AppKit
import ScreenCaptureKit

/// Recording for AI apps. Only with its own setting on, always after a visible countdown, and only
/// recordings started here can be stopped or paused from here.
@MainActor
enum AIRecording {
    /// The recording bar's model, set when the bar appears.
    static weak var recorder: RecorderViewModel?
    /// The take started by an AI app, while it runs.
    private static var take: UUID?

    static func run(_ name: String, _ a: AIArguments) async throws -> AIToolResult {
        guard let recorder else { throw AIToolError("Takeshot is still starting. Try again in a moment.") }
        switch name {
        case "list_recording_sources": return try await sources(recorder)
        case "start_recording": return try await start(recorder, a)
        default: return try await control(recorder, a)
        }
    }

    private static func checkPermission() throws {
        guard Permission.screen.isGranted else { throw AIToolError("macOS doesn't let Takeshot record the screen yet. Ask the user to allow it in Takeshot: Settings, General, Permissions.") }
    }

    private static func state(_ recorder: RecorderViewModel) -> String {
        recorder.isRecording ? (recorder.isPaused ? "paused" : "recording") : (recorder.isBusy ? "starting or saving" : "ready")
    }

    private static func sources(_ recorder: RecorderViewModel) async throws -> AIToolResult {
        try checkPermission()
        let (displays, windows) = try await recorder.freshSources()
        return .object([
            "state": state(recorder),
            "displays": displays.map { ["id": Int($0.displayID), "width": $0.width, "height": $0.height, "main": $0.displayID == CGMainDisplayID()] as [String: Any] },
            "windows": windows.map { ["id": Int($0.windowID), "app": $0.owningApplication?.applicationName ?? "", "title": $0.title ?? "", "width": Int($0.frame.width), "height": Int($0.frame.height)] as [String: Any] },
        ])
    }

    private static func start(_ recorder: RecorderViewModel, _ a: AIArguments) async throws -> AIToolResult {
        try checkPermission()
        guard !recorder.isRecording, !recorder.isBusy else { throw AIToolError("Takeshot is already recording.") }
        let limit = try a.number("stop_after")
        if let limit, !(2...3600).contains(limit) { throw AIToolError("stop_after must be 2 to 3600 seconds.") }
        let kind = try a.string("source") ?? "display"
        let id = try a.number("id").map { UInt32(clamping: Int($0)) }
        let (displays, windows) = try await recorder.freshSources()
        let source: CaptureSource
        switch kind {
        case "display":
            guard let display = displays.first(where: { $0.displayID == id ?? CGMainDisplayID() }) else { throw AIToolError("There is no such display. Use list_recording_sources.") }
            source = .display(display)
        case "window":
            guard let id else { throw AIToolError("“id” is missing. Use list_recording_sources to pick a window.") }
            guard let window = windows.first(where: { $0.windowID == id }) else { throw AIToolError("That window isn't open any more. Use list_recording_sources.") }
            source = .window(window)
        default: throw AIToolError("“source” must be display or window.")
        }
        var microphone: String?, camera: String?
        if try a.bool("microphone") == true {
            guard Permission.microphone.isGranted else { throw AIToolError("Takeshot isn't allowed to use the microphone. The user can allow it in Settings, General, Permissions.") }
            microphone = recorder.selectedMicrophoneID ?? AVCaptureDevice.default(for: .audio)?.uniqueID
            if microphone == nil { throw AIToolError("No microphone is connected.") }
        }
        if try a.bool("camera") == true {
            guard Permission.camera.isGranted else { throw AIToolError("Takeshot isn't allowed to use the camera. The user can allow it in Settings, General, Permissions.") }
            camera = recorder.selectedCameraID
            if camera == nil { throw AIToolError("No camera is chosen in Takeshot. Ask the user to choose one in the recording bar.") }
        }
        let sound = try a.bool("system_audio") ?? false
        // Another call may have started one while the sources were read.
        guard !recorder.isRecording, !recorder.isBusy else { throw AIToolError("Takeshot is already recording.") }
        recorder.startForAI(source: source, camera: camera, microphone: microphone, systemAudio: sound)
        while recorder.isBusy { try await Task.sleep(nanoseconds: 100_000_000) }
        guard recorder.isRecording else { throw AIToolError("The recording didn't start: the user cancelled it, or macOS refused. \(recorder.statusMessage.hasPrefix("Failed") ? recorder.statusMessage : "")") }
        let this = UUID()
        take = this
        if let limit {
            Task {
                while take == this, recorder.isRecording, recorder.elapsed < limit { try? await Task.sleep(nanoseconds: 100_000_000) }
                if take == this, recorder.isRecording, !recorder.isBusy { recorder.toggleRecording() }
            }
        }
        return .object(["state": "recording", "next": limit.map { "It stops by itself after \($0) s. Then use the recording “latest”." } ?? "Call control_recording with “stop” when finished."])
    }

    private static func control(_ recorder: RecorderViewModel, _ a: AIArguments) async throws -> AIToolResult {
        let action = try a.requiredString("action")
        guard recorder.isRecording else { throw AIToolError("Nothing is being recorded.") }
        guard take != nil else { throw AIToolError("The user started this recording, so only they can stop or pause it.") }
        switch action {
        case "pause": if !recorder.isPaused { recorder.togglePause() }
        case "resume": if recorder.isPaused { recorder.togglePause() }
        case "stop":
            let before = recorder.lastRecordingURL
            if !recorder.isBusy { recorder.toggleRecording() }
            while recorder.isRecording || recorder.isBusy { try await Task.sleep(nanoseconds: 100_000_000) }
            guard let folder = recorder.lastRecordingURL, folder != before else { throw AIToolError(recorder.statusMessage) }
            return .object(["state": "saved", "recording": folder.lastPathComponent])
        default: throw AIToolError("“action” must be stop, pause or resume.")
        }
        return .object(["state": state(recorder), "seconds": round2(recorder.elapsed)])
    }

    /// Any recording that ends or is started by the user is no longer an AI app's.
    static func takeEnded() { take = nil }
}
