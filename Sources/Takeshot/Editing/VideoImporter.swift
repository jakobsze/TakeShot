import AVFoundation
import Foundation
import os

/// Makes a project from an existing video file, so it opens in the editor like a recording. The
/// original is never touched: most files are copied as they are, and only what the editor can't
/// read directly (turned phone videos, HDR, stretched pixels, several sound tracks) is converted.
/// There are no input events, so nothing that follows the mouse or keys applies.
enum VideoImporter {
    enum ImportError: LocalizedError {
        case unreadable(String), noVideo(String), protected(String), tooShort(String), failed(String, String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let name): return "“\(name)” is in a format macOS can't read. Convert it to MP4 or MOV first, then open it again."
            case .noVideo(let name): return "“\(name)” has no video in it."
            case .protected(let name): return "“\(name)” is copy-protected and can't be edited."
            case .tooShort(let name): return "“\(name)” is too short to edit."
            case .failed(let name, let reason): return "“\(name)” couldn't be converted. \(reason)"
            }
        }
    }

    /// Why a file has to be converted; empty when it can be used as it is.
    struct Plan {
        var turned = false
        var hdr = false
        var stretched = false
        var manySounds = false
        var converts: Bool { turned || hdr || stretched || manySounds }
    }

    /// Creates the project in a new folder inside `root` and returns the folder. Nothing is left
    /// behind when it fails or is cancelled.
    static func makeProject(from source: URL, in root: URL, style: StyleConfig,
                            progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let name = source.lastPathComponent
        let asset = AVURLAsset(url: source)
        guard let isReadable = try? await asset.load(.isReadable), isReadable else { throw ImportError.unreadable(name) }
        if (try? await asset.load(.hasProtectedContent)) == true { throw ImportError.protected(name) }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ImportError.noVideo(name) }
        guard try await track.load(.isDecodable) else { throw ImportError.unreadable(name) }
        guard CMTimeGetSeconds(try await track.load(.timeRange).duration) >= 0.2 else { throw ImportError.tooShort(name) }
        let plan = try await plan(for: asset, track: track)

        let folder = try newFolder(in: root)
        unfinished.withLock { _ = $0.insert(folder) }
        defer { unfinished.withLock { _ = $0.remove(folder) } }
        do {
            let fileName = plan.converts ? "screen.mov" : "screen." + (source.pathExtension.isEmpty ? "mov" : source.pathExtension.lowercased())
            let file = folder.appendingPathComponent(fileName)
            if plan.converts {
                try await convert(asset, track: track, to: file, name: name, progress: progress)
            } else {
                // Instant on the same disk: APFS shares the data until one of the two changes.
                try await Task.detached(priority: .userInitiated) { try FileManager.default.copyItem(at: source, to: file) }.value
            }
            try Task.checkCancellation()

            let copy = AVURLAsset(url: file)
            guard let video = try await copy.loadTracks(withMediaType: .video).first else { throw ImportError.noVideo(name) }
            let duration = CMTimeGetSeconds(try await video.load(.timeRange).duration)
            let size = try await video.load(.naturalSize)
            var project = Project(name: source.deletingPathExtension().lastPathComponent, screenFileName: fileName, duration: duration,
                                  displayFrameX: 0, displayFrameY: 0, displayFrameWidth: size.width, displayFrameHeight: size.height)
            project.hasSystemAudio = try await !copy.loadTracks(withMediaType: .audio).isEmpty
            project.style = style
            project.clips = [Clip(sourceStart: 0, sourceEnd: duration)]
            try JSONEncoder().encode(InputEventLog()).write(to: folder.appendingPathComponent("events.json"))
            // Last, so a folder without it is never taken for a finished project.
            try project.save(to: folder)
            NSLog("VideoImporter: \(size.width)x\(size.height), \(String(format: "%.2f", duration)) s, \(plan.converts ? "converted \(plan)" : "copied")")
            return folder
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private static let unfinished = OSAllocatedUnfairLock(initialState: Set<URL>())

    /// Called when the app quits: removes the folders of videos still being prepared.
    static func discardUnfinished() {
        for folder in unfinished.withLock({ $0 }) { try? FileManager.default.removeItem(at: folder) }
    }

    static func plan(for asset: AVAsset, track: AVAssetTrack) async throws -> Plan {
        var plan = Plan()
        let (transform, size, formats) = try await track.load(.preferredTransform, .naturalSize, .formatDescriptions)
        // A plain shift doesn't change the picture; turning and mirroring do.
        plan.turned = abs(transform.a - 1) > 0.001 || abs(transform.d - 1) > 0.001 || abs(transform.b) > 0.001 || abs(transform.c) > 0.001
        plan.hdr = try await !asset.loadTracks(withMediaCharacteristic: .containsHDRVideo).isEmpty
        if let format = formats.first {
            let d = CMVideoFormatDescriptionGetDimensions(format)
            plan.stretched = abs(CGFloat(d.width) - size.width) > 1 || abs(CGFloat(d.height) - size.height) > 1
        }
        // The editor plays the first sound track, so anything else has to be mixed into one.
        let sounds = try await playedSounds(asset)
        let first = try await asset.loadTracks(withMediaType: .audio).first
        plan.manySounds = sounds.count > 1 || sounds.first?.trackID != first?.trackID
        return plan
    }

    /// The sound tracks to keep: all that are switched on, since other recorders often keep voice and
    /// system sound apart; but only the first when they are the same sound in several languages.
    private static func playedSounds(_ asset: AVAsset) async throws -> [AVAssetTrack] {
        let all = try await asset.loadTracks(withMediaType: .audio)
        var on: [AVAssetTrack] = []
        var languages: Set<String> = []
        for track in all where try await track.load(.isEnabled) {
            on.append(track)
            if let code = try await track.load(.languageCode), code != "und" { languages.insert(code) }
        }
        if on.isEmpty { return Array(all.prefix(1)) }
        return languages.count > 1 ? [on[0]] : on
    }

    /// A new, empty folder named by the time, like a recording's. Never an existing one.
    private static func newFolder(in root: URL) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = formatter.string(from: Date())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for n in 1...999 {
            let folder = root.appendingPathComponent(n == 1 ? base : "\(base) (\(n))", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                return folder
            } catch CocoaError.fileWriteFileExists {
                continue
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// Upright, standard colours, square pixels and one sound track, in high quality HEVC.
    private static func convert(_ asset: AVAsset, track: AVAssetTrack, to file: URL, name: String,
                                progress: @escaping @Sendable (Double) -> Void) async throws {
        // Only the parts to keep. An export leaves several sound tracks apart unless it gets a mix.
        let parts = AVMutableComposition()
        let sources = [track] + (try await playedSounds(asset))
        for source in sources {
            let range = try await source.load(.timeRange)
            let part = parts.addMutableTrack(withMediaType: source.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)
            try part?.insertTimeRange(range, of: source, at: range.start)
        }
        let (transform, size) = try await track.load(.preferredTransform, .naturalSize)
        parts.tracks(withMediaType: .video).first?.preferredTransform = transform
        // A composition takes the first track's size as it is stored, not as it is shown.
        let shown = CGRect(origin: .zero, size: size).applying(transform)
        parts.naturalSize = CGSize(width: abs(shown.width), height: abs(shown.height))
        guard let session = AVAssetExportSession(asset: parts, presetName: AVAssetExportPresetHEVCHighestQuality) else {
            throw ImportError.unreadable(name)
        }
        let video = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: parts)
        video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        let even = { (v: CGFloat) in max(2, (v / 2).rounded() * 2) }
        video.renderSize = CGSize(width: even(video.renderSize.width), height: even(video.renderSize.height))
        if CMTimeGetSeconds(video.frameDuration) < 1.0 / 60 { video.frameDuration = CMTime(value: 1, timescale: 60) }
        session.videoComposition = video
        let sounds = parts.tracks(withMediaType: .audio)
        if sounds.count > 1 {
            let mix = AVMutableAudioMix()
            mix.inputParameters = sounds.map { AVMutableAudioMixInputParameters(track: $0) }
            session.audioMix = mix
        }
        session.outputURL = file
        session.outputFileType = .mov
        let watcher = Task {
            while !Task.isCancelled {
                progress(Double(session.progress))
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        defer { watcher.cancel() }
        nonisolated(unsafe) let running = session
        await withTaskCancellationHandler { await running.export() } onCancel: { running.cancelExport() }
        try Task.checkCancellation()
        guard session.status == .completed else {
            throw ImportError.failed(name, session.error?.localizedDescription ?? "")
        }
    }
}
