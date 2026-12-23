import AppKit
import SwiftUI
import ScreenCaptureKit
import Combine

/// Picks a capture region: a full-screen overlay (one borderless window per display) where the user
/// drags a box, then moves it, resizes it or types its exact size in pixels, and confirms.
/// Resolves to the `SCDisplay` the box is on plus its rect in that display's own points (top-left
/// origin, matching `SCDisplay.frame`), or nil if cancelled.
@MainActor
enum AreaSelectionOverlay {
    static func present(initial: (displayID: CGDirectDisplayID, rect: CGRect)? = nil, confirmTitle: String = "Use This Area",
                        completion: @escaping ((SCDisplay, CGRect)?) -> Void) {
        Coordinator.shared.present(initial: initial, confirmTitle: confirmTitle, completion: completion)
    }
}

/// The box's arithmetic, in points from the screen's top-left. The video's size is in pixels and must
/// be even, so sizes are set in whole even pixels.
struct AreaBox: Equatable {
    var rect: CGRect
    let screen: CGSize
    /// Pixels per point.
    let scale: CGFloat

    static let minPixels = 64

    enum Handle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
        /// Which edges it moves: -1 the left/top one, 1 the right/bottom one.
        var x: CGFloat { switch self { case .topLeft, .left, .bottomLeft: return -1; case .topRight, .right, .bottomRight: return 1; default: return 0 } }
        var y: CGFloat { switch self { case .topLeft, .top, .topRight: return -1; case .bottomLeft, .bottom, .bottomRight: return 1; default: return 0 } }
        func point(on r: CGRect) -> CGPoint { CGPoint(x: r.midX + x * r.width / 2, y: r.midY + y * r.height / 2) }
    }

    var pixelWidth: Int { Int((rect.width * scale).rounded()) }
    var pixelHeight: Int { Int((rect.height * scale).rounded()) }
    static func maxPixels(_ points: CGFloat, _ scale: CGFloat) -> Int { Int(points * scale) / 2 * 2 }
    var maxWidth: Int { Self.maxPixels(screen.width, scale) }
    var maxHeight: Int { Self.maxPixels(screen.height, scale) }

    /// Rounded up to an even number, within what fits the screen.
    private static func even(_ n: Int, max: Int) -> Int { min(Swift.max(n + n % 2, minPixels), max) }

    func fits(width: Int, height: Int) -> Bool { width <= maxWidth && height <= maxHeight }

    /// Sets the size around the box's centre, moved back inside the screen where needed. With `ratio`
    /// (width / height) the other side follows, and both shrink together to fit.
    mutating func setPixels(width: Int? = nil, height: Int? = nil, ratio: CGFloat? = nil) {
        var w = CGFloat(width ?? pixelWidth), h = CGFloat(height ?? pixelHeight)
        if let ratio, ratio > 0 {
            if width != nil { h = w / ratio } else { w = h * ratio }
            let down = min(1, CGFloat(maxWidth) / w, CGFloat(maxHeight) / h)
            let up = max(1, CGFloat(Self.minPixels) / min(w, h))
            let k = down < 1 ? down : up
            w *= k; h *= k
        }
        let size = CGSize(width: CGFloat(Self.even(Int(w.rounded()), max: maxWidth)) / scale,
                          height: CGFloat(Self.even(Int(h.rounded()), max: maxHeight)) / scale)
        rect = CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
        settle()
    }

    mutating func move(dx: CGFloat, dy: CGFloat) {
        rect.origin.x += dx; rect.origin.y += dy
        settle()
    }

    /// Whole points, inside the screen, size unchanged.
    private mutating func settle() {
        rect.origin.x = min(max(0, rect.minX.rounded()), max(0, (screen.width - rect.width).rounded(.down)))
        rect.origin.y = min(max(0, rect.minY.rounded()), max(0, (screen.height - rect.height).rounded(.down)))
    }

    /// The box after dragging `handle` of `start` to `point`; the opposite edge or corner stays put.
    static func resized(_ start: AreaBox, handle: Handle, to point: CGPoint, ratio: CGFloat?) -> AreaBox {
        var box = start
        let r = start.rect
        let anchor = CGPoint(x: handle.x < 0 ? r.maxX : r.minX, y: handle.y < 0 ? r.maxY : r.minY)
        let roomX = handle.x < 0 ? anchor.x : start.screen.width - anchor.x
        let roomY = handle.y < 0 ? anchor.y : start.screen.height - anchor.y
        var w = handle.x == 0 ? r.width : handle.x * (point.x - anchor.x)
        var h = handle.y == 0 ? r.height : handle.y * (point.y - anchor.y)
        if let ratio, ratio > 0 {
            if handle.x == 0 { w = h * ratio } else if handle.y == 0 { h = w / ratio } else if w / ratio > h { h = w / ratio } else { w = h * ratio }
            let least = CGFloat(minPixels) / start.scale
            let up = max(1, least / max(0.001, min(w, h)))
            if min(w, h) <= 0 { w = ratio >= 1 ? least * ratio : least; h = w / ratio } else { w *= up; h *= up }
            let k = min(1, roomX / w, roomY / h)
            w *= k; h *= k
        }
        func side(_ points: CGFloat, _ room: CGFloat) -> CGFloat {
            CGFloat(even(Int((points * start.scale).rounded()), max: maxPixels(room, start.scale))) / start.scale
        }
        w = side(w, roomX); h = side(h, roomY)
        box.rect = CGRect(x: handle.x < 0 ? anchor.x - w : anchor.x, y: handle.y < 0 ? anchor.y - h : anchor.y, width: w, height: h)
        return box
    }

    /// A new box dragged from `a` to `b`.
    static func drawn(from a: CGPoint, to b: CGPoint, screen: CGSize, scale: CGFloat, ratio: CGFloat?) -> AreaBox {
        let least = CGFloat(minPixels) / scale
        // Starting right at the edge leaves room for the smallest box.
        let right = b.x >= a.x, down = b.y >= a.y
        let ax = (right ? min(a.x, screen.width - least) : max(a.x, least)).rounded()
        let ay = (down ? min(a.y, screen.height - least) : max(a.y, least)).rounded()
        let start = AreaBox(rect: CGRect(x: right ? ax : ax - least, y: down ? ay : ay - least, width: least, height: least), screen: screen, scale: scale)
        let handle: Handle = right ? (down ? .bottomRight : .topRight) : (down ? .bottomLeft : .topLeft)
        return resized(start, handle: handle, to: b, ratio: ratio)
    }
}

