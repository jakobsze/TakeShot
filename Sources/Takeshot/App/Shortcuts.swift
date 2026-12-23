import SwiftUI
import AppKit
import Carbon

/// What a keyboard shortcut can be set for in Settings → Shortcuts.
enum ShortcutAction: String, CaseIterable, Identifiable {
    case toggleRecording, togglePause, cancelRecording
    case split, addZoom, export

    var id: String { rawValue }

    /// Works in every app (a system-wide hotkey); the others only in the editor.
    var isGlobal: Bool { Self.global.contains(self) }
    static let global: [ShortcutAction] = [.toggleRecording, .togglePause, .cancelRecording]
    static let editor: [ShortcutAction] = [.split, .addZoom, .export]

    var label: String {
        switch self {
        case .toggleRecording: return "Start / stop recording"
        case .togglePause: return "Pause / resume recording"
        case .cancelRecording: return "Cancel recording"
        case .split: return "Split at playhead"
        case .addZoom: return "Add zoom"
        case .export: return "Export"
        }
    }

    var defaultCombo: KeyCombo {
        switch self {
        case .toggleRecording: return KeyCombo(keyCode: UInt16(kVK_ANSI_R), modifiers: [.option, .shift, .command], key: "r")
        case .togglePause: return KeyCombo(keyCode: UInt16(kVK_ANSI_P), modifiers: [.option, .shift, .command], key: "p")
        case .cancelRecording: return KeyCombo(keyCode: UInt16(kVK_ANSI_X), modifiers: [.option, .shift, .command], key: "x")
        case .split: return KeyCombo(keyCode: UInt16(kVK_ANSI_B), modifiers: .command, key: "b")
        case .addZoom: return KeyCombo(keyCode: UInt16(kVK_ANSI_Z), modifiers: .option, key: "z")
        case .export: return KeyCombo(keyCode: UInt16(kVK_ANSI_E), modifiers: .command, key: "e")
        }
    }
}

struct KeyCombo: Codable, Equatable {
    var keyCode: UInt16
    /// `NSEvent.ModifierFlags`, only ⌃⌥⇧⌘.
    private var flags: UInt
    /// What the key types without modifiers.
    var key: String

