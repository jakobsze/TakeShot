import AppKit
import AVFoundation
import CoreImage
import SwiftUI
import Carbon

/// The non-mouse steps of the TAKESHOT_TEST_WINDOW_DRAG dev hook: typing, waiting, seeking, and
/// a report of what the main preview shows.
@MainActor
enum EditorTestSteps {
    static func run(_ step: String, window main: NSWindow, model: EditorModel) async -> Bool {
        // An open sheet takes the clicks and keys; points are from its own top-left then.
        let window = main.attachedSheet ?? main
        if window !== main { acceptFirstClicks(in: window) }
        if let t = value(step, "wait:") {
            try? await Task.sleep(nanoseconds: UInt64((Double(t) ?? 0) * 1_000_000_000))
            return true
        }
        if let t = value(step, "seek:") {
            model.seek(to: Double(t) ?? 0)
            return true
        }
        // "click:x,y": like a real click, through the event queue (the app's own monitors see it).
        if let at = value(step, "click:")?.split(separator: ",").compactMap({ Double($0) }), at.count == 2 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: at[0], y: window.frame.height - at[1]), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { NSApp.postEvent(e, atStart: false) }
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
            return true
        }
        // "double:x,y": a double-click there.
        if let at = value(step, "double:")?.split(separator: ",").compactMap({ Double($0) }), at.count == 2 {
            for (type, count) in [(NSEvent.EventType.leftMouseDown, 1), (.leftMouseUp, 1), (.leftMouseDown, 2), (.leftMouseUp, 2)] {
                if let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: at[0], y: window.frame.height - at[1]), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1) { window.sendEvent(e) }
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
            return true
        }
        if step == "shortcuts" { await shortcutRows(); return true }
        if step == "play" { model.togglePlay(); return true }
        if step == "undo" { model.undo(); return true }
        // The first zoom; "auto" follows the cursor, "manual" has a fixed target.
        if step == "zoom" { if let z = model.project.zoomRanges.first { model.selection = .zoom(z.id) }; return true }
        guard var rest = value(step, "keys:") else { return false }
        while !rest.isEmpty {
            var chars = String(rest.removeFirst()), code: UInt16 = 0
            if chars == "<", let end = rest.firstIndex(of: ">") {
                let name = String(rest[..<end])
                rest = String(rest[rest.index(after: end)...])
                switch name {
                case "all": (window.firstResponder as? NSText)?.selectAll(nil); continue
                case "return": chars = "\r"; code = 36
                case "tab": chars = "\t"; code = 48
                case "esc": chars = "\u{1B}"; code = 53
                case "up": chars = "\u{F700}"; code = 126
                case "down": chars = "\u{F701}"; code = 125
                default: continue
                }
            }
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: chars,
                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                // Through the queue, so the app's own key monitors see it too.
                NSApp.postEvent(e, atStart: false)
            }
            try? await Task.sleep(nanoseconds: 60_000_000)
        }
        return true
    }

    /// The window may stay in the background, where views ignore the first click: accept it here.
    static func acceptFirstClicks(in window: NSWindow) {
        let yes: @convention(block) (AnyObject, NSEvent?) -> Bool = { _, _ in true }
        guard let m = class_getInstanceMethod(NSView.self, #selector(NSView.acceptsFirstMouse(for:))) else { return }
        var views: [NSView] = [window.contentView?.superview ?? window.contentView].compactMap { $0 }
        while let v = views.popLast() {
            class_replaceMethod(type(of: v), #selector(NSView.acceptsFirstMouse(for:)), imp_implementationWithBlock(yes), method_getTypeEncoding(m))
            views += v.subviews
        }
    }

    /// Settings → Shortcuts with a throwaway store, in a window off the screen: sets, refuses, clears.
    private static func shortcutRows() async {
        let suite = "takeshot-shortcut-ui-test"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ShortcutStore(defaults: defaults)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 540, height: 560), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ShortcutsSettingsTab(store: store).appStyle().frame(width: 540))
        window.orderFront(nil)
        func press(_ code: Int, _ chars: String, _ flags: NSEvent.ModifierFlags = []) async {
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                        context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: UInt16(code)) { NSApp.postEvent(e, atStart: false) }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        func shot(_ name: String) {
            guard let folder = ProcessInfo.processInfo.environment["TAKESHOT_TEST_PREVIEW_FRAMES"], let view = window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("shortcuts-\(name).png"))
        }
        func log(_ what: String) { NSLog("STEPTEST: shortcuts \(what): \(ShortcutAction.allCases.map { store.combo($0)?.display ?? "none" }.joined(separator: " ")) recording=\(store.recording?.rawValue ?? "-")") }
        func start(_ action: ShortcutAction) async { store.recording = action; try? await Task.sleep(nanoseconds: 400_000_000) }
        await start(.split); shot("recording"); await press(kVK_ANSI_K, "k", [.command, .control]); log("split to ⌃⌘K")
        await start(.export); await press(kVK_ANSI_K, "k", [.command, .control]); log("export to the same (refused, still waiting)"); shot("refused")
        await press(kVK_Escape, "\u{1B}"); log("Esc")
        await start(.togglePause); await press(kVK_Delete, "\u{7F}"); log("pause cleared"); shot("changed")
        window.close()
    }

    private static func value(_ step: String, _ prefix: String) -> String? {
        step.hasPrefix(prefix) ? String(step.dropFirst(prefix.count)) : nil
    }

    private static var output: (item: AVPlayerItem, video: AVPlayerItemVideoOutput)?

    static func report(_ index: Int, step: String, model: EditorModel) async {
        let field = (NSApp.windows.compactMap { $0.firstResponder as? NSText }.first)?.string
        let c = model.project.style.cropRect, d = model.box.state.project.style.cropRect
        let drawn = model.box.state.viewport.state(at: model.sourceTimeAtPlayhead).scale
        func f(_ r: CGRect) -> String { String(format: "%.3f,%.3f,%.3f,%.3f", r.minX, r.minY, r.width, r.height) }
        NSLog("STEPTEST: \(index) [\(step)] zooms=\(model.project.zoomRanges.map(\.scale)) drawnScale=\(String(format: "%.3f", drawn)) playhead=\(String(format: "%.2f", model.playhead)) crop=\(f(c)) drawnCrop=\(f(d)) canvas=\(model.previewCanvas) renderSize=\(model.player.currentItem?.videoComposition?.renderSize ?? .zero) undo=\(model.canUndo) name=\(model.project.name) field=\(field ?? "-")")
        guard let folder = ProcessInfo.processInfo.environment["TAKESHOT_TEST_PREVIEW_FRAMES"], let item = model.player.currentItem else { return }
        if output?.item !== item {
            let video = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            item.add(video)
            output = (item, video)
        }
        // The player only hands a paused frame to a new output after a redraw; wait for it, never force one:
        // a preview that doesn't redraw by itself is what this is meant to catch.
        for _ in 0..<20 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if let buffer = output?.video.copyPixelBuffer(forItemTime: item.currentTime(), itemTimeForDisplay: nil) {
                let image = CIImage(cvPixelBuffer: buffer)
                let url = URL(fileURLWithPath: folder).appendingPathComponent(String(format: "%02d.png", index))
                try? CIContext().writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
                return
            }
        }
        NSLog("STEPTEST: \(index) no new preview frame")
    }
}
