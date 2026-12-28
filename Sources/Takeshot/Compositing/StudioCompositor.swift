import Foundation
import AVFoundation
import CoreImage
import Vision

/// Thread-safe holder for the current RenderState. The editor swaps in a new
/// state after every edit; the compositor reads whatever is current, so a
/// paused preview just needs a re-seek to reflect changes.
final class RenderStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _state: RenderState
    private var _highQuality: Bool
    /// Export only: leave the background out so the frame keeps its alpha.
    let transparent: Bool

    init(_ state: RenderState, highQuality: Bool, transparent: Bool = false) {
        _state = state
        _highQuality = highQuality
        self.transparent = transparent
    }

    var state: RenderState {
        get { lock.lock(); defer { lock.unlock() }; return _state }
        set { lock.lock(); _state = newValue; lock.unlock() }
    }

    var highQuality: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _highQuality }
        set { lock.lock(); _highQuality = newValue; lock.unlock() }
    }
}

final class StudioInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let screenTrackID: CMPersistentTrackID
    let cameraTrackID: CMPersistentTrackID?
    /// Looping background video, when the background is a video.
    let backgroundTrackID: CMPersistentTrackID?
    /// Video behind the title cards, when they have a video background.
    let cardTrackID: CMPersistentTrackID?
    let box: RenderStateBox

    init(timeRange: CMTimeRange, screenTrackID: CMPersistentTrackID, cameraTrackID: CMPersistentTrackID?,
         backgroundTrackID: CMPersistentTrackID? = nil, cardTrackID: CMPersistentTrackID? = nil, box: RenderStateBox) {
        self.timeRange = timeRange
        self.screenTrackID = screenTrackID
        self.cameraTrackID = cameraTrackID
        self.backgroundTrackID = backgroundTrackID
        self.cardTrackID = cardTrackID
        self.box = box
        var ids = [NSNumber(value: screenTrackID)]
        if let cameraTrackID { ids.append(NSNumber(value: cameraTrackID)) }
        if let backgroundTrackID { ids.append(NSNumber(value: backgroundTrackID)) }
        if let cardTrackID { ids.append(NSNumber(value: cardTrackID)) }
        self.requiredSourceTrackIDs = ids
    }
}

