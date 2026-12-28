import SwiftUI
import AppKit
import AVFoundation
import ApplicationServices

/// The macOS permissions Takeshot uses, with live status and a way to grant each.
///
/// Shown on first launch, from the pill's gear menu and Settings → General, and before Record
/// when Accessibility or Input Monitoring is missing. Before this window existed the system
/// prompts appeared only after Record was clicked, so the first take had no cursor tracking,
/// no automatic zooms and no keystrokes.
enum Permission: String, CaseIterable, Identifiable {
    case screen, accessibility, inputMonitoring, camera, microphone

    var id: String { rawValue }

    var title: String {
        switch self {
        case .screen: return "Screen Recording"
        case .accessibility: return "Accessibility"
        case .inputMonitoring: return "Input Monitoring"
        case .camera: return "Camera"
        case .microphone: return "Microphone"
        }
    }

    var reason: String {
        switch self {
        case .screen: return "Captures your screen, a window or an area."
        case .accessibility: return "Follows your cursor and clicks for smooth cursor and automatic zooms."
        case .inputMonitoring: return "Shows the keys you press in the video."
        case .camera: return "Only if you record yourself, or an iPhone connected by cable."
        case .microphone: return "Only if you record your voice."
        }
    }

    var symbol: String {
        switch self {
        case .screen: return "rectangle.dashed.badge.record"
        case .accessibility: return "cursorarrow.motionlines"
        case .inputMonitoring: return "keyboard"
        case .camera: return "video"
        case .microphone: return "mic"
        }
    }

    var importance: String {
        switch self {
        case .screen: return "Required"
        case .accessibility, .inputMonitoring: return "Recommended"
        case .camera, .microphone: return "Optional"
        }
    }

    /// macOS applies these two only after the app restarts.
    var needsRestart: Bool { self == .screen || self == .inputMonitoring }

    var settingsURL: URL {
        let anchor: String
        switch self {
        case .screen: anchor = "Privacy_ScreenCapture"
        case .accessibility: anchor = "Privacy_Accessibility"
        case .inputMonitoring: anchor = "Privacy_ListenEvent"
        case .camera: anchor = "Privacy_Camera"
        case .microphone: anchor = "Privacy_Microphone"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }

    /// Dev hook: `TAKESHOT_TEST_PERMISSIONS_MISSING=accessibility,inputMonitoring` makes those
    /// read as missing, so the window can be checked without revoking real grants.
    private static let simulatedMissing: Set<String> = Set(
        (ProcessInfo.processInfo.environment["TAKESHOT_TEST_PERMISSIONS_MISSING"] ?? "")
            .split(separator: ",").map { String($0) }
    )

    var isGranted: Bool {
        if Self.simulatedMissing.contains(rawValue) { return false }
        switch self {
        case .screen: return CGPreflightScreenCaptureAccess()
        case .accessibility: return AXIsProcessTrusted()
        case .inputMonitoring: return CGPreflightListenEventAccess()
        case .camera: return AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        case .microphone: return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        }
    }

    /// Shows the system prompt when macOS still allows one, otherwise opens the right pane of
    /// System Settings (after a denial macOS never prompts again).
    @MainActor
    func request() {
        switch self {
        case .screen:
            if !CGRequestScreenCaptureAccess() { NSWorkspace.shared.open(settingsURL) }
        case .accessibility:
            let opts: NSDictionary = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            if !AXIsProcessTrustedWithOptions(opts) { NSWorkspace.shared.open(settingsURL) }
        case .inputMonitoring:
            if !CGRequestListenEventAccess() { NSWorkspace.shared.open(settingsURL) }
        case .camera, .microphone:
            let media: AVMediaType = self == .camera ? .video : .audio
            if AVCaptureDevice.authorizationStatus(for: media) == .notDetermined {
                AVCaptureDevice.requestAccess(for: media) { _ in }
            } else {
                NSWorkspace.shared.open(settingsURL)
            }
        }
    }

    /// Missing permissions that matter before a recording starts.
    static func missingBeforeRecording(recordKeystrokes: Bool) -> [Permission] {
        var list: [Permission] = [.screen, .accessibility]
        if recordKeystrokes { list.append(.inputMonitoring) }
        return list.filter { !$0.isGranted }
    }
}

@MainActor
final class PermissionsModel: ObservableObject {
    @Published private(set) var granted: [Permission: Bool] = [:]
    /// Permissions granted while the app was running that only take effect after a restart.
    @Published private(set) var restartNeeded = false
    private var timer: Timer?
    private var initial: [Permission: Bool] = [:]