/// What the overlay windows and the size panel share.
@MainActor
final class AreaPickerModel: ObservableObject {
    @Published var box: AreaBox?
    /// The overlay the box is on.
    @Published var screenIndex = 0
    /// Width / height kept while resizing and typing.
    @Published var ratio: CGFloat?
    let confirmTitle: String
    var onDone: (Bool) -> Void = { _ in }

    init(confirmTitle: String) { self.confirmTitle = confirmTitle }

    func set(width: Int? = nil, height: Int? = nil, on fallback: AreaBox) {
        var next = box ?? fallback
        next.setPixels(width: width, height: height, ratio: width != nil && height != nil ? nil : ratio)
        box = next
        if width != nil, height != nil, ratio != nil { ratio = next.rect.width / next.rect.height }
    }
}

@MainActor
private final class Coordinator {
    static let shared = Coordinator()

    private var windows: [OverlayWindow] = []
    private var completion: ((SCDisplay, CGRect)?) -> Void = { _ in }
    private var displays: [SCDisplay] = []
    private var model: AreaPickerModel?

    func present(initial: (displayID: CGDirectDisplayID, rect: CGRect)?, confirmTitle: String, completion: @escaping ((SCDisplay, CGRect)?) -> Void) {
        // Asked again while open (menu, shortcut): the first request is dropped.
        close()
        self.completion = completion
        let model = AreaPickerModel(confirmTitle: confirmTitle)
        self.model = model
        Task {
            let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard self.model === model else { return }
            self.displays = content?.displays ?? []
            self.showOverlays(model: model, initial: initial)
        }
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private func showOverlays(model: AreaPickerModel, initial: (displayID: CGDirectDisplayID, rect: CGRect)?) {
        let screens = NSScreen.screens
        model.screenIndex = screens.firstIndex { $0 == NSScreen.main } ?? 0
        if let initial, let i = screens.firstIndex(where: { Self.displayID(of: $0) == initial.displayID }) {
            var box = AreaBox(rect: initial.rect, screen: screens[i].frame.size, scale: screens[i].backingScaleFactor)
            // The same box again, or one that fits if the screen's size changed.
            box.setPixels(width: box.pixelWidth, height: box.pixelHeight)
            model.screenIndex = i
            model.box = box
        }
        model.onDone = { [weak self] confirmed in self?.finish(confirmed: confirmed, screens: screens) }

        for (i, screen) in screens.enumerated() {
            let window = OverlayWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            window.hasShadow = false
            window.acceptsMouseMovedEvents = true
            window.contentView = AreaPickerView(frame: NSRect(origin: .zero, size: screen.frame.size), index: i, scale: screen.backingScaleFactor, model: model)
            window.orderFront(nil)
            windows.append(window)
        }
        NSApp.activate(ignoringOtherApps: true)
        if windows.indices.contains(model.screenIndex) {
            let window = windows[model.screenIndex]
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(window.contentView)
        }
    }

    private func close() {
        let closing = windows
        windows = []
        closing.forEach { $0.orderOut(nil) }
        model = nil
    }

    private func finish(confirmed: Bool, screens: [NSScreen]) {
        guard let model else { return }
        let box = model.box, index = model.screenIndex
        close()
        guard confirmed, let box, screens.indices.contains(index), let id = Self.displayID(of: screens[index]),
              let display = displays.first(where: { $0.displayID == id }) else {
            completion(nil)
            return
        }
        completion((display, box.rect))
    }
}

/// Borderless windows refuse the keyboard by default; the size fields and arrow keys need it.
private final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    /// Keys that no field took (also after Return has left one).
    override func keyDown(with event: NSEvent) {
        if (contentView as? AreaPickerView)?.handleKey(event) != true { super.keyDown(with: event) }
    }
}