/// AVFoundation custom compositor: hands each output frame's source frames
/// to `FrameRenderer`. Used identically by the live preview (AVPlayer) and
/// export (AVAssetReaderVideoCompositionOutput).
final class StudioCompositor: NSObject, AVVideoCompositing {
    private static let pixelAttributes: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA],
        kCVPixelBufferMetalCompatibilityKey as String: true,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Int](),
    ]

    var sourcePixelBufferAttributes: [String: any Sendable]? { Self.pixelAttributes }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] { Self.pixelAttributes }

    private let queue = DispatchQueue(label: "studio.compositor", qos: .userInitiated)
    private lazy var segmentation: VNGeneratePersonSegmentationRequest = {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }()
    private var cancelled = false
    private lazy var faceRequest = VNDetectFaceRectanglesRequest()
    private var faceFrameCounter = 0
    /// Smoothed face centre (normalized, bottom-left origin) in the camera image.
    private var faceCenter: CGPoint?
    /// Last camera frame seen, reused when the camera track has a gap (it
    /// starts a moment after the screen, or drops a frame) so the bubble
    /// doesn't flicker.
    private var lastCamera: (image: CIImage, mask: CIImage?)?
    /// The camera frame `segmentedMask` was made from. A 60 fps video shows each camera frame
    /// two or more times; finding the person again every time made exports twice as slow. Holding
    /// the buffer keeps it from being reused for another frame.
    private var segmentedBuffer: CVPixelBuffer?
    private var segmentedMask: CIImage?

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async { [self] in
            autoreleasepool {
                render(request)
            }
        }
    }

    func cancelAllPendingVideoCompositionRequests() {
        queue.sync { cancelled = true }
        queue.async { [self] in cancelled = false }
    }

    /// Face detection every few frames, smoothed so the framing glides
    /// rather than jitters.
    private func updateFaceCenter(_ buffer: CVPixelBuffer) {
        faceFrameCounter += 1
        guard faceCenter == nil || faceFrameCounter % 4 == 0 else { return }
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, options: [:])
        guard (try? handler.perform([faceRequest])) != nil,
              let face = faceRequest.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width }) else { return }
        let target = CGPoint(x: face.boundingBox.midX, y: face.boundingBox.midY)
        if let current = faceCenter {
            let k: CGFloat = 0.25
            faceCenter = CGPoint(x: current.x + (target.x - current.x) * k, y: current.y + (target.y - current.y) * k)
        } else {
            faceCenter = target
        }
    }

    private func render(_ request: AVAsynchronousVideoCompositionRequest) {
        if cancelled {
            request.finishCancelledRequest()
            return
        }
        guard let instruction = request.videoCompositionInstruction as? StudioInstruction,
              let output = request.renderContext.newPixelBuffer() else {
            request.finish(with: NSError(domain: "StudioCompositor", code: 1))
            return
        }
        let state = instruction.box.state
        let screen = request.sourceFrame(byTrackID: instruction.screenTrackID).map { CIImage(cvPixelBuffer: $0) }
        var camera: CIImage?
        var cameraMask: CIImage?
        if let id = instruction.cameraTrackID, let buffer = request.sourceFrame(byTrackID: id) {
            camera = CIImage(cvPixelBuffer: buffer)
            if state.project.style.cameraAutoFrame {
                updateFaceCenter(buffer)
            }
            if state.project.style.separatesPerson {
                let handler = VNImageRequestHandler(cvPixelBuffer: buffer, options: [:])
                if buffer === segmentedBuffer, let segmentedMask {
                    cameraMask = segmentedMask
                } else if (try? handler.perform([segmentation])) != nil, let mask = segmentation.results?.first?.pixelBuffer {
                    cameraMask = CIImage(cvPixelBuffer: mask)
                    segmentedBuffer = buffer
                    segmentedMask = cameraMask
                } else {
                    cameraMask = lastCamera?.mask
                }
            }
        }
        if let camera {
            lastCamera = (camera, cameraMask)
        } else if instruction.cameraTrackID != nil, let last = lastCamera {
            camera = last.image
            cameraMask = last.mask
        }
        let size = request.renderContext.size
        let t = CMTimeGetSeconds(request.compositionTime)
        let backgroundFrame = instruction.backgroundTrackID.flatMap { request.sourceFrame(byTrackID: $0) }.map { CIImage(cvPixelBuffer: $0) }
        let cardFrame = instruction.cardTrackID.flatMap { request.sourceFrame(byTrackID: $0) }.map { CIImage(cvPixelBuffer: $0) }
        let image = FrameRenderer.shared.render(state: state, outputTime: t, screen: screen, camera: camera, cameraMask: cameraMask,
                                                backgroundFrame: backgroundFrame, cardFrame: cardFrame,
                                                cameraFocus: state.project.style.cameraAutoFrame ? faceCenter : nil,
                                                canvas: size, highQuality: instruction.box.highQuality,
                                                transparent: instruction.box.transparent)
        FrameRenderer.shared.context.render(image, to: output, bounds: CGRect(origin: .zero, size: size), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        request.finish(withComposedVideoFrame: output)
    }
}

/// Everything AVFoundation needs to play or export the edited project.
struct BuiltComposition {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition
    let audioMix: AVMutableAudioMix
    let outputDuration: Double
}

enum CompositionBuilder {
    static let timescale: CMTimeScale = 60000

