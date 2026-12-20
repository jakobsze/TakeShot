import Foundation
import AVFoundation
import AppKit
import CoreImage
import UniformTypeIdentifiers
import VideoToolbox

/// Renders the edited project to a file. Uses the very same composition +
/// custom compositor as the live preview (just at export resolution and
/// with high-quality scaling), read sequentially through
/// AVAssetReaderVideoCompositionOutput — sequential decoding is what the
/// hardware decoder is fast at.
@MainActor
final class ExportJob: ObservableObject {
    enum Status: Equatable {
        case idle
        case running
        case finished(URL)
        case failed(String)
        case cancelled
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var progress: Double = 0
    /// True when this export was the user's 10th (shown once, ever).
    private let cancelFlag = CancelFlag()

    final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
    }

    var isRunning: Bool { status == .running }
    /// The project as it was exported (for uploads and caption files).
    private(set) var lastState: RenderState?

    func start(state: RenderState, settings: ExportSettings, destination: URL) {
        guard status != .running else { return }
        status = .running
        progress = 0
        cancelFlag.set(false)
        let flag = cancelFlag
        Task {
            do {
                let url = try await VideoExporter.export(state: state, settings: settings, destination: destination, cancel: flag) { p in
                    Task { @MainActor in self.progress = p }
                }
                Support.recordExport()
                if settings.captionFile != .none {
                    do { try CaptionFiles.write(state: state, format: settings.captionFile, nextTo: url) } catch {
                        NSLog("ExportJob: caption file failed: \(error)")
                    }
                }
                if AppSettings.shared.copyExportToClipboard {
                    NSPasteboard.general.copyFile(url)
                }
                lastState = state
                status = .finished(url)
                progress = 1
            } catch VideoExporter.ExportError.cancelled {
                status = .cancelled
            } catch {
                status = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        cancelFlag.set(true)
    }

    func reset() {
        status = .idle
        progress = 0
    }
}

/// Hands AVFoundation reader/writer objects (used from one queue at a
/// time) across concurrency boundaries.
struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

enum VideoExporter {
    enum ExportError: LocalizedError {
        case noVideoTrack
        case writerSetupFailed(String)
        case cancelled
        case readerFailed(String)

        var errorDescription: String? {
            switch self {
            case .noVideoTrack: return "The recording has no video."
            case .writerSetupFailed(let s): return "Couldn't set up the encoder: \(s)"
            case .cancelled: return "Cancelled"
            case .readerFailed(let s): return "Rendering failed: \(s)"
            }
        }
    }

    static func export(state: RenderState, settings: ExportSettings, destination: URL, cancel: ExportJob.CancelFlag,
                       progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let isImage = settings.format.isAnimatedImage
        // Transparency: animated PNG keeps alpha; video needs HEVC or ProRes 4444.
        let transparent = settings.transparentBackground && settings.format != .gif
        let box = RenderStateBox(state, highQuality: true, transparent: transparent)
        var canvas = state.exportCanvasSize(shortSide: CGFloat(settings.resolution.shortSide))
        if isImage, canvas.width > CGFloat(settings.gifMaxWidth) {
            let s = CGFloat(settings.gifMaxWidth) / canvas.width
            canvas = CGSize(width: CGFloat(Int(canvas.width * s / 2) * 2), height: CGFloat(Int(canvas.height * s / 2) * 2))
        }
        let fps = isImage ? settings.gifFps : settings.fps
        let built = try await CompositionBuilder.build(state: state, box: box, renderSize: canvas, fps: fps)
        // Readers get an immutable snapshot of the composition.
        let composition = built.composition.copy() as! AVComposition
        let duration = max(0.001, built.outputDuration)

        try? FileManager.default.removeItem(at: destination)

        let reader = try AVAssetReader(asset: composition)
        let videoTracks = try await composition.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else { throw ExportError.noVideoTrack }
        let videoOutput = AVAssetReaderVideoCompositionOutput(videoTracks: videoTracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        videoOutput.videoComposition = built.videoComposition
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw ExportError.readerFailed("video output") }
        reader.add(videoOutput)

        if settings.format == .gif {
            return try await writeGIF(reader: reader, output: videoOutput, destination: destination, fps: fps, dither: settings.gifDither,
                                      duration: duration, cancel: cancel, progress: progress)
        }
        if settings.format == .apng {
            return try await writeAPNG(reader: reader, output: videoOutput, destination: destination, fps: fps,
                                       duration: duration, cancel: cancel, progress: progress)
        }

        // Audio gets its own reader: combining an AVAssetReaderAudioMixOutput
        // with the custom-compositor video output in one reader was observed
        // to fail startReading() with -11800/-12710.
        let audioTracks = try await composition.loadTracks(withMediaType: .audio)
        var audioGain: Float = 1
        if settings.normalizeLoudness, !audioTracks.isEmpty {
            if let measured = try? await Loudness.measure(composition: composition, tracks: audioTracks, audioMix: built.audioMix, cancel: cancel) {
                audioGain = measured.gain(toward: settings.loudnessTarget)
                NSLog("VideoExporter: loudness \(String(format: "%.1f", measured.integrated)) LUFS, peak \(String(format: "%.2f", measured.peak)), gain \(String(format: "%.2f", audioGain))")
            }
            if cancel.isCancelled { throw ExportError.cancelled }
        }
        let audioReader = try AVAssetReader(asset: composition)
        var audioOutput: AVAssetReaderAudioMixOutput?
        if !audioTracks.isEmpty {
            let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: Loudness.floatPCM)
            output.audioMix = built.audioMix
            output.audioTimePitchAlgorithm = .spectral
            if audioReader.canAdd(output) {
                audioReader.add(output)
                audioOutput = output
            }
        }

        var codec = settings.codec
        if transparent, !codec.supportsAlpha { codec = codec.isProRes ? .prores4444 : .hevc }
        let fileType: AVFileType = settings.writesMOV || transparent ? .mov : .mp4
        let writer = try AVAssetWriter(outputURL: destination, fileType: fileType)
        // Puts the index at the start, so web playback starts before the whole file loads.
        writer.shouldOptimizeForNetworkUse = true
        let width = Int(canvas.width), height = Int(canvas.height)
        var videoSettings: [String: Any] = [
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: VideoColor.rec709,
        ]
        switch codec {
        case .prores: videoSettings[AVVideoCodecKey] = AVVideoCodecType.proRes422
        case .proresHQ: videoSettings[AVVideoCodecKey] = AVVideoCodecType.proRes422HQ
        case .proresLT: videoSettings[AVVideoCodecKey] = AVVideoCodecType.proRes422LT
        case .prores4444: videoSettings[AVVideoCodecKey] = AVVideoCodecType.proRes4444
        case .h264, .hevc:
            videoSettings[AVVideoCodecKey] = codec == .h264 ? AVVideoCodecType.h264 : (transparent ? AVVideoCodecType.hevcWithAlpha : AVVideoCodecType.hevc)
            let bitrate = Double(width * height * fps) * settings.quality.bitsPerPixel * (codec == .hevc ? 0.7 : 1)
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: Int(max(2_000_000, min(bitrate, 200_000_000))),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
            ]
            if codec == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
            if transparent {
                // Core Image renders premultiplied alpha.
                compression[kVTCompressionPropertyKey_AlphaChannelMode as String] = kVTAlphaChannelMode_PremultipliedAlpha
            }
            videoSettings[AVVideoCompressionPropertiesKey] = compression
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        // Export isn't real time, so let the encoder analyse the video first and
        // spend bits where they matter (same file size, better quality).
        let multiPass = settings.multiPass && !codec.isProRes
        if multiPass {
            videoInput.performsMultiPassEncodingIfSupported = true
            videoOutput.supportsRandomAccess = true
        }
        guard writer.canAdd(videoInput) else { throw ExportError.writerSetupFailed("video input") }
        writer.add(videoInput)

        if audioOutput != nil, !audioReader.startReading() {
            NSLog("VideoExporter: audio startReading failed: \(String(describing: audioReader.error))")
            audioOutput = nil
        }
        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let pcm = settings.pcmAudio && fileType == .mov
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: pcm ? [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
            ] : [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 48000,
                AVEncoderBitRateKey: 192_000,
            ])
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        guard reader.startReading() else {
            NSLog("VideoExporter: startReading failed: \(String(describing: reader.error))")
            throw ExportError.readerFailed(reader.error?.localizedDescription ?? "start")
        }
        guard writer.startWriting() else { throw ExportError.writerSetupFailed(writer.error?.localizedDescription ?? "start") }
        writer.startSession(atSourceTime: .zero)

        // Video and audio inputs on a multi-track AVAssetWriter must be fed
        // with roughly interleaved progress — writing one track to
        // completion before starting the other left `isReadyForMoreMediaData`
        // stuck false forever on the first track (it was implicitly waiting
        // on the other track to make comparable progress). Running both
        // loops concurrently via `async let` fixes this.
        let video = UncheckedBox((videoOutput, videoInput))
        let audio = UncheckedBox((audioOutput, audioInput))
        let gain = audioGain
        let usesPasses = multiPass && videoInput.canPerformMultiplePasses
        if multiPass { NSLog("VideoExporter: multi-pass \(usesPasses ? "on" : "not supported by the encoder")") }
        async let videoDone: Void = {
            if usesPasses {
                try await pumpPasses(input: video.value.1, output: video.value.0, cancel: cancel, duration: duration, progress: progress)
            } else {
                try await pump(input: video.value.1, cancel: cancel, label: "export.video") {
                    guard let sample = video.value.0.copyNextSampleBuffer() else {
                        if video.value.0.supportsRandomAccess { video.value.0.markConfigurationAsFinal() }
                        return nil
                    }
                    let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                    progress(min(0.999, t / duration))
                    return sample
                }
            }
        }()
        async let audioDone: Void = {
            guard let output = audio.value.0, let input = audio.value.1 else { return }
            try await pump(input: input, cancel: cancel, label: "export.audio") {
                guard let sample = output.copyNextSampleBuffer() else { return nil }
                if gain != 1 { Loudness.apply(gain: gain, to: sample) }
                return sample
            }
        }()

        do {
            _ = try await (videoDone, audioDone)
        } catch {
            reader.cancelReading()
            audioReader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }

        if reader.status == .failed {
            writer.cancelWriting()
            NSLog("VideoExporter: reader failed: \(String(describing: reader.error)) underlying: \(String(describing: (reader.error as NSError?)?.userInfo))")
            throw ExportError.readerFailed(reader.error?.localizedDescription ?? "unknown")
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ExportError.writerSetupFailed(writer.error?.localizedDescription ?? "finish")
        }
        return destination
    }