final class AreaPickerView: NSView {
    private let index: Int
    private let scale: CGFloat
    private let model: AreaPickerModel
    private var panel: NSHostingView<AreaSizePanel>!
    private var observer: AnyCancellable?

    private enum Drag { case draw(CGPoint), move(CGPoint, AreaBox), resize(AreaBox.Handle, AreaBox) }
    private var drag: Drag?

    init(frame: NSRect, index: Int, scale: CGFloat, model: AreaPickerModel) {
        self.index = index
        self.scale = scale
        self.model = model
        super.init(frame: frame)
        let least = CGFloat(AreaBox.minPixels) / scale
        let blank = AreaBox(rect: CGRect(x: frame.width / 2 - least / 2, y: frame.height / 2 - least / 2, width: least, height: least), screen: frame.size, scale: scale)
        panel = NSHostingView(rootView: AreaSizePanel(model: model, blank: blank))
        addSubview(panel)
        // Runs before the new values are set, so look again right after.
        observer = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        }
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var box: AreaBox? { model.screenIndex == index ? model.box : nil }

    func refresh() {
        needsDisplay = true
        panel.isHidden = model.screenIndex != index || drag != nil
        let size = panel.fittingSize
        panel.frame = CGRect(origin: panelOrigin(size), size: size)
    }

