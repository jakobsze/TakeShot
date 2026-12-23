import AppKit
import SwiftUI
import Carbon

/// Headless checks, run by hand during development; they show nothing on screen, then quit:
/// TAKESHOT_TEST_AREA_BOX=<folder> checks the area picker's arithmetic and saves pictures of it;
/// TAKESHOT_TEST_SHORTCUTS=1 checks the shortcut rules on a throwaway settings store.
@MainActor
enum AreaAndShortcutTests {
    private static var failures = 0
    private static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if !ok { failures += 1 }
        NSLog("SELFTEST: \(ok ? "ok" : "FAIL") \(name) \(detail)")
    }

    static func runIfRequested() -> Bool {
        let env = ProcessInfo.processInfo.environment
        if let folder = env["TAKESHOT_TEST_AREA_BOX"] { area(folder); exit(failures == 0 ? 0 : 2) }
        if env["TAKESHOT_TEST_SHORTCUTS"] == "1" { shortcuts(); exit(failures == 0 ? 0 : 2) }
        return false
    }

    private static func area(_ folder: String) {
        for (screen, scale) in [(CGSize(width: 1512, height: 982), CGFloat(2)), (CGSize(width: 1920, height: 1080), 1), (CGSize(width: 1470, height: 956), 2)] {
            let base = AreaBox(rect: CGRect(x: 100, y: 100, width: 400, height: 300), screen: screen, scale: scale)
            func valid(_ b: AreaBox) -> Bool {
                b.pixelWidth % 2 == 0 && b.pixelHeight % 2 == 0 && b.pixelWidth >= AreaBox.minPixels && b.pixelHeight >= AreaBox.minPixels
                    && b.rect.minX >= 0 && b.rect.minY >= 0 && b.rect.maxX <= screen.width && b.rect.maxY <= screen.height
                    && abs(b.rect.width * scale - CGFloat(b.pixelWidth)) < 0.001
            }
            let tag = "@\(Int(screen.width))x\(Int(scale))"
            var b = base
            b.setPixels(width: 1281, height: 721); check("odd size rounds up \(tag)", b.pixelWidth == 1282 && b.pixelHeight == 722 && valid(b), "\(b.pixelWidth)x\(b.pixelHeight)")
            b.setPixels(width: 1920, height: 1080); check("1920x1080 \(tag)", b.pixelWidth == 1920 && b.pixelHeight == 1080 && valid(b), "\(b.rect)")
            b.setPixels(width: 9999, height: 9999); check("too large is limited \(tag)", valid(b), "\(b.pixelWidth)x\(b.pixelHeight)")
            b.setPixels(width: 1, height: 1); check("too small is limited \(tag)", valid(b), "\(b.pixelWidth)x\(b.pixelHeight)")
            b = base; b.setPixels(width: 1600, ratio: 16 / 9); check("typed width keeps 16:9 \(tag)", b.pixelHeight == 900 && valid(b), "\(b.pixelWidth)x\(b.pixelHeight)")
            b = base; b.setPixels(width: 99999, ratio: 1); check("ratio shrinks to fit \(tag)", b.pixelWidth == b.pixelHeight && valid(b), "\(b.pixelWidth)x\(b.pixelHeight)")
            b = base; b.move(dx: -500, dy: 5000); check("move stays on screen, same size \(tag)", valid(b) && b.rect.size == base.rect.size, "\(b.rect)")
            // Every handle and drawing direction, to many places on and off the screen.
            var bad: [String] = []
            for ratio in [nil, 16 / 9, 9 / 16, 1] as [CGFloat?] {
                for x in stride(from: -50, through: screen.width + 50, by: 61.3) {
                    for y in stride(from: -50, through: screen.height + 50, by: 47.7) {
                        for h in AreaBox.Handle.allCases {
                            let r = AreaBox.resized(base, handle: h, to: CGPoint(x: x, y: y), ratio: ratio)
                            let fixedX = h.x < 0 ? abs(r.rect.maxX - base.rect.maxX) < 0.01 : abs(r.rect.minX - base.rect.minX) < 0.01
                            let fixedY = h.y < 0 ? abs(r.rect.maxY - base.rect.maxY) < 0.01 : abs(r.rect.minY - base.rect.minY) < 0.01
                            let shape = ratio.map { abs(r.rect.width - r.rect.height * $0) <= 2 * max(1, $0) } ?? true
                            if !valid(r) || !fixedX || !fixedY || !shape { bad.append("\(h) \(x),\(y) \(ratio ?? 0) \(r.rect)") }
                        }
                        for from in [CGPoint(x: 0, y: 0), CGPoint(x: screen.width, y: screen.height), CGPoint(x: 700, y: 400)] {
                            let r = AreaBox.drawn(from: from, to: CGPoint(x: x, y: y), screen: screen, scale: scale, ratio: ratio)
                            if !valid(r) { bad.append("drawn \(from) \(x),\(y) \(ratio ?? 0) \(r.rect)") }
                        }
                    }
                }
            }
            check("handles and drawing \(tag)", bad.isEmpty, "\(bad.count) bad \(bad.prefix(3))")
        }
        events()
        // Pictures of the picker, drawn off screen.
        let size = CGSize(width: 1512, height: 982)
        for (name, rect) in [("none", nil), ("below", CGRect(x: 300, y: 200, width: 640, height: 360)), ("above", CGRect(x: 300, y: 420, width: 960, height: 540)),
                             ("inside", CGRect(x: 40, y: 30, width: 1430, height: 930)), ("corner", CGRect(x: 0, y: 40, width: 60, height: 50))] as [(String, CGRect?)] {
            let model = AreaPickerModel(confirmTitle: "Record This Area")
            model.box = rect.map { AreaBox(rect: $0, screen: size, scale: 2) }
            if name == "above" { model.ratio = 16 / 9 }
            let view = AreaPickerView(frame: CGRect(origin: .zero, size: size), index: 0, scale: 2, model: model)
            let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.backgroundColor = NSColor(calibratedRed: 0.3, green: 0.5, blue: 0.7, alpha: 1)
            window.contentView = view
            for _ in 0..<5 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)); view.refresh() }
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("area-\(name).png"))
        }
    }

    /// Drags, double-clicks and keys, sent straight to the picker's view (no window on screen).
    private static func events() {
        let size = CGSize(width: 1512, height: 982)
        let model = AreaPickerModel(confirmTitle: "Use This Area")
        var done: [Bool] = []
        model.onDone = { done.append($0) }
        let view = AreaPickerView(frame: CGRect(origin: .zero, size: size), index: 0, scale: 2, model: model)
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, clicks: Int = 1) {
            let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: size.height - y), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
            switch type { case .leftMouseDown: view.mouseDown(with: e); case .leftMouseDragged: view.mouseDragged(with: e); default: view.mouseUp(with: e) }
        }
        func drag(_ a: (CGFloat, CGFloat), _ b: (CGFloat, CGFloat)) { mouse(.leftMouseDown, a.0, a.1); mouse(.leftMouseDragged, b.0, b.1); mouse(.leftMouseUp, b.0, b.1) }
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
            _ = view.handleKey(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: code)!)
        }
        func at(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> Bool { model.box?.rect == CGRect(x: x, y: y, width: w, height: h) }
        key(36); check("Return without a box does nothing", done.isEmpty)
        drag((200, 150), (600, 450)); check("draw", at(200, 150, 400, 300), "\(String(describing: model.box?.rect))")
        drag((400, 300), (450, 280)); check("move", at(250, 130, 400, 300), "\(String(describing: model.box?.rect))")
        drag((650, 430), (750, 500)); check("resize by the corner", at(250, 130, 500, 370), "\(String(describing: model.box?.rect))")
        drag((250, 200), (200, 210)); check("resize by the left edge", at(200, 130, 550, 370), "\(String(describing: model.box?.rect))")
        mouse(.leftMouseDown, 1200, 900); mouse(.leftMouseUp, 1200, 900); check("a click elsewhere keeps the box", at(200, 130, 550, 370))
        key(124); key(125, .shift); check("arrow keys", at(201, 140, 550, 370), "\(String(describing: model.box?.rect))")
        mouse(.leftMouseDown, 300, 300, clicks: 2); check("double-click confirms", done == [true])
        key(36); key(53); check("Return confirms, Esc cancels", done == [true, true, false])
    }

    private static func shortcuts() {
        let suite = "takeshot-shortcut-test"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ShortcutStore(defaults: defaults)
        func c(_ code: Int, _ key: String, _ m: NSEvent.ModifierFlags) -> KeyCombo { KeyCombo(keyCode: UInt16(code), modifiers: m, key: key) }
        check("defaults", ShortcutAction.allCases.map { store.combo($0)?.display ?? "-" } == ["⌥⇧⌘R", "⌥⇧⌘P", "⌥⇧⌘X", "⌘B", "⌥Z", "⌘E"], ShortcutAction.allCases.map { store.combo($0)?.display ?? "-" }.joined(separator: " "))
        check("defaults have no conflicts", ShortcutAction.allCases.allSatisfy { store.problem(with: $0.defaultCombo, for: $0) == nil })
        let new = c(kVK_ANSI_K, "k", [.control, .command])
        check("set", store.set(.split, to: new) == nil && store.combo(.split) == new, store.hint(.split))
        check("taken by another action", store.set(.export, to: new) != nil && store.combo(.export)?.display == "⌘E", store.set(.export, to: new) ?? "")
        check("letter alone refused", store.set(.split, to: c(kVK_ANSI_K, "k", [])) != nil)
        check("shift + letter refused", store.set(.split, to: c(kVK_ANSI_K, "k", .shift)) != nil)
        check("F-key alone allowed", store.set(.addZoom, to: c(kVK_F6, "\u{F709}", [])) == nil, store.hint(.addZoom))
        check("⌘C refused", store.set(.split, to: c(kVK_ANSI_C, "c", .command)) != nil)
        check("macOS screenshot keys refused", store.set(.split, to: c(kVK_ANSI_4, "4", [.shift, .command])) != nil, store.set(.split, to: c(kVK_ANSI_4, "4", [.shift, .command])) ?? "not enabled in System Settings?")
        check("clear", store.set(.togglePause, to: nil) == nil && store.combo(.togglePause) == nil && store.hint(.togglePause).isEmpty)
        let again = ShortcutStore(defaults: defaults)
        check("saved and read back", again.combo(.split) == new && again.combo(.togglePause) == nil && again.combo(.addZoom)?.keyCode == UInt16(kVK_F6) && !again.isChanged(.export))
        store.set(.export, to: c(kVK_ANSI_B, "b", .command))
        check("reset refused when taken", store.reset(.split) != nil && store.combo(.split) == new, store.reset(.split) ?? "")
        store.resetAll()
        check("reset all", store.changes.isEmpty && store.combo(.split)?.display == "⌘B" && defaults.data(forKey: "keyboardShortcuts") == nil)
        check("menu shortcut", store.combo(.split)?.swiftUI == KeyboardShortcut("b", modifiers: .command))
        check("carbon modifiers", store.combo(.toggleRecording)?.carbonModifiers == UInt32(cmdKey | optionKey | shiftKey))
    }
}