    /// Multi-pass video encoding: the encoder asks for the frames (or parts of
    /// them) again after each pass, so the composition is re-read per pass.
    private static func pumpPasses(input: AVAssetWriterInput, output: AVAssetReaderVideoCompositionOutput, cancel: ExportJob.CancelFlag,
                                   duration: Double, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let queue = DispatchQueue(label: "export.video.passes")
            var pass = 0
            var finished = false
            input.respondToEachPassDescription(on: queue) {
                guard !finished else { return }
                guard let description = input.currentPassDescription else {
                    finished = true
                    output.markConfigurationAsFinal()
                    input.markAsFinished()
                    continuation.resume()
                    return
                }
                pass += 1
                if pass > 1 { output.reset(forReadingTimeRanges: description.sourceTimeRanges) }
                let current = pass
                input.requestMediaDataWhenReady(on: queue) {
                    while input.isReadyForMoreMediaData && !finished {
                        if cancel.isCancelled {
                            finished = true
                            input.markAsFinished()
                            continuation.resume(throwing: ExportError.cancelled)
                            return
                        }
                        guard let sample = output.copyNextSampleBuffer() else {
                            input.markCurrentPassAsFinished()
                            return
                        }
                        let t = min(1, CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)) / duration)
                        progress(min(0.999, current == 1 ? t * 0.6 : 0.6 + t * 0.4))
                        input.append(sample)
                    }
                }
            }
        }
    }

    private static func pump(input: AVAssetWriterInput, cancel: ExportJob.CancelFlag, label: String, next: @escaping () -> CMSampleBuffer?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let queue = DispatchQueue(label: label)
            var finished = false
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData && !finished {
                    if cancel.isCancelled {
                        finished = true
                        input.markAsFinished()
                        continuation.resume(throwing: ExportError.cancelled)
                        return
                    }
                    guard let sample = next() else {
                        finished = true
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                    input.append(sample)
                }
            }
        }
    }

    /// GIF with our own encoder (`GIFEncoder`): a palette per frame, dithering
    /// and only the changed part of each frame stored.
    private static func writeGIF(reader: AVAssetReader, output: AVAssetReaderVideoCompositionOutput, destination: URL, fps: Int, dither: Bool,
                                 duration: Double, cancel: ExportJob.CancelFlag, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        guard reader.startReading() else { throw ExportError.readerFailed(reader.error?.localizedDescription ?? "start") }
        try await Task.detached(priority: .userInitiated) {
            var encoder: GIFEncoder?
            while let sample = output.copyNextSampleBuffer() {
                if cancel.isCancelled {
                    reader.cancelReading()
                    throw ExportError.cancelled
                }
                guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
                let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                if encoder == nil {
                    encoder = GIFEncoder(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer), dither: dither)
                }
                encoder?.add(buffer, time: t)
                progress(min(0.98, t / duration))
            }
            guard let encoder else { throw ExportError.noVideoTrack }
            try encoder.finish(endTime: duration).write(to: destination)
        }.value
        return destination
    }

    /// Animated PNG: full colour (no palette, so no banding) and alpha.
    private static func writeAPNG(reader: AVAssetReader, output: AVAssetReaderVideoCompositionOutput, destination: URL, fps: Int,
                                  duration: Double, cancel: ExportJob.CancelFlag, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let frameCount = Int(duration * Double(fps)) + 1
        guard let dest = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, frameCount, nil) else {
            throw ExportError.writerSetupFailed("PNG destination")
        }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGLoopCount: 0]] as CFDictionary)
        let frameProps = [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: 1.0 / Double(fps),
                                                          kCGImagePropertyAPNGUnclampedDelayTime: 1.0 / Double(fps)]] as CFDictionary
        guard reader.startReading() else { throw ExportError.readerFailed(reader.error?.localizedDescription ?? "start") }
        let context = CIContext()
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        try await Task.detached(priority: .userInitiated) {
            while let sample = output.copyNextSampleBuffer() {
                if cancel.isCancelled {
                    reader.cancelReading()
                    throw ExportError.cancelled
                }
                guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
                let image = CIImage(cvPixelBuffer: buffer)
                if let cg = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: srgb) {
                    CGImageDestinationAddImage(dest, cg, frameProps)
                }
                let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                progress(min(0.98, t / duration))
            }
        }.value
        guard CGImageDestinationFinalize(dest) else { throw ExportError.writerSetupFailed("PNG finalize") }
        return destination
    }
}
