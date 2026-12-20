import Foundation
import AVFoundation

/// Clip-based recording: joins several takes (separate recordings of the same
/// size) into one new project, one after another. The originals are left
/// untouched. Each take keeps its own edits (cuts, zooms, masks, captions…),
/// shifted to where it lands; the first take's style is used for all.
///
/// Media are joined without re-encoding (passthrough), so this is fast and
/// lossless. Camera and mic files are placed at their own offsets, with gaps
/// where a take had none.
enum TakeMerger {
    enum MergeError: LocalizedError {
        case tooFew
        case sizeMismatch(String)
        case exportFailed(String)
        var errorDescription: String? {
            switch self {
            case .tooFew: return "Choose at least two recordings to combine."
            case .sizeMismatch(let name): return "“\(name)” has a different size. Only recordings of the same screen, window or area size can be combined."
            case .exportFailed(let s): return "Couldn't combine the recordings: \(s)"
            }
        }
    }

    private struct Take {
        let folder: URL
        let project: Project
        let screenDuration: Double
        let size: CGSize
    }

    /// Creates the combined project in `destination` (a new folder) and returns it.
    static func merge(_ folders: [URL], into destination: URL) async throws -> URL {
        guard folders.count >= 2 else { throw MergeError.tooFew }
        var takes: [Take] = []
        for folder in folders {
            let project = try Project.load(from: folder)
            let asset = AVURLAsset(url: folder.appendingPathComponent(project.screenFileName))
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw MergeError.exportFailed("no video in \(project.name)") }
            let size = try await track.load(.naturalSize)
            takes.append(Take(folder: folder, project: project, screenDuration: CMTimeGetSeconds(try await asset.load(.duration)), size: size))
        }
        let first = takes[0]
        for take in takes.dropFirst() where take.size != first.size {
            throw MergeError.sizeMismatch(take.project.name)
        }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        // Where each take starts in the combined screen file.
        var starts: [Double] = []
        var t = 0.0
        for take in takes {
            starts.append(t)
            t += take.screenDuration
        }
        let total = t