    static func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: timescale) }

    static func build(state: RenderState, box: RenderStateBox, renderSize: CGSize, fps: Int) async throws -> BuiltComposition {
        let project = state.project
        let folder = state.folder
        let style = project.style
        let composition = AVMutableComposition()

        let screenAsset = AVURLAsset(url: folder.appendingPathComponent(project.screenFileName))
        guard let screenVideo = try await screenAsset.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "CompositionBuilder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Recording has no video track"])
        }
        let screenAudio = try await screenAsset.loadTracks(withMediaType: .audio).first
        let screenRange = try await screenVideo.load(.timeRange)

        // AVAssetTrack doesn't retain its asset: the assets must outlive the
        // inserts below, or every insert fails with -12780.
        var webcamAsset: AVURLAsset?
        var micAsset: AVURLAsset?
        var cameraVideo: AVAssetTrack?
        var micAudio: AVAssetTrack?
        var webcamDuration = 0.0
        var micDuration = 0.0
        if let name = project.webcamFileName {
            let asset = AVURLAsset(url: folder.appendingPathComponent(name))
            webcamAsset = asset
            cameraVideo = try await asset.loadTracks(withMediaType: .video).first
            webcamDuration = try await CMTimeGetSeconds(asset.load(.duration))
        }
        if let mic = project.micSource {
            let enhanced = folder.appendingPathComponent(AudioTools.enhancedMicFileName)
            let useEnhanced = style.improveMicrophone && FileManager.default.fileExists(atPath: enhanced.path)
            let asset = AVURLAsset(url: useEnhanced ? enhanced : folder.appendingPathComponent(mic.fileName))
            micAsset = asset
            micAudio = try await asset.loadTracks(withMediaType: .audio).first
            micDuration = try await CMTimeGetSeconds(asset.load(.duration))
        }
        defer { withExtendedLifetime((screenAsset, webcamAsset, micAsset)) {} }

        let invalid = kCMPersistentTrackID_Invalid
        guard let compScreen = composition.addMutableTrack(withMediaType: .video, preferredTrackID: invalid) else {
            throw NSError(domain: "CompositionBuilder", code: 2)
        }
        let compSystem = screenAudio != nil ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: invalid) : nil
        let compCamera = cameraVideo != nil ? composition.addMutableTrack(withMediaType: .video, preferredTrackID: invalid) : nil
        let compMic = micAudio != nil ? composition.addMutableTrack(withMediaType: .audio, preferredTrackID: invalid) : nil

        let screenStart = CMTimeGetSeconds(screenRange.start)
        let screenEnd = CMTimeGetSeconds(screenRange.end)
        var cursor = 0.0
        var clipOutputStarts: [(Double, Clip)] = []

        // Every track gets explicit empty edits so it spans each clip range
        // exactly. Scaling a time range that runs past a track's last edit
        // (e.g. the mic stopping a few ms before the screen) leaves an
        // invalid edit list that later fails audio reads with -12710.
        var trackEnds: [CMPersistentTrackID: Double] = [:]
        func pad(_ track: AVMutableCompositionTrack?, to t: Double) {
            guard let track else { return }
            let end = trackEnds[track.trackID] ?? 0
            if t - end > 0.0005 {
                track.insertEmptyTimeRange(CMTimeRange(start: time(end), end: time(t)))
            }
            trackEnds[track.trackID] = max(end, t)
        }
        func insert(_ source: AVAssetTrack?, into track: AVMutableCompositionTrack?, from s0: Double, to s1: Double, at out: Double, limit: ClosedRange<Double>) {
            guard let source, let track else { return }
            let a = max(s0, limit.lowerBound), b = min(s1, limit.upperBound)
            guard b - a > 0.001 else { return }
            let at = out + (a - s0)
            pad(track, to: at)
            do {
                try track.insertTimeRange(CMTimeRange(start: time(a), end: time(b)), of: source, at: time(at))
                trackEnds[track.trackID] = at + (b - a)
            } catch {
                NSLog("CompositionBuilder: insert \(track.mediaType.rawValue) \(a)..\(b) at \(at) failed: \(error)")
            }
        }
        let allTracks = [compScreen, compSystem, compCamera, compMic]
        // Holds one frame of `source` (near `s`) over `length` seconds of output from `out`.
        func hold(_ source: AVAssetTrack?, into track: AVMutableCompositionTrack?, frameAt s: Double, limit: ClosedRange<Double>, at out: Double, for length: Double) {
            guard let source, let track, length > 0.001, limit.upperBound - limit.lowerBound > 0.05 else { return }
            let a = min(max(s, limit.lowerBound), limit.upperBound - 0.04)
            pad(track, to: out)
            if (try? track.insertTimeRange(CMTimeRange(start: time(a), duration: time(0.04)), of: source, at: time(out))) != nil {
                track.scaleTimeRange(CMTimeRange(start: time(out), duration: time(0.04)), toDuration: time(length))
                trackEnds[track.trackID] = out + length
            }
        }
        let map = state.clipMap
        let micOffset = project.micSource?.offset ?? 0

        // Intro card: its own time before the first clip, over the first frame held (silent).
        if map.clipsStart > 0.001, let first = map.entries.first?.clip {
            hold(screenVideo, into: compScreen, frameAt: first.sourceStart + screenStart, limit: screenStart...screenEnd, at: 0, for: map.clipsStart)
            hold(cameraVideo, into: compCamera, frameAt: max(first.sourceStart - project.webcamOffset, min(0.3, webcamDuration - 0.05)),
                 limit: 0...max(0, webcamDuration), at: 0, for: map.clipsStart)
            for track in allTracks { pad(track, to: map.clipsStart) }
            cursor = map.clipsStart
        }

        for entry in map.entries {
            let clip = entry.clip
            let s0 = clip.sourceStart, s1 = clip.sourceEnd
            let dur = s1 - s0
            guard dur > 0.001 else { continue }
            clipOutputStarts.append((cursor, clip))
            insert(screenVideo, into: compScreen, from: s0 + screenStart, to: s1 + screenStart, at: cursor, limit: screenStart...screenEnd)
            insert(screenAudio, into: compSystem, from: s0 + screenStart, to: s1 + screenStart, at: cursor, limit: screenStart...screenEnd)
            let w0 = s0 - project.webcamOffset, w1 = s1 - project.webcamOffset
            // The camera usually starts a fraction of a second after the
            // screen; hold its first frame over that gap so the bubble is
            // there from the very first frame.
            if let cameraVideo, let compCamera, w0 < 0, w1 > 0.05 {
                let gap = min(-w0, dur)
                // Not the very first frame: cameras often deliver black frames
                // while exposure settles.
                let still = CMTimeRange(start: time(min(0.3, max(0, webcamDuration - 0.05))), duration: time(0.04))
                if (try? compCamera.insertTimeRange(still, of: cameraVideo, at: time(cursor))) != nil {
                    compCamera.scaleTimeRange(CMTimeRange(start: time(cursor), duration: time(0.04)), toDuration: time(gap))
                    trackEnds[compCamera.trackID] = cursor + gap
                }
            }
            insert(cameraVideo, into: compCamera, from: w0, to: w1, at: cursor, limit: 0...max(0, webcamDuration))
            insert(micAudio, into: compMic, from: s0 - micOffset, to: s1 - micOffset, at: cursor, limit: 0...max(0, micDuration))
            for track in allTracks { pad(track, to: cursor + dur) }
            if abs(clip.speed - 1) > 0.001 {
                let scaled = dur / clip.speed
                composition.scaleTimeRange(CMTimeRange(start: time(cursor), duration: time(dur)), toDuration: time(scaled))
                for track in allTracks { if let track { trackEnds[track.trackID] = cursor + scaled } }
                cursor += scaled
            } else {
                cursor += dur
            }
        }
        // Outro card: its own time after the last clip, over the last frame held (silent).
        let tail = map.outputDuration - map.clipsEnd
        if tail > 0.001, let last = map.entries.last?.clip {
            hold(screenVideo, into: compScreen, frameAt: last.sourceEnd + screenStart - 0.04, limit: screenStart...screenEnd, at: cursor, for: tail)
            hold(cameraVideo, into: compCamera, frameAt: last.sourceEnd - project.webcamOffset - 0.04, limit: 0...max(0, webcamDuration), at: cursor, for: tail)
            for track in allTracks { pad(track, to: cursor + tail) }
            cursor += tail
        }
        let outputDuration = cursor

        // Background music, looped to fill the edit.
        var musicTrack: AVMutableCompositionTrack?
        if let path = style.backgroundMusicPath, !style.muteBackgroundMusic, outputDuration > 0 {
            let musicAsset = AVURLAsset(url: URL(fileURLWithPath: path))
            if let source = try? await musicAsset.loadTracks(withMediaType: .audio).first,
               let musicDuration = try? await CMTimeGetSeconds(musicAsset.load(.duration)), musicDuration > 0.5,
               let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: invalid) {
                var at = 0.0
                while at < outputDuration - 0.01 {
                    let len = min(musicDuration, outputDuration - at)
                    try? track.insertTimeRange(CMTimeRange(start: .zero, duration: time(len)), of: source, at: time(at))
                    at += len
                }
                musicTrack = track
            }
        }

        // Background video, muted and looped to fill the edit.
        var backgroundTrack: AVMutableCompositionTrack?
        if style.backgroundType == .video, let path = style.backgroundVideoPath, outputDuration > 0 {
            let videoAsset = AVURLAsset(url: URL(fileURLWithPath: path))
            if let source = try? await videoAsset.loadTracks(withMediaType: .video).first,
               let sourceRange = try? await source.load(.timeRange), CMTimeGetSeconds(sourceRange.duration) > 0.2,
               let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: invalid) {
                let length = CMTimeGetSeconds(sourceRange.duration)
                var at = 0.0
                while at < outputDuration - 0.01 {
                    let len = min(length, outputDuration - at)
                    try? track.insertTimeRange(CMTimeRange(start: sourceRange.start, duration: time(len)), of: source, at: time(at))
                    at += len
                }
                backgroundTrack = track
            }
            withExtendedLifetime(videoAsset) {}
        }

        // Title-card video: plays from its start on each card (looped if the card is longer), muted.
        var cardTrack: AVMutableCompositionTrack?
        if let path = style.titleCardVideo, outputDuration > 0 {
            let videoAsset = AVURLAsset(url: URL(fileURLWithPath: path))
            if let source = try? await videoAsset.loadTracks(withMediaType: .video).first,
               let sourceRange = try? await source.load(.timeRange), CMTimeGetSeconds(sourceRange.duration) > 0.2,
               let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: invalid) {
                let length = CMTimeGetSeconds(sourceRange.duration)
                var end = 0.0
                for kind in TitleCardKind.allCases {
                    guard let r = style.cardRange(kind, total: outputDuration) else { continue }
                    let start = max(r.start, end)
                    guard r.end - start > 0.05 else { continue }
                    if start > end + 0.001 { track.insertEmptyTimeRange(CMTimeRange(start: time(end), duration: time(start - end))) }
                    var at = start
                    while at < r.end - 0.01 {
                        let len = min(length, r.end - at)
                        try? track.insertTimeRange(CMTimeRange(start: sourceRange.start, duration: time(len)), of: source, at: time(at))
                        at += len
                    }
                    end = r.end
                }
                cardTrack = track
            }
            withExtendedLifetime(videoAsset) {}
        }

        // Synthetic click sounds at each (visible) click.
        var clickTracks: [AVMutableCompositionTrack] = []
        if style.clickSound, !style.hideCursor {
            let clickAsset = AVURLAsset(url: RenderAssets.clickSoundURL)
            if let source = try? await clickAsset.loadTracks(withMediaType: .audio).first,
               let clickDuration = try? await CMTimeGetSeconds(clickAsset.load(.duration)) {
                var trackEnds: [Double] = []
                for click in state.cursor.clicks {
                    guard let clip = state.clipMap.clip(atSource: click.t), !clip.hideCursor,
                          let out = state.clipMap.outputTime(atSource: click.t), out + clickDuration < outputDuration else { continue }
                    var index = trackEnds.firstIndex(where: { $0 <= out })
                    if index == nil, let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: invalid) {
                        clickTracks.append(track)
                        trackEnds.append(0)
                        index = clickTracks.count - 1
                    }
                    guard let i = index else { continue }
                    try? clickTracks[i].insertTimeRange(CMTimeRange(start: .zero, duration: time(clickDuration)), of: source, at: time(out))
                    trackEnds[i] = out + clickDuration + 0.005
                }
            }
        }

        // Audio mix.
        let master = style.masterVolume
        var params: [AVMutableAudioMixInputParameters] = []
        func perClip(_ track: AVMutableCompositionTrack?, base: Double) {
            guard let track else { return }
            let p = AVMutableAudioMixInputParameters(track: track)
            for (start, clip) in clipOutputStarts {
                p.setVolume(Float(base * clip.volume * master), at: time(start))
            }
            params.append(p)
        }
        perClip(compSystem, base: style.muteSystemAudio ? 0 : style.systemAudioVolume)
        perClip(compMic, base: style.muteMicrophone ? 0 : style.microphoneVolume)
        if let musicTrack {
            let p = AVMutableAudioMixInputParameters(track: musicTrack)
            let volume = style.backgroundMusicVolume * master
            p.setVolume(Float(volume), at: .zero)
            let fade = min(2.0, outputDuration / 4)
            let speech = style.duckMusic ? await MusicDucking.spans(state: state) : []
            let points = MusicDucking.envelope(spans: speech, low: pow(10, -style.duckMusicBy / 20), duration: outputDuration, fade: fade)
            for (a, b) in zip(points, points.dropFirst()) {
                p.setVolumeRamp(fromStartVolume: Float(volume * a.level), toEndVolume: Float(volume * b.level),
                                timeRange: CMTimeRange(start: time(a.t), end: time(b.t)))
            }
            params.append(p)
        }
        for track in clickTracks {
            let p = AVMutableAudioMixInputParameters(track: track)
            p.setVolume(Float(style.clickSoundVolume * master), at: .zero)
            params.append(p)
        }
        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = params

        let videoComposition = AVMutableVideoComposition()
        videoComposition.customVideoCompositorClass = StudioCompositor.self
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        let fullRange = CMTimeRange(start: .zero, duration: composition.duration)
        videoComposition.instructions = [StudioInstruction(timeRange: fullRange, screenTrackID: compScreen.trackID,
                                                           cameraTrackID: compCamera?.trackID,
                                                           backgroundTrackID: backgroundTrack?.trackID,
                                                           cardTrackID: cardTrack?.trackID, box: box)]

        return BuiltComposition(composition: composition, videoComposition: videoComposition, audioMix: audioMix, outputDuration: outputDuration)
    }
}
