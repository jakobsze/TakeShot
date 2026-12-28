import SwiftUI
import AppKit

/// The editor's panel sizes: remembered for every project, and limited to what fits the window.
enum PanelSize {
    static let inspectorDefault: Double = 400
    static let inspectorKey = "inspectorWidth"
    static let timelineKey = "timelineScale"
    /// Narrower and the tab strips' labels touch each other.
    static let inspectorRange: ClosedRange<Double> = 360...640
    /// The left side (preview, controls, timeline) keeps at least this.
    static let leftMinimum: Double = 620
    static let scaleRange: ClosedRange<Double> = 0.75...2.5
    static let previewMinimum: Double = 200
    static let transport: Double = 48

    static func inspector(_ wanted: Double, window: CGFloat) -> Double {
        let room = max(inspectorRange.lowerBound, Double(window) - leftMinimum)
        return min(max(wanted, inspectorRange.lowerBound), inspectorRange.upperBound, room)
    }

    /// Row scale for the timeline. `natural`: its height at 1. `rows`: the part of it that scales.
    static func scale(_ wanted: Double, window: CGFloat, natural: CGFloat, rows: CGFloat) -> Double {
        let room = 1 + (Double(window) - previewMinimum - transport - Double(natural)) / Double(rows)
        return max(scaleRange.lowerBound, min(wanted, scaleRange.upperBound, room))
    }
}

private struct InspectorWidthKey: EnvironmentKey {
    static let defaultValue = PanelSize.inspectorDefault
}

extension EnvironmentValues {
    /// The settings panel's current width, for content that fits more in when it is wider.
    var inspectorWidth: Double {
        get { self[InspectorWidthKey.self] }
        set { self[InspectorWidthKey.self] = newValue }
    }
}

/// An invisible strip over a panel's edge: drag it to resize the panel, double-click for the usual
/// size. An AppKit view, so the resize cursor stays during a drag and the window doesn't move along.
struct PanelResizer: NSViewRepresentable {
    enum Edge { case leading, top }
    let edge: Edge
    let label: String
    /// Current size in points; the drag starts from it.
    let size: Double
    let onResize: (Double) -> Void
    let onReset: () -> Void

    func makeNSView(context: Context) -> Handle {
        let view = Handle()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.splitter)
        view.setAccessibilityLabel(label)
        view.toolTip = "Drag to resize, double-click to reset"
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: Handle, context: Context) {
        view.edge = edge
        view.size = size
        view.onResize = onResize
        view.onReset = onReset
    }

    final class Handle: NSView {
        var edge = Edge.leading
        var size = 0.0
        var onResize: (Double) -> Void = { _ in }
        var onReset: () -> Void = {}
        private var start: (mouse: NSPoint, size: Double)?
        private var hovered = false { didSet { needsDisplay = true } }

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: edge == .leading ? .resizeLeftRight : .resizeUpDown)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { hovered = true }
        override func mouseExited(with event: NSEvent) { hovered = false }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { start = nil; onReset(); return }
            start = (event.locationInWindow, size)
            needsDisplay = true
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            let p = event.locationInWindow
            onResize(start.size + Double(edge == .leading ? start.mouse.x - p.x : p.y - start.mouse.y))
        }

        override func mouseUp(with event: NSEvent) {
            start = nil
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            guard hovered || start != nil else { return }
            NSColor.labelColor.withAlphaComponent(start != nil ? 0.5 : 0.3).setFill()
            (edge == .leading ? NSRect(x: bounds.midX - 1, y: 0, width: 2, height: bounds.height)
                              : NSRect(x: 0, y: bounds.midY - 1, width: bounds.width, height: 2)).fill()
        }
    }
}