        // Screen video (+ system audio).
        let screen = AVMutableComposition()
        let screenVideo = screen.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        let anySystemAudio = takes.contains { $0.project.hasSystemAudio }
        let screenAudio = anySystemAudio ? screen.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) : nil
        var assets: [AVAsset] = []
        for (i, take) in takes.enumerated() {
            let asset = AVURLAsset(url: take.folder.appendingPathComponent(take.project.screenFileName))
            assets.append(asset)
            let at = time(starts[i])
            if let v = try await asset.loadTracks(withMediaType: .video).first {
                try screenVideo?.insertTimeRange(try await v.load(.timeRange), of: v, at: at)
            }
            if let screenAudio, let a = try await asset.loadTracks(withMediaType: .audio).first {
                try? screenAudio.insertTimeRange(try await a.load(.timeRange), of: a, at: at)
            }
        }
        try await export(screen, to: destination.appendingPathComponent("screen.mov"), fileType: .mov)

        // Camera and mic, each placed at its own offset (screen time) within its take.
        func joinSide(kind: AVMediaType, file: (Project) -> (name: String, offset: Double)?, output: String, fileType: AVFileType) async throws -> Bool {
            let comp = AVMutableComposition()
            guard let track = comp.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid) else { return false }
            var any = false
            for (i, take) in takes.enumerated() {
                guard let (name, offset) = file(take.project) else { continue }
                let asset = AVURLAsset(url: take.folder.appendingPathComponent(name))
                assets.append(asset)
                guard let source = try await asset.loadTracks(withMediaType: kind).first else { continue }
                var range = try await source.load(.timeRange)
                var at = starts[i] + offset
                // Trim anything before the take's start or after its end.
                if at < starts[i] {
                    let skip = starts[i] - at
                    range = CMTimeRange(start: CMTimeAdd(range.start, time(skip)), end: range.end)
                    at = starts[i]
                }
                let room = starts[i] + take.screenDuration - at
                if CMTimeGetSeconds(range.duration) > room { range = CMTimeRange(start: range.start, duration: time(max(0, room))) }
                guard CMTimeGetSeconds(range.duration) > 0.05 else { continue }
                try track.insertTimeRange(range, of: source, at: time(at))
                any = true
            }
            guard any else { return false }
            try await export(comp, to: destination.appendingPathComponent(output), fileType: fileType)
            return true
        }
        let hasCamera = try await joinSide(kind: .video, file: { p in p.hasCameraVideo ? p.webcamFileName.map { ($0, p.webcamOffset) } : nil },
                                           output: "webcam.mov", fileType: .mov)
        let hasMic = try await joinSide(kind: .audio, file: { $0.micSource }, output: "mic.m4a", fileType: .m4a)

        // Events and cursor shapes, in the first take's session time.
        var events: [InputEvent] = []
        var shapes = CursorShapeLog()
        let cursorsFolder = destination.appendingPathComponent(CursorShapeLog.folderName)
        try? FileManager.default.createDirectory(at: cursorsFolder, withIntermediateDirectories: true)
        let f0 = first.project.displayFrame
        for (i, take) in takes.enumerated() {
            let p = take.project
            // Session time of take i → session time of the combined recording.
            let shift = starts[i] + first.project.screenOffset - p.screenOffset
            let f = p.displayFrame
            func mapPoint(_ x: Double, _ y: Double) -> (Double, Double) {
                guard f.width > 0, f.height > 0 else { return (x, y) }
                return (f0.minX + (x - f.minX) / f.width * f0.width, f0.minY + (y - f.minY) / f.height * f0.height)
            }
            if let data = try? Data(contentsOf: take.folder.appendingPathComponent("events.json")),
               let log = try? JSONDecoder().decode(InputEventLog.self, from: data) {
                let windowStart = p.screenOffset, windowEnd = p.screenOffset + take.screenDuration
                for e in log.events where e.t >= windowStart - 0.5 && e.t <= windowEnd {
                    let (x, y) = mapPoint(e.x, e.y)
                    events.append(InputEvent(t: max(starts[i] + first.project.screenOffset, e.t + shift), x: x, y: y, kind: e.kind,
                                             chars: e.chars, keyCode: e.keyCode, modifiers: e.modifiers))
                }
            }
            let (log, _) = RenderAssets.loadRecordedCursors(folder: take.folder)
            if let log {
                var idMap: [Int: Int] = [:]
                for shape in log.shapes {
                    let id = shapes.shapes.count
                    let fileName = "cursor-\(id).png"
                    try? FileManager.default.copyItem(at: take.folder.appendingPathComponent(CursorShapeLog.folderName).appendingPathComponent(shape.fileName),
                                                      to: cursorsFolder.appendingPathComponent(fileName))
                    shapes.shapes.append(CursorShape(id: id, fileName: fileName, hotX: shape.hotX, hotY: shape.hotY, width: shape.width, height: shape.height))
                    idMap[shape.id] = id
                }
                for change in log.changes {
                    if let id = idMap[change.id] { shapes.changes.append(CursorShapeChange(t: change.t + shift, id: id)) }
                }
            }
        }
        events.sort { $0.t < $1.t }
        shapes.changes.sort { $0.t < $1.t }
        try JSONEncoder().encode(InputEventLog(events: events)).write(to: destination.appendingPathComponent("events.json"))
        try JSONEncoder().encode(shapes).write(to: destination.appendingPathComponent(CursorShapeLog.fileName))

        // The project: the first take's style, each take's edits shifted.
        var project = first.project
        project.name = takes.map(\.project.name).count > 1 ? "\(first.project.name) + \(takes.count - 1) more" : first.project.name
        project.createdAt = Date()
        project.screenFileName = "screen.mov"
        project.duration = total
        project.hasSystemAudio = anySystemAudio
        project.hasCameraVideo = hasCamera
        project.webcamFileName = hasCamera ? "webcam.mov" : nil
        project.webcamOffset = 0
        project.hasMicrophone = hasMic
        project.micFileName = hasMic ? "mic.m4a" : nil
        project.micOffset = 0
        project.clips = []
        project.zoomRanges = []
        project.masks = []
        project.layouts = []
        project.captions = []
        project.cursorSizes = []
        project.annotations = []
        for (i, take) in takes.enumerated() {
            let s = starts[i]
            let p = take.project
            project.clips += p.clips.map { var c = $0; c.id = UUID(); c.sourceStart += s; c.sourceEnd = min(c.sourceEnd, take.screenDuration) + s; return c }
            project.zoomRanges += p.zoomRanges.map { var z = $0; z.id = UUID(); z.start += s; z.end += s; return z }
            project.masks += p.masks.map { var m = $0; m.id = UUID(); m.start += s; m.end += s; return m }
            project.layouts += p.layouts.map { var l = $0; l.id = UUID(); l.start += s; l.end += s; return l }
            project.cursorSizes += p.cursorSizes.map { var c = $0; c.id = UUID(); c.start += s; c.end += s; return c }
            for var a in p.annotations {
                a.id = UUID(); a.start += s; a.end += s
                if let file = a.imageFile {
                    let folder = destination.appendingPathComponent(Annotation.imageFolder, isDirectory: true)
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    a.imageFile = "\(i)-\(file)"
                    try? FileManager.default.copyItem(at: take.folder.appendingPathComponent(Annotation.imageFolder).appendingPathComponent(file),
                                                      to: folder.appendingPathComponent("\(i)-\(file)"))
                }
                project.annotations.append(a)
            }
            project.captions += p.captions.map { c in
                var c = c
                c.id = UUID(); c.start += s; c.end += s
                c.words = c.words?.map { var w = $0; w.id = UUID(); w.start += s; w.end += s; return w }
                return c
            }
        }
        project.clips.removeAll { $0.sourceDuration < 0.01 }
        try project.save(to: destination)
        withExtendedLifetime(assets) {}
        return destination
    }

    private static func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 60000) }

    private static func export(_ composition: AVComposition, to url: URL, fileType: AVFileType) async throws {
        do {
            try await export(composition, to: url, fileType: fileType, preset: AVAssetExportPresetPassthrough)
        } catch where fileType == .m4a {
            // Passthrough can't write gaps into an .m4a; re-encode the audio instead.
            try await export(composition, to: url, fileType: fileType, preset: AVAssetExportPresetAppleM4A)
        }
    }

    private static func export(_ composition: AVComposition, to url: URL, fileType: AVFileType, preset: String) async throws {
        try? FileManager.default.removeItem(at: url)
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw MergeError.exportFailed("no export session")
        }
        session.outputURL = url
        session.outputFileType = fileType
        await session.export()
        guard session.status == .completed else {
            throw MergeError.exportFailed(session.error?.localizedDescription ?? "export \(url.lastPathComponent)")
        }
    }
}
