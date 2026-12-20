import SwiftUI
import AppKit

extension View {
    /// Tooltip for an icon. Graphite draws its own, which appears sooner than the system's;
    /// longer explanations on settings stay with `.help`.
    /// `beside`: to the right of the icon instead of below (for vertical bars).
    func tip(_ text: String, beside: Bool = false) -> some View { modifier(Tip(text: text, beside: beside)) }
}

private struct Tip: ViewModifier {
    let text: String
    var beside = false

    func body(content: Content) -> some View {
        if Theme.isGraphite {
            content.background(TipAnchor(text: text, beside: beside)).accessibilityHint(text)
        } else {
            content.help(text)
        }
    }
}

/// Watches the mouse over the control it is the background of, without taking any clicks.
private struct TipAnchor: NSViewRepresentable {
    let text: String
    var beside = false

    func makeNSView(context: Context) -> TipAnchorView { TipAnchorView() }
    func updateNSView(_ view: TipAnchorView, context: Context) { view.beside = beside; view.update(text) }
    static func dismantleNSView(_ view: TipAnchorView, coordinator: ()) { TipPanel.shared.hide(for: view) }
}

private final class TipAnchorView: NSView {
    private(set) var text = ""
    var beside = false

    func update(_ text: String) {
        guard text != self.text else { return }
        self.text = text
        TipPanel.shared.refresh(self)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // Always: the pill is used while another app is in front.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { TipPanel.shared.hide(for: self) }
        // TAKESHOT_TEST_TIP=<text>: shows the tip with this text 3 s after opening.
        if window != nil, let wanted = ProcessInfo.processInfo.environment["TAKESHOT_TEST_TIP"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                if let self, self.text == wanted { TipPanel.shared.show(self) }
            }
        }
    }

    override func mouseEntered(with event: NSEvent) {
        // Not when another window covers this one at that point.
        guard let window, NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber else { return }
        TipPanel.shared.schedule(self)
    }

    override func mouseExited(with event: NSEvent) { TipPanel.shared.hide(for: self) }
}

/// The one tooltip window, moved to whichever icon the mouse is on.
@MainActor
private final class TipPanel {
    static let shared = TipPanel()

    private weak var anchor: TipAnchorView?
    private var pending: DispatchWorkItem?
    private var lastHidden = Date.distantPast
    private var monitor: Any?

    private let label = NSTextField(labelWithString: "")
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)

    private init() {
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = NSColor(white: 1, alpha: 0.92)
        label.maximumNumberOfLines = 3
        label.lineBreakMode = .byWordWrapping
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(white: 0.17, alpha: 1).cgColor
        box.layer?.cornerRadius = 8
        box.layer?.cornerCurve = .continuous
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor(white: 1, alpha: 0.12).cgColor
        box.addSubview(label)
        panel.contentView = box
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    func schedule(_ view: TipAnchorView) {
        pending?.cancel()
        anchor = view
        // Going from one icon to the next shows the following tip at once.
        let delay = Date().timeIntervalSince(lastHidden) < 0.4 ? 0.05 : 0.4
        let work = DispatchWorkItem { [weak self, weak view] in
            guard let self, let view, self.anchor === view else { return }
            self.show(view)
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]) { [weak self] e in
                self?.dismiss()
                return e
            }
        }
    }

    func show(_ view: TipAnchorView) {
        guard let window = view.window, window.isVisible, !view.text.isEmpty else { return }
        anchor = view
        label.stringValue = view.text
        let size = label.sizeThatFits(NSSize(width: 260, height: 200))
        label.frame = NSRect(x: 10, y: 6, width: ceil(size.width), height: ceil(size.height))
        let box = NSSize(width: ceil(size.width) + 20, height: ceil(size.height) + 12)
        let target = window.convertToScreen(view.convert(view.bounds, to: nil))
        let area = (window.screen ?? NSScreen.main)?.visibleFrame ?? target
        var origin = NSPoint(x: target.midX - box.width / 2, y: target.minY - box.height - 7)
        if view.beside { origin = NSPoint(x: target.maxX + 8, y: target.midY - box.height / 2) }
        if origin.y < area.minY { origin.y = target.maxY + 7 }
        origin.x = min(max(origin.x, area.minX + 4), area.maxX - box.width - 4)
        panel.setFrame(NSRect(origin: origin, size: box), display: true)
        panel.invalidateShadow()
        panel.orderFrontRegardless()
    }

    /// The text changed while it is showing ("Play" → "Pause").
    func refresh(_ view: TipAnchorView) {
        if anchor === view, panel.isVisible { show(view) }
    }

    func hide(for view: TipAnchorView) {
        if anchor === view { dismiss() }
    }

    private func dismiss() {
        pending?.cancel()
        pending = nil
        anchor = nil
        if panel.isVisible { lastHidden = Date(); panel.orderOut(nil) }
    }
}