    /// Below the box, else above it, else inside at its bottom.
    private func panelOrigin(_ size: CGSize) -> CGPoint {
        guard let r = box?.rect else { return CGPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2) }
        let gap: CGFloat = 14
        let x = min(max(gap, r.midX - size.width / 2), bounds.width - size.width - gap)
        var y = r.maxY + gap
        if y + size.height > bounds.height - gap { y = r.minY - gap - size.height }
        // The menu bar's height is kept free.
        if y < 40 { y = min(r.maxY, bounds.height) - gap - size.height }
        return CGPoint(x: x, y: y)
    }

    private func handle(at p: CGPoint) -> AreaBox.Handle? {
        guard let r = box?.rect else { return nil }
        // Corners first: on a small box they overlap the sides.
        let order = AreaBox.Handle.allCases.sorted { abs($0.x) + abs($0.y) > abs($1.x) + abs($1.y) }
        if let hit = order.first(where: { let c = $0.point(on: r); return hypot(c.x - p.x, c.y - p.y) < 10 }) { return hit }
        // Anywhere along an edge works too.
        guard r.insetBy(dx: -5, dy: -5).contains(p), !r.insetBy(dx: 5, dy: 5).contains(p) else { return nil }
        if abs(p.x - r.minX) <= 5 { return .left }
        if abs(p.x - r.maxX) <= 5 { return .right }
        return abs(p.y - r.minY) <= 5 ? .top : .bottom
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        if let box, let h = handle(at: p) {
            drag = .resize(h, box)
        } else if let box, box.rect.contains(p) {
            if event.clickCount == 2 { model.onDone(true); return }
            drag = .move(p, box)
        } else {
            drag = .draw(p)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch drag {
        case .draw(let from):
            // A click that slips a little doesn't replace the box.
            guard hypot(p.x - from.x, p.y - from.y) > 4 else { return }
            model.screenIndex = index
            model.box = AreaBox.drawn(from: from, to: p, screen: bounds.size, scale: scale, ratio: model.ratio)
        case .move(let from, let start):
            var next = start
            next.move(dx: p.x - from.x, dy: p.y - from.y)
            model.box = next
        case .resize(let h, let start):
            model.box = AreaBox.resized(start, handle: h, to: p, ratio: model.ratio)
        case nil: break
        }
    }

    override func mouseUp(with event: NSEvent) {
        drag = nil
        refresh()
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if !panel.isHidden, panel.frame.contains(p) { NSCursor.arrow.set(); return }
        if let h = handle(at: p) {
            if h.y == 0 { NSCursor.resizeLeftRight.set() } else if h.x == 0 { NSCursor.resizeUpDown.set() } else { NSCursor.crosshair.set() }
        } else if box?.rect.contains(p) == true {
            NSCursor.openHand.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    override func keyDown(with event: NSEvent) {
        if !handleKey(event) { super.keyDown(with: event) }
    }

    func handleKey(_ event: NSEvent) -> Bool {
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        switch event.keyCode {
        case 53: model.onDone(false)
        case 36, 76: if model.box != nil { model.onDone(true) }
        case 123: model.box?.move(dx: -step, dy: 0)
        case 124: model.box?.move(dx: step, dy: 0)
        case 125: model.box?.move(dx: 0, dy: step)
        case 126: model.box?.move(dx: 0, dy: -step)
        default: return false
        }
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.4).setFill()
        bounds.fill()
        guard let r = box?.rect else { return }
        // Almost clear, not clear: macOS passes clicks through fully clear parts of a window.
        NSColor.black.withAlphaComponent(0.005).setFill()
        r.fill(using: .copy)
        NSColor.white.setStroke()
        let border = NSBezierPath(rect: r.insetBy(dx: -0.75, dy: -0.75))
        border.lineWidth = 1.5
        border.stroke()
        for h in AreaBox.Handle.allCases {
            let c = h.point(on: r)
            let dot = NSBezierPath(ovalIn: CGRect(x: c.x - 4.5, y: c.y - 4.5, width: 9, height: 9))
            NSColor.white.setFill()
            dot.fill()
            NSColor.black.withAlphaComponent(0.35).setStroke()
            dot.lineWidth = 1
            dot.stroke()
        }
    }
}

/// The exact size in pixels, common sizes and the buttons, next to the box.
struct AreaSizePanel: View {
    @ObservedObject var model: AreaPickerModel
    /// A small box in the middle of this screen, for a size chosen before anything was dragged.
    let blank: AreaBox

    private static let sizes = [(1920, 1080), (1280, 720), (1080, 1080), (1080, 1920)]

    var body: some View {
        let box = model.box
        VStack(spacing: 10) {
            if box == nil { Text("Drag to select an area, or choose a size").font(.callout) }
            HStack(spacing: 6) {
                if let box {
                    CropPixelField(label: "Width", value: box.pixelWidth) { model.set(width: $0, on: blank) }
                    Text("×").foregroundStyle(.secondary)
                    CropPixelField(label: "Height", value: box.pixelHeight) { model.set(height: $0, on: blank) }
                    Text("px").foregroundStyle(.secondary)
                    Button { model.ratio = model.ratio == nil ? box.rect.width / box.rect.height : nil } label: {
                        symbolImage(model.ratio == nil ? "lock.open" : "lock.fill")
                            .foregroundStyle(model.ratio == nil ? Color.primary : Theme.accent)
                    }
                    .buttonStyle(.borderless)
                    .help(model.ratio == nil ? "Keep these proportions" : "Proportions are kept; click to change them freely")
                    .accessibilityLabel("Keep proportions")
                    Divider().frame(height: 16).padding(.horizontal, 2)
                }
                ForEach(Self.sizes.indices, id: \.self) { i in
                    let (w, h) = Self.sizes[i]
                    Button("\(String(w))×\(String(h))") { model.set(width: w, height: h, on: blank) }
                        .disabled(!blank.fits(width: w, height: h))
                        .help(blank.fits(width: w, height: h) ? "Set this size" : "Larger than this screen")
                }
            }
            .controlSize(.small)
            HStack(spacing: 8) {
                Button("Cancel") { model.onDone(false) }
                    .help("Esc")
                if box != nil {
                    Button(model.confirmTitle) { model.onDone(true) }
                        .prominentButton()
                        .help("Return, or double-click the area")
                }
            }
        }
        .fixedSize()
        .padding(12)
        .panelBackground()
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.12)))
        .appStyle()
    }
}