    static let allModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
    var modifiers: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: flags) }

    init(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, key: String) {
        self.keyCode = keyCode
        flags = modifiers.intersection(Self.allModifiers).rawValue
        self.key = key
    }

    init?(event: NSEvent) {
        guard let key = event.characters(byApplyingModifiers: []), !key.isEmpty else { return nil }
        self.init(keyCode: event.keyCode, modifiers: event.modifierFlags, key: key.lowercased())
    }

    /// The same keys pressed (the typed character may differ between keyboard layouts).
    func isSame(as other: KeyCombo) -> Bool { keyCode == other.keyCode && flags == other.flags }

    /// "⌥⇧⌘R", in the order macOS menus use.
    var display: String {
        let m = modifiers
        return (m.contains(.control) ? "⌃" : "") + (m.contains(.option) ? "⌥" : "") + (m.contains(.shift) ? "⇧" : "")
            + (m.contains(.command) ? "⌘" : "") + (KeystrokeTrack.specialKeyName(Int(keyCode)) ?? key.uppercased())
    }

    var isFunctionKey: Bool { (KeystrokeTrack.specialKeyName(Int(keyCode)) ?? "").range(of: #"^F\d+$"#, options: .regularExpression) != nil }

    var carbonModifiers: UInt32 {
        let m = modifiers
        return UInt32((m.contains(.command) ? cmdKey : 0) | (m.contains(.option) ? optionKey : 0)
            | (m.contains(.shift) ? shiftKey : 0) | (m.contains(.control) ? controlKey : 0))
    }

    var swiftUI: KeyboardShortcut? {
        guard let c = key.first else { return nil }
        let m = modifiers
        var e: SwiftUI.EventModifiers = []
        if m.contains(.command) { e.insert(.command) }
        if m.contains(.option) { e.insert(.option) }
        if m.contains(.shift) { e.insert(.shift) }
        if m.contains(.control) { e.insert(.control) }
        return KeyboardShortcut(KeyEquivalent(c), modifiers: e)
    }
}

/// The user's shortcuts: only changes from the defaults are saved (null = none).
@MainActor
final class ShortcutStore: ObservableObject {
    static let shared = ShortcutStore()

    @Published private(set) var changes: [String: KeyCombo?] = [:]
    /// The action whose new keys are being typed in Settings. Hotkeys are off meanwhile, so
    /// pressing one records it instead of starting a recording.
    @Published var recording: ShortcutAction? {
        didSet { if (recording == nil) != (oldValue == nil) { onChange?() } }
    }
    /// Global shortcuts macOS refused, usually because another app holds them.
    @Published var refused: Set<ShortcutAction> = []
    /// Registers the hotkeys again.
    var onChange: (() -> Void)?

    private let defaults: UserDefaults
    private static let key = "keyboardShortcuts"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key), let saved = try? JSONDecoder().decode([String: KeyCombo?].self, from: data) {
            changes = saved
        }
    }

    func combo(_ action: ShortcutAction) -> KeyCombo? {
        if let changed = changes[action.rawValue] { return changed }
        return action.defaultCombo
    }

    /// " (⌘B)" for tooltips, or nothing when the action has no shortcut.
    func hint(_ action: ShortcutAction) -> String { combo(action).map { " (\($0.display))" } ?? "" }

    func isChanged(_ action: ShortcutAction) -> Bool { changes.keys.contains(action.rawValue) }

    /// Sets the shortcut (nil = none), or returns why it can't be used.
    @discardableResult
    func set(_ action: ShortcutAction, to combo: KeyCombo?) -> String? {
        if let combo, let problem = problem(with: combo, for: action) { return problem }
        var next = changes
        if let combo, combo.isSame(as: action.defaultCombo) { next.removeValue(forKey: action.rawValue) } else { next.updateValue(combo, forKey: action.rawValue) }
        save(next)
        return nil
    }

    /// Back to the default, unless another action uses those keys now.
    func reset(_ action: ShortcutAction) -> String? { set(action, to: action.defaultCombo) }

    func resetAll() { save([:]) }

    private func save(_ next: [String: KeyCombo?]) {
        changes = next
        if next.isEmpty { defaults.removeObject(forKey: Self.key) } else { defaults.set(try? JSONEncoder().encode(next), forKey: Self.key) }
        onChange?()
    }

    func problem(with combo: KeyCombo, for action: ShortcutAction) -> String? {
        if combo.modifiers.intersection([.command, .option, .control]).isEmpty, !combo.isFunctionKey {
            return "Add ⌘, ⌥ or ⌃: \(combo.display) alone is needed for typing."
        }
        if let other = ShortcutAction.allCases.first(where: { $0 != action && self.combo($0)?.isSame(as: combo) == true }) {
            return "\(combo.display) is already used for “\(other.label)”."
        }
        if let name = Self.standard.first(where: { $0.0.isSame(as: combo) })?.1 { return "\(combo.display) is the standard shortcut for \(name)." }
        if Self.systemUses(combo) { return "\(combo.display) is used by macOS (System Settings › Keyboard)." }
        return nil
    }

    /// Menu and window shortcuts that every Mac app has, plus Takeshot's own fixed ones.
    private static let standard: [(KeyCombo, String)] = {
        func c(_ code: Int, _ key: String, _ m: NSEvent.ModifierFlags = .command) -> KeyCombo { KeyCombo(keyCode: UInt16(code), modifiers: m, key: key) }
        return [
            (c(kVK_ANSI_Q, "q"), "Quit"), (c(kVK_ANSI_W, "w"), "Close Window"), (c(kVK_ANSI_H, "h"), "Hide"),
            (c(kVK_ANSI_H, "h", [.option, .command]), "Hide Others"), (c(kVK_ANSI_M, "m"), "Minimise"), (c(kVK_ANSI_C, "c"), "Copy"),
            (c(kVK_ANSI_V, "v"), "Paste"), (c(kVK_ANSI_X, "x"), "Cut"), (c(kVK_ANSI_A, "a"), "Select All"), (c(kVK_ANSI_Z, "z"), "Undo"),
            (c(kVK_ANSI_Z, "z", [.shift, .command]), "Redo"), (c(kVK_ANSI_Comma, ","), "Settings"), (c(kVK_ANSI_O, "o", [.shift, .command]), "Recordings"),
        ]
    }()

    /// Spotlight, screenshots, input sources and so on, as set in System Settings.
    private static func systemUses(_ combo: KeyCombo) -> Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let keys = list?.takeRetainedValue() as? [[String: Any]] else { return false }
        return keys.contains {
            $0[kHISymbolicHotKeyEnabled as String] as? Bool == true
                && $0[kHISymbolicHotKeyCode as String] as? Int == Int(combo.keyCode)
                && ($0[kHISymbolicHotKeyModifiers as String] as? Int).map { UInt32($0) & UInt32(cmdKey | optionKey | shiftKey | controlKey) } == combo.carbonModifiers
        }
    }
}

