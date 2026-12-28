import Foundation
import AppKit
import AVFoundation
import CoreImage

/// Headless self-test, used during development: `TAKESHOT_RENDER_TEST=<project
/// folder>` renders a handful of composited frames to PNGs, runs a full
/// export (plus a GIF when TAKESHOT_RENDER_TEST_GIF=1) and quits.
@MainActor
enum DebugHooks {
    static func runIfRequested() -> Bool {
        if AreaAndShortcutTests.runIfRequested() { return true }
        // TAKESHOT_TEST_ICONS=<png>: every Tabler icon in the map, 48 pt, white on dark, in one sheet;
        // logs ICONTEST: lines (any icon that fails to load) and quits.
        if let out = ProcessInfo.processInfo.environment["TAKESHOT_TEST_ICONS"] {
            let names = TablerIcons.mappedSymbols
            let cols = 10, cell: CGFloat = 64, rows = (names.count + cols - 1) / cols
            let sheet = NSImage(size: NSSize(width: CGFloat(cols) * cell, height: CGFloat(rows) * cell))
            var failed: [String] = []
            sheet.lockFocus()
            NSColor(white: 0.1, alpha: 1).setFill(); NSRect(origin: .zero, size: sheet.size).fill()
            for (i, name) in names.enumerated() {
                guard let icon = TablerIcons.image(for: name, size: 48) else { failed.append(name); continue }
                let r = NSRect(x: CGFloat(i % cols) * cell + 8, y: sheet.size.height - CGFloat(i / cols + 1) * cell + 8, width: 48, height: 48)
                let white = NSImage(size: icon.size, flipped: false) { rect in
                    icon.draw(in: rect); NSColor.white.set(); rect.fill(using: .sourceAtop); return true
                }
                white.draw(in: r)
            }
            sheet.unlockFocus()
            if let tiff = sheet.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: out))
            }
            NSLog("ICONTEST: \(names.count) icons, failed: \(failed)")
            NSLog("ICONTEST: order \(names.joined(separator: ","))")
            exit(failed.isEmpty ? 0 : 2)
        }
        // TAKESHOT_TEST_KEYSTROKES=1: type "Website redesign" with a typo fixed by ⌫, log the
        // typed-text label and the badges, and quit.
        if ProcessInfo.processInfo.environment["TAKESHOT_TEST_KEYSTROKES"] == "1" {
            var events: [InputEvent] = []
            var t = 1.0
            func key(_ c: String, _ code: Int, _ mods: UInt64 = 0) {
                events.append(InputEvent(t: t, x: 0, y: 0, kind: .keyDown, chars: c, keyCode: code, modifiers: mods)); t += 0.15
            }
            for c in "Website" { key(String(c), 0) }
            key(" ", 49)
            for c in "redx" { key(String(c), 0) }
            key("\u{7F}", 51)
            for c in "esign" { key(String(c), 0) }
            t += 3
            key(" ", 49)              // lone Space: a badge
            t += 3
            key("\u{7F}", 51, 0x100000) // ⌘⌫: a shortcut badge
            let track = KeystrokeTrack(events: events, offset: 0)
            NSLog("KEYTEST: typed=\"\(track.label(at: 1 + 0.15 * 18, includeTyping: true)?.text ?? "nil")\"")
            NSLog("KEYTEST: lone space=\"\(track.label(at: t - 3.1, includeTyping: true)?.text ?? "nil")\"")
            NSLog("KEYTEST: cmd-delete=\"\(track.label(at: t - 0.1, includeTyping: true)?.text ?? "nil")\"")
            exit(0)
        }
        // TAKESHOT_TEST_SETUP=1: check that the last camera/microphone is picked again (by ID, by
        // name, when it reconnects, not over a choice made meanwhile, "none" remembered, and
        // restored only once). Uses the real devices without turning the camera on; the saved
        // keys are put back afterwards. Logs SETUPTEST lines and quits.
        if ProcessInfo.processInfo.environment["TAKESHOT_TEST_SETUP"] == "1" {
            let d = UserDefaults.standard
            let keys = ["lastCameraID", "lastCameraName", "lastMicrophoneID", "lastMicrophoneName"]
            let backup = keys.map { d.object(forKey: $0) }
            // exit() skips `defer`, so put the keys back explicitly before each exit.
            func restoreKeys() { for (k, v) in zip(keys, backup) { d.set(v, forKey: k) }; d.synchronize() }
            let cams = WebcamCaptureEngine.availableCameras(), mics = WebcamCaptureEngine.availableMicrophones()
            guard cams.count >= 2, let mic = mics.first else {
                NSLog("SETUPTEST: needs 2 cameras and a microphone (found \(cams.count), \(mics.count))"); restoreKeys(); exit(2)
            }
            let a = cams[0], b = cams[1]
            var failed = 0
            func check(_ name: String, _ got: String?, _ want: String?) {
                let ok = got == want
                if !ok { failed += 1 }
                let label = { (id: String?) in id.map { id in (cams + mics).first { $0.uniqueID == id }?.localizedName ?? id } ?? "none" }
                NSLog("SETUPTEST: \(ok ? "PASS" : "FAIL") \(name): got \(label(got)), want \(label(want))")
            }
            func save(cam: String?, camName: String? = nil, mic micID: String? = nil, micName: String? = nil) {
                d.set(cam, forKey: "lastCameraID"); d.set(camName, forKey: "lastCameraName")
                d.set(micID, forKey: "lastMicrophoneID"); d.set(micName, forKey: "lastMicrophoneName")
            }
            func fresh() -> RecorderViewModel { let m = RecorderViewModel(); m.restoreLastSetup(); m.loadDevices(); return m }

            save(cam: b.uniqueID); check("same camera by ID", fresh().selectedCameraID, b.uniqueID)
            save(cam: "gone-id", camName: a.localizedName); check("camera by name when ID changed", fresh().selectedCameraID, a.uniqueID)
            save(cam: ""); check("no camera remembered", fresh().selectedCameraID, nil)
            save(cam: "gone-id", camName: "Gone Camera"); check("missing camera skipped", fresh().selectedCameraID, nil)

            save(cam: b.uniqueID)
            var m = RecorderViewModel(); m.restoreLastSetup()           // camera list still empty
            check("camera unplugged at launch", m.selectedCameraID, nil)
            m.cameras = cams; m.applySavedDevices()                       // it is plugged back in
            check("camera picked when it reconnects", m.selectedCameraID, b.uniqueID)

            m = RecorderViewModel(); m.restoreLastSetup()
            m.selectedCameraID = a.uniqueID                               // user picks another first
            m.cameras = cams; m.applySavedDevices()
            check("user's choice kept when it reconnects", m.selectedCameraID, a.uniqueID)

            m = fresh(); m.selectedCameraID = a.uniqueID
            save(cam: b.uniqueID); m.restoreLastSetup(); m.loadDevices()
            check("restored only once", m.selectedCameraID, a.uniqueID)

            save(cam: "", mic: "gone-id", micName: mic.localizedName)
            check("microphone by name", fresh().selectedMicrophoneID, mic.uniqueID)
            save(cam: "", mic: "")
            check("no microphone remembered", fresh().selectedMicrophoneID, nil)

            NSLog("SETUPTEST: done, \(failed) failed")
            restoreKeys()
            exit(failed == 0 ? 0 : 1)
        }
        // TAKESHOT_TEST_CROP=1: run the crop maths (handle drags with ⇧/⌥, Ratio presets), log
        // one CROPTEST line per case with PASS/FAIL, and quit.
        if ProcessInfo.processInfo.environment["TAKESHOT_TEST_CROP"] == "1" {
            typealias E = RectEditorView.Edges
            let start = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.3)
            var failed = 0
            func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.0005 }
            func check(_ name: String, _ r: CGRect, _ ok: Bool) {
                if !ok { failed += 1 }
                NSLog("CROPTEST: \(ok ? "PASS" : "FAIL") \(name) -> x=%.3f y=%.3f w=%.3f h=%.3f", r.minX, r.minY, r.width, r.height)
            }
            let inside = { (r: CGRect) in r.minX >= 0 && r.minY >= 0 && r.maxX <= 1.0001 && r.maxY <= 1.0001 }
            var r = RectEditorView.resize(start, edges: [.left], dx: -0.1, dy: 0, keepAspect: false, fromCenter: false)
            check("left edge out", r, near(r.minX, 0.1) && near(r.maxX, 0.6) && near(r.height, 0.3))
            r = RectEditorView.resize(start, edges: [.top], dx: 0, dy: 0.05, keepAspect: false, fromCenter: false)
            check("top edge in", r, near(r.minY, 0.25) && near(r.maxY, 0.5) && near(r.width, 0.4))
            r = RectEditorView.resize(start, edges: [.right], dx: 0.05, dy: 0, keepAspect: false, fromCenter: true)
            check("right edge + option", r, near(r.minX, 0.15) && near(r.maxX, 0.65) && near(r.midX, start.midX))
            r = RectEditorView.resize(start, edges: [.right, .bottom], dx: 0.2, dy: 0.0, keepAspect: true, fromCenter: false)
            check("corner + shift", r, near(r.width / r.height, start.width / start.height) && near(r.minX, 0.2) && near(r.minY, 0.2) && near(r.width, 0.6))
            r = RectEditorView.resize(start, edges: [.left, .top], dx: -0.1, dy: -0.1, keepAspect: true, fromCenter: true)
            check("corner + shift + option", r, near(r.width / r.height, start.width / start.height) && near(r.midX, start.midX) && near(r.midY, start.midY))
            r = RectEditorView.resize(start, edges: [.right, .bottom], dx: 2, dy: 2, keepAspect: true, fromCenter: false)
            check("corner + shift past frame", r, inside(r) && near(r.width / r.height, start.width / start.height))
            r = RectEditorView.resize(start, edges: [.left], dx: 0.9, dy: 0, keepAspect: false, fromCenter: false)
            check("left edge past right", r, inside(r) && near(r.width, 0.03) && near(r.maxX, 0.6))
            r = RectEditorView.resize(start, edges: [.left, .top], dx: -1, dy: -1, keepAspect: false, fromCenter: false)
            check("corner past top-left", r, near(r.minX, 0) && near(r.minY, 0) && near(r.maxX, 0.6) && near(r.maxY, 0.5))
            let shape = start.width / start.height
            r = RectEditorView.resize(start, edges: [.left], dx: -0.1, dy: 0, keepAspect: true, fromCenter: false)
            check("locked: left edge", r, near(r.width / r.height, shape) && near(r.maxX, 0.6) && near(r.midY, start.midY) && near(r.width, 0.5))
            r = RectEditorView.resize(start, edges: [.top], dx: 0, dy: 0.05, keepAspect: true, fromCenter: false)
            check("locked: top edge", r, near(r.width / r.height, shape) && near(r.maxY, 0.5) && near(r.midX, start.midX) && near(r.height, 0.25))
            r = RectEditorView.resize(start, edges: [.right], dx: 1, dy: 0, keepAspect: true, fromCenter: false)
            check("locked: right edge past frame", r, inside(r) && near(r.width / r.height, shape) && near(r.minX, 0.2))
            r = RectEditorView.resize(start, edges: [.bottom], dx: 0, dy: 0.1, keepAspect: true, fromCenter: true)
            check("locked: bottom edge + option", r, near(r.width / r.height, shape) && near(r.midX, start.midX) && near(r.midY, start.midY))
            let size = CGSize(width: 3456, height: 2234)
            for ratio in CropPixelFields.ratios {
                r = CropPixelFields.fit(ratio: ratio.value, around: start, size: size)
                let pxRatio = (r.width * size.width) / (r.height * size.height)
                let full = near(r.width, 1) || near(r.height, 1)
                check("ratio \(ratio.title)", r, inside(r) && abs(pxRatio - ratio.value) < 0.002 && full)
            }
            NSLog("CROPTEST: done, \(failed) failed")
            exit(failed == 0 ? 0 : 1)
        }
        // TAKESHOT_TEST_TRANSCRIBE=<project folder>: transcribe its audio, log the captions and quit.
        if let path = ProcessInfo.processInfo.environment["TAKESHOT_TEST_TRANSCRIBE"] {
            // TAKESHOT_TEST_TRANSCRIBE_QUIT=<seconds>: quit the app meanwhile.
            if let s = ProcessInfo.processInfo.environment["TAKESHOT_TEST_TRANSCRIBE_QUIT"].flatMap(Double.init) {
                DispatchQueue.main.asyncAfter(deadline: .now() + s) { NSLog("TRANSCRIBETEST: quitting, running \(WhisperTranscriber.isRunning)"); NSApp.terminate(nil) }
            }
            Task {
                do {
                    let folder = URL(fileURLWithPath: path)
                    let captions = try await Transcriber.transcribe(project: try Project.load(from: folder), folder: folder)
                    if let out = ProcessInfo.processInfo.environment["TAKESHOT_TEST_TRANSCRIBE_JSON"] { try JSONEncoder().encode(captions).write(to: URL(fileURLWithPath: out)) }
                    for c in captions { NSLog("TRANSCRIBETEST: %.2f-%.2f %@", c.start, c.end, c.text) }
                    NSLog("TRANSCRIBETEST: done, \(captions.count) captions, \(captions.reduce(0) { $0 + ($1.words?.count ?? 0) }) words")
                    exit(0)
                } catch {
                    NSLog("TRANSCRIBETEST: failed \(error)")
                    exit(1)
                }
            }
            return true
        }
        // TAKESHOT_TEST_MODEL_DOWNLOAD=1|cancel: download the speech model as the Captions tab does (or stop
        // halfway), log and quit. TAKESHOT_TEST_MODELS_FOLDER=<folder> keeps it out of the user's own files,
        // TAKESHOT_TEST_MODELS_URL=<address> takes it from a local server.
        if let mode = ProcessInfo.processInfo.environment["TAKESHOT_TEST_MODEL_DOWNLOAD"] {
            Task { @MainActor in
                let whisper = WhisperModel.shared
                whisper.download()
                var steps = Set<Int>()
                while let p = whisper.progress {
                    steps.insert(Int(p * 100))
                    if mode == "cancel", p > 0.2, p < 1, steps.count > 2 { whisper.cancel() }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                let files = (try? FileManager.default.contentsOfDirectory(atPath: WhisperModel.folder.path)) ?? []
                NSLog("MODELTEST: installed \(whisper.installed) error \(whisper.error ?? "none") progress steps \(steps.count) files \(files.sorted())")
                exit(0)
            }
            return true
        }
        // TAKESHOT_TEST_ADD_FRAME=<png>: load a device frame as the editor does, log its name and quit.
        // TAKESHOT_TEST_FRAMES_FOLDER=<folder> keeps it out of the user's own frames.
        if let path = ProcessInfo.processInfo.environment["TAKESHOT_TEST_ADD_FRAME"] {
            do {
                let start = CACurrentMediaTime()
                let name = try CustomFrameStore.add(URL(fileURLWithPath: path))
                let f = CustomFrameStore.frame(name)
                NSLog("FRAMETEST: added \(name) bounds \(f?.bounds ?? .null) screen \(f?.screen ?? .null) in \(Int((CACurrentMediaTime() - start) * 1000)) ms")
                exit(0)
            } catch {
                NSLog("FRAMETEST: refused: \(error.localizedDescription)")
                exit(1)
            }
        }
        // TAKESHOT_TEST_PRIVATE_TEXT=<file>: log what is found in each of its lines and quit.
        if let path = ProcessInfo.processInfo.environment["TAKESHOT_TEST_PRIVATE_TEXT"] {
            for line in ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) {
                print("PRIVATE\t\(line)\t" + PrivateDetails.find(in: line).map { "\($0.kind.rawValue)=\(line[$0.range])" }.joined(separator: "|"))
            }
            exit(0)
        }
        // TAKESHOT_TEST_PRIVATE=<project>: find private details, log them with their places and times, cover
        // them all (TAKESHOT_TEST_PRIVATE_COVER=blur|pixelate|solid) in the project, look again and quit.
        if let path = ProcessInfo.processInfo.environment["TAKESHOT_TEST_PRIVATE"] {
            let kind = MaskKind(rawValue: ProcessInfo.processInfo.environment["TAKESHOT_TEST_PRIVATE_COVER"] ?? "") ?? .solid
            Task {
                do {
                    let folder = URL(fileURLWithPath: path)
                    let model = try await EditorModel.load(folder: folder)
                    let url = folder.appendingPathComponent(model.project.screenFileName)
                    let began = CACurrentMediaTime()
                    let found = try await PrivateDetailScanner.scan(url: url, duration: model.project.duration) { _ in }
                    print("PRIVATETEST: \(found.count) found in \(String(format: "%.1f", CACurrentMediaTime() - began)) s for \(model.project.duration) s of video")
                    for f in found {
                        print("PRIVATETEST: \(f.kind.rawValue)\t\(f.text)\tpicture=\(f.picture != nil)")
                        for s in f.spans { print(String(format: "  %.2f-%.2f x=%.3f y=%.3f w=%.3f h=%.3f", s.start, s.end, s.rect.minX, s.rect.minY, s.rect.width, s.rect.height)) }
                    }
                    model.cover(model.uncovered(found), with: kind)
                    print("PRIVATETEST: covers=\(model.project.masks.count) left=\(model.uncovered(found).count)")
                    try model.project.save(to: folder)
                } catch {
                    print("PRIVATETEST: FAILED \(error)")
                }
                exit(0)
            }
            return true
        }
        // TAKESHOT_TEST_IMPORT="<video>|<video>…" TAKESHOT_TEST_IMPORT_OUT=<folder>: make projects from videos (all at
        // once), log each folder or error and quit. TAKESHOT_TEST_IMPORT_CANCEL=<s> cancels them after that long.
        if let list = ProcessInfo.processInfo.environment["TAKESHOT_TEST_IMPORT"],
           let out = ProcessInfo.processInfo.environment["TAKESHOT_TEST_IMPORT_OUT"] {
            let cancelAfter = ProcessInfo.processInfo.environment["TAKESHOT_TEST_IMPORT_CANCEL"].flatMap(Double.init)
            Task {
                await withTaskGroup(of: Void.self) { group in
                    for path in list.split(separator: "|").map(String.init) {
                        group.addTask {
                            let url = URL(fileURLWithPath: path)
                            do {
                                let folder = try await VideoImporter.makeProject(from: url, in: URL(fileURLWithPath: out), style: StyleConfig())
                                NSLog("IMPORTTEST: \(url.lastPathComponent) -> \(folder.lastPathComponent)")
                            } catch {
                                NSLog("IMPORTTEST: \(url.lastPathComponent) FAILED \(error.localizedDescription)")
                            }
                        }
                    }
                    if let cancelAfter {
                        try? await Task.sleep(nanoseconds: UInt64(cancelAfter * 1_000_000_000))
                        group.cancelAll()
                    }
                }
                NSLog("IMPORTTEST: done")
                exit(0)
            }
            return true
        }
        // TAKESHOT_TEST_MERGE="<take>|<take>…" TAKESHOT_TEST_MERGE_OUT=<new folder>: combine takes and quit.
        if let list = ProcessInfo.processInfo.environment["TAKESHOT_TEST_MERGE"],
           let out = ProcessInfo.processInfo.environment["TAKESHOT_TEST_MERGE_OUT"] {
            Task {
                do {
                    let folders = list.split(separator: "|").map { URL(fileURLWithPath: String($0)) }
                    let start = CACurrentMediaTime()
                    let result = try await TakeMerger.merge(folders, into: URL(fileURLWithPath: out))
                    let project = try Project.load(from: result)
                    NSLog("MERGETEST: done in \(String(format: "%.1f", CACurrentMediaTime() - start)) s, duration \(project.duration), clips \(project.clips.count), camera \(project.hasCameraVideo), mic \(project.hasMicrophone)")
                    exit(0)
                } catch {
                    NSLog("MERGETEST: failed \(error)")
                    exit(1)
                }
            }
            return true
        }
        guard let path = ProcessInfo.processInfo.environment["TAKESHOT_RENDER_TEST"] else { return false }
        let folder = URL(fileURLWithPath: path)
        Task {
            do {
                try await renderTest(folder: folder)
                NSLog("RENDERTEST: done")
                exit(0)
            } catch {
                NSLog("RENDERTEST: failed \(error)")
                exit(1)
            }
        }
        return true
    }

    private static func renderTest(folder: URL) async throws {
        let model = try await EditorModel.load(folder: folder)
        let env = ProcessInfo.processInfo.environment
        if let styleJSON = env["TAKESHOT_RENDER_TEST_STYLE"], let data = styleJSON.data(using: .utf8),
           let overrides = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(model.project.style)) as? [String: Any] ?? [:]
            let merged = encoded.merging(overrides) { _, new in new }
            let style = try JSONDecoder().decode(StyleConfig.self, from: JSONSerialization.data(withJSONObject: merged))
            model.updateStyle { $0 = style }
            await model.rebuildComposition()
        }
        if env["TAKESHOT_RENDER_TEST_EDITS"] == "1" {
            // Exercise cut/speed/zoom/mask/layout/caption paths.
            model.seek(to: model.duration * 0.3)
            model.splitAtPlayhead()
            if case .clip(let id)? = model.selection { model.updateClip(id) { $0.speed = 2 } }
            model.seek(to: model.duration * 0.15)
            model.addMask(kind: .blur)
            model.addZoom(atOutput: model.duration * 0.6)
            if model.project.hasCameraVideo {
                model.seek(to: model.duration * 0.8)
                model.addLayout(kind: .cameraOnly)
            }
            model.mutate { p in
                p.captions = [CaptionSegment(start: 0.2, end: p.duration, text: "Caption rendering test — Takeshot")]
            }
            await model.rebuildComposition()
        }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        NSLog("RENDERTEST: waveform bins=\(model.waveform.count) max=\(model.waveform.max() ?? -1)")
        let state = model.renderState
        NSLog("RENDERTEST: project v\(state.project.version) clips=\(state.project.clips.count) zooms=\(state.project.zoomRanges.count) duration=\(state.clipMap.outputDuration) recording=\(state.recordingSize) cursorShapes=\(state.cursorImages.count)")

        // TAKESHOT_RENDER_TEST_SHORT=<px> renders at another size; TAKESHOT_RENDER_TEST_PREVIEW=1
        // uses the editor preview's quality mode (for timing preview sizes).
        let shortSide = CGFloat(Double(env["TAKESHOT_RENDER_TEST_SHORT"] ?? "") ?? 720)
        let canvas = state.canvasSize(shortSide: shortSide)
        let built = try await CompositionBuilder.build(state: state, box: RenderStateBox(state, highQuality: env["TAKESHOT_RENDER_TEST_PREVIEW"] != "1"), renderSize: canvas, fps: 30)
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.videoComposition = built.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let out = folder.appendingPathComponent("render-test", isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        // TAKESHOT_RENDER_TEST_TIMES=10.5,31 renders those output times instead.
        let times = env["TAKESHOT_RENDER_TEST_TIMES"].map { $0.split(separator: ",").compactMap { Double($0) } }
            ?? [0.05, 0.25, 0.45, 0.65, 0.85].map { built.outputDuration * $0 }
        for (i, t) in times.enumerated() {
            let start = CACurrentMediaTime()
            let image = try await generator.image(at: CMTime(seconds: t, preferredTimescale: 600)).image
            let ms = Int((CACurrentMediaTime() - start) * 1000)
            let url = out.appendingPathComponent("frame-\(i)-\(String(format: "%.1f", t))s.png")
            if let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, image, nil)
                CGImageDestinationFinalize(dest)
            }
            NSLog("RENDERTEST: frame \(i) t=\(t) \(image.width)x\(image.height) in \(ms)ms")
        }

        if env["TAKESHOT_RENDER_TEST_NO_EXPORT"] == "1" {
            NSLog("RENDERTEST: done (frames only)")
            exit(0)
        }
        var settings = state.project.export
        settings.resolution = .p1080
        settings.fps = 60
        let exportStart = CACurrentMediaTime()
        let flag = ExportJob.CancelFlag()
        let url = try await VideoExporter.export(state: state, settings: settings, destination: out.appendingPathComponent("export.mp4"), cancel: flag) { _ in }
        NSLog("RENDERTEST: exported \(url.lastPathComponent) in \(Int(CACurrentMediaTime() - exportStart))s for \(Int(built.outputDuration))s of video")
        if env["TAKESHOT_RENDER_TEST_GIF"] == "1" {
            settings.format = .gif
            settings.gifMaxWidth = 640
            let gif = try await VideoExporter.export(state: state, settings: settings, destination: out.appendingPathComponent("export.gif"), cancel: flag) { _ in }
            NSLog("RENDERTEST: exported \(gif.lastPathComponent)")
        }
    }
}
