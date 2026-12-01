import Foundation
import AVFoundation

/// Integrated loudness (LUFS) of the export's audio mix, measured the
/// standard way (ITU-R BS.1770: K-weighting, 400 ms blocks, absolute and
/// relative gates), and the gain that brings it to a target.
enum Loudness {
    struct Measurement {
        var integrated: Double
        /// Highest absolute sample value (1 = full scale).
        var peak: Float

        /// Gain toward `target` LUFS, limited so peaks stay under -1 dBFS.
        func gain(toward target: Double) -> Float {
            guard integrated.isFinite, integrated > -70 else { return 1 }
            var gain = Float(pow(10, (target - integrated) / 20))
            if peak > 0 { gain = min(gain, 0.891 / peak) }
            return max(0.05, min(gain, 20))
        }
    }

    /// Interleaved 32-bit float stereo at 48 kHz: what the export reads.
    static let floatPCM: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
        AVSampleRateKey: 48000,
        AVNumberOfChannelsKey: 2,
    ]

    static func measure(composition: AVComposition, tracks: [AVAssetTrack], audioMix: AVAudioMix,
                        cancel: ExportJob.CancelFlag) async throws -> Measurement {
        let reader = try AVAssetReader(asset: composition)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: floatPCM)
        output.audioMix = audioMix
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw VideoExporter.ExportError.readerFailed("loudness") }
        reader.add(output)
        guard reader.startReading() else { throw VideoExporter.ExportError.readerFailed("loudness") }
        let box = UncheckedBox((reader, output))
        return await Task.detached(priority: .userInitiated) {
            var meter = Meter()
            while let sample = box.value.1.copyNextSampleBuffer() {
                if cancel.isCancelled { box.value.0.cancelReading(); break }
                forEachChunk(of: sample) { pointer, count in meter.add(pointer, count: count) }
            }
            return meter.result()
        }.value
    }

    /// Scales a float PCM sample buffer in place.
    static func apply(gain: Float, to sample: CMSampleBuffer) {
        forEachChunk(of: sample) { pointer, count in
            for i in 0..<count { pointer[i] = max(-1, min(1, pointer[i] * gain)) }
        }
    }

    private static func forEachChunk(of sample: CMSampleBuffer, _ body: (UnsafeMutablePointer<Float>, Int) -> Void) {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let total = CMBlockBufferGetDataLength(block)
        var offset = 0
        while offset < total {
            var length = 0
            var pointer: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: offset, lengthAtOffsetOut: &length, totalLengthOut: nil,
                                              dataPointerOut: &pointer) == kCMBlockBufferNoErr, let pointer, length > 0 else { return }
            pointer.withMemoryRebound(to: Float.self, capacity: length / 4) { body($0, length / 4) }
            offset += length
        }
    }

    /// Streaming BS.1770 meter for interleaved stereo at 48 kHz.
    struct Meter {
        private struct Biquad {
            let b0, b1, b2, a1, a2: Double
            var z1 = 0.0, z2 = 0.0
            mutating func run(_ x: Double) -> Double {
                let y = b0 * x + z1
                z1 = b1 * x - a1 * y + z2
                z2 = b2 * x - a2 * y
                return y
            }
        }
        // K-weighting at 48 kHz: high shelf, then high pass.
        private static func kWeighting() -> [Biquad] {
            [Biquad(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285, a1: -1.69065929318241, a2: 0.73248077421585),
             Biquad(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621)]
        }
        private var filters = [kWeighting(), kWeighting()]
        private var channel = 0
        private var subBlockSum = 0.0
        private var subBlockFrames = 0
        /// Mean-square power of each 100 ms sub-block (both channels summed).
        private var subBlocks: [Double] = []
        private(set) var peak: Float = 0
        private static let framesPerSubBlock = 4800

        mutating func add(_ samples: UnsafeMutablePointer<Float>, count: Int) {
            for i in 0..<count {
                let x = samples[i]
                peak = max(peak, abs(x))
                var y = Double(x)
                y = filters[channel][0].run(y)
                y = filters[channel][1].run(y)
                subBlockSum += y * y
                channel ^= 1
                if channel == 0 {
                    subBlockFrames += 1
                    if subBlockFrames == Self.framesPerSubBlock {
                        subBlocks.append(subBlockSum / Double(Self.framesPerSubBlock))
                        subBlockSum = 0
                        subBlockFrames = 0
                    }
                }
            }
        }

        func result() -> Measurement {
            // 400 ms blocks with 75% overlap = four consecutive sub-blocks.
            guard subBlocks.count >= 4 else { return Measurement(integrated: -.infinity, peak: peak) }
            var blocks: [Double] = []
            for i in 3..<subBlocks.count {
                blocks.append((subBlocks[i - 3] + subBlocks[i - 2] + subBlocks[i - 1] + subBlocks[i]) / 4)
            }
            func lufs(_ power: Double) -> Double { -0.691 + 10 * log10(max(power, 1e-12)) }
            let absolute = blocks.filter { lufs($0) > -70 }
            guard !absolute.isEmpty else { return Measurement(integrated: -.infinity, peak: peak) }
            let relativeGate = lufs(absolute.reduce(0, +) / Double(absolute.count)) - 10
            let gated = absolute.filter { lufs($0) > relativeGate }
            let integrated = lufs(gated.reduce(0, +) / Double(max(1, gated.count)))
            return Measurement(integrated: integrated, peak: peak)
        }
    }
}