    init() {
        refresh()
        initial = granted
    }

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func refresh() {
        var next: [Permission: Bool] = [:]
        for p in Permission.allCases { next[p] = p.isGranted }
        if next != granted { granted = next }
        let changed = Permission.allCases.contains { $0.needsRestart && initial[$0] == false && next[$0] == true }
        if changed != restartNeeded { restartNeeded = changed }
    }

    func isGranted(_ p: Permission) -> Bool { granted[p] ?? false }
}

/// One row per permission: icon, name, reason, and a ✓ or a Grant button.
struct PermissionRows: View {
    @ObservedObject var model: PermissionsModel

    var body: some View {
        ForEach(Permission.allCases) { p in
            HStack(alignment: .center, spacing: 12) {
                symbolImage(p.symbol, size: 20)
                    .font(.system(size: 17))
                    .frame(width: 28)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(p.title).fontWeight(.medium)
                        Text(p.importance)
                            .font(.caption2)
                            .foregroundStyle(p == .screen ? Color.primary : .secondary)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    }
                    Text(p.reason).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if model.isGranted(p) {
                    Label("Allowed", symbol: "checkmark.circle.fill")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 18))
                        .foregroundStyle(.green)
                        .help("Allowed")
                } else {
                    Button("Allow…") {
                        p.request()
                        model.refresh()
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }
}

struct PermissionsView: View {
    enum Mode { case general, beforeRecording }

    @ObservedObject var model: PermissionsModel
    var mode: Mode
    var onRecordAnyway: (() -> Void)?
    var onClose: () -> Void

    private var allRecommendedGranted: Bool {
        [Permission.screen, .accessibility, .inputMonitoring].allSatisfy { model.isGranted($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(mode == .beforeRecording ? "Before you record" : "Set up permissions")
                    .font(.title2.weight(.semibold))
                Text(mode == .beforeRecording
                     ? "Some permissions are still missing. Without them this recording won't follow your cursor or show your keys."
                     : "macOS asks you to allow these once. Everything stays on your Mac.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                PermissionRows(model: model)
            }
            if model.restartNeeded {
                HStack(spacing: 10) {
                    symbolImage("arrow.clockwise.circle").foregroundStyle(.orange)
                    Text("macOS applies Screen Recording and Input Monitoring after Takeshot restarts.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Quit & Reopen") { PermissionsWindow.relaunch() }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
            }
            HStack {
                Button("Open Privacy & Security…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy")!)
                }
                .buttonStyle(.link)
                Spacer()
                if mode == .beforeRecording {
                    Button("Cancel") { onClose() }
                        .keyboardShortcut(.cancelAction)
                    Button(allRecommendedGranted ? "Record" : "Record Anyway") { onRecordAnyway?() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.isGranted(.screen))
                } else {
                    Button(allRecommendedGranted ? "Done" : "Later") { onClose() }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }
}

/// Owns the single Permissions window (plain AppKit, so it can be opened from anywhere,
/// including `AppDelegate` at launch before any SwiftUI scene is focused).
@MainActor
enum PermissionsWindow {
    private static var window: NSWindow?
    private static var model: PermissionsModel?

    static func show(mode: PermissionsView.Mode = .general, onRecordAnyway: (() -> Void)? = nil) {
        close()
        let model = PermissionsModel()
        Self.model = model
        let view = PermissionsView(model: model, mode: mode, onRecordAnyway: {
            close()
            onRecordAnyway?()
        }, onClose: { close() })
        let hosting = NSHostingController(rootView: view.panelBackground().appStyle())
        let w = NSWindow(contentViewController: hosting)
        w.title = "Permissions"
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        w.identifier = NSUserInterfaceItemIdentifier("permissions")
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    static func close() {
        window?.close()
        window = nil
        model?.stop()
        model = nil
    }

    /// Shown once, on the first launch where something recommended is missing.
    static func showOnFirstLaunchIfNeeded() {
        let key = "permissionsIntroShown"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        let missing = [Permission.screen, .accessibility, .inputMonitoring].contains { !$0.isGranted }
        if missing { show() }
    }

    /// Opens a new copy of the app after this one quits.
    static func relaunch() {
        let path = Bundle.main.bundleURL.path
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", path]
        try? task.run()
        NSApp.terminate(nil)
    }
}