/// One line in Settings → Shortcuts: click the keys, then press the new ones.
struct ShortcutRow: View {
    let action: ShortcutAction
    @ObservedObject var store: ShortcutStore
    @State private var problem: String?

    var body: some View {
        let recording = store.recording == action
        LabeledContent {
            HStack(spacing: 6) {
                if store.isChanged(action) {
                    Button { problem = store.reset(action) } label: { symbolImage("arrow.counterclockwise") }
                        .buttonStyle(.borderless)
                        .tip("Back to \(action.defaultCombo.display)")
                }
                Button { problem = nil; store.recording = recording ? nil : action } label: {
                    Text(recording ? "Press the keys…" : (store.combo(action)?.display ?? "None"))
                        .monospaced(!recording && store.combo(action) != nil)
                        .foregroundStyle(recording ? Theme.accent : (store.combo(action) == nil ? Color.secondary : Color.primary))
                        .frame(minWidth: 96)
                }
                .controlSize(.small)
                .help(recording ? "Esc cancels, ⌫ removes the shortcut" : "Click, then press the new keys")
                .accessibilityLabel("\(action.label): \(store.combo(action)?.display ?? "no shortcut")")
                .background { if recording { KeyRecorder(onKey: handle, onLeave: { problem = nil; store.recording = nil }) } }
            }
        } label: {
            Text(action.label)
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.orange)
            } else if recording {
                Text("Esc cancels, ⌫ removes the shortcut.").font(.caption).foregroundStyle(.secondary)
            } else if store.refused.contains(action) {
                Text("macOS didn't accept this one, another app may use it.").font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func handle(_ event: NSEvent) {
        let plain = event.modifierFlags.intersection(KeyCombo.allModifiers).isEmpty
        if plain, event.keyCode == 53 { problem = nil; store.recording = nil; return }
        if plain, event.keyCode == 51 || event.keyCode == 117 {
            store.set(action, to: nil)
            problem = nil
            store.recording = nil
            return
        }
        guard let combo = KeyCombo(event: event) else { return }
        problem = store.set(action, to: combo)
        // Stays ready for other keys when these can't be used.
        if problem == nil { store.recording = nil }
    }
}

/// While it is on screen, takes every key press in its window.
private struct KeyRecorder: NSViewRepresentable {
    let onKey: (NSEvent) -> Void
    let onLeave: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(), c = context.coordinator
        c.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view, weak c] event in
            guard let c, let window = view?.window, event.window === window else { return event }
            c.onKey(event)
            return nil
        }
        c.observer = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak view, weak c] note in
            if let window = view?.window, note.object as? NSWindow === window { c?.onLeave() }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) { context.coordinator.onKey = onKey; context.coordinator.onLeave = onLeave }
    func makeCoordinator() -> Coordinator { Coordinator(onKey: onKey, onLeave: onLeave) }
    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        if let m = coordinator.monitor { NSEvent.removeMonitor(m) }
        if let o = coordinator.observer { NotificationCenter.default.removeObserver(o) }
    }

    final class Coordinator {
        var onKey: (NSEvent) -> Void, onLeave: () -> Void
        var monitor: Any?, observer: NSObjectProtocol?
        init(onKey: @escaping (NSEvent) -> Void, onLeave: @escaping () -> Void) { self.onKey = onKey; self.onLeave = onLeave }
    }
}
