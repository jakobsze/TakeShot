import SwiftUI

/// The project's name and length in the editor's title bar. Click the name to change it there:
/// Return or clicking elsewhere saves, Esc cancels.
struct ProjectTitle: View {
    @ObservedObject var model: EditorModel
    @State private var editing = false
    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if editing {
                NameField(name: model.project.name) { name in
                    editing = false
                    if let name { model.rename(name) }
                }
                .frame(height: 16)
                .modifier(NameBox(lit: true))
            } else {
                Text(model.project.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .modifier(NameBox(lit: hovered))
                    .contentShape(Rectangle())
                    .onHover { hovered = $0 }
                    .onTapGesture {
                        hovered = false
                        editing = true
                    }
                    .tip("Click to rename")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Renames the project")
            }
            Text(formatTime(model.duration, tenths: false))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.leading, 6)
        }
        .frame(width: 240, alignment: .leading)
    }

    private struct NameBox: ViewModifier {
        let lit: Bool
        func body(content: Content) -> some View {
            content
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(lit ? 0.1 : 0)))
        }
    }
}

/// The text field for the name. AppKit's own, because a SwiftUI field in a toolbar doesn't take the
/// keyboard when it appears. Calls `onEnd` once: with the text (Return, clicking elsewhere) or nil (Esc).
private struct NameField: NSViewRepresentable {
    let name: String
    let onEnd: (String?) -> Void

    final class Field: NSTextField {
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            // Most of the editor doesn't take the keyboard, so a click there wouldn't end the typing by itself.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self, let window = self.window else { return event }
                if event.window !== window || !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) { window.makeFirstResponder(nil) }
                return event
            }
            // Starts with the whole name selected.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.window?.makeFirstResponder(self)
            }
        }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field(string: name)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13, weight: .semibold)
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        field.setAccessibilityLabel("Project name")
        return field
    }

    func updateNSView(_ field: Field, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onEnd: onEnd) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        private var onEnd: ((String?) -> Void)?
        init(onEnd: @escaping (String?) -> Void) { self.onEnd = onEnd }

        private func end(_ name: String?) {
            let call = onEnd
            onEnd = nil
            call?(name)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.cancelOperation(_:)) else { return false }
            end(nil)
            return true
        }

        // Also when the window loses the keyboard or closes: AppKit ends the editing itself.
        func controlTextDidEndEditing(_ note: Notification) { end((note.object as? NSTextField)?.stringValue) }
    }
}

/// Hides the system's own title text (`ProjectTitle` is shown instead). The window keeps its title
/// for the Window menu, Mission Control and VoiceOver.
struct HiddenWindowTitle: NSViewRepresentable {
    final class Finder: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.titleVisibility = .hidden
        }
    }
    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) {
        if view.window?.titleVisibility != .hidden { view.window?.titleVisibility = .hidden }
    }
}
