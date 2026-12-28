import AVFoundation
import CoreImage
import CoreMediaIO
import Foundation

/// An iPhone or iPad connected by cable.
struct PhoneDevice: Identifiable, Equatable {
    /// `AVCaptureDevice.uniqueID`.
    var id: String
    var name: String
}

/// Finds iPhones and iPads whose screen can be recorded. macOS shows one as a capture device once
/// it is connected by cable, unlocked and trusts this Mac, and only to apps that ask for it.
enum PhoneDevices {
    /// macOS keeps phone screens out of an app's device list until this is set. A connected phone
    /// then appears after a moment, announced by `AVCaptureDevice.wasConnectedNotification`.
    static let enable: Void = {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var allow: UInt32 = 1
        let status = CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &allow)
        if status != 0 { NSLog("PhoneDevices: phone screens can't be turned on (\(status))") }
    }()

    static func available() -> [PhoneDevice] {
        _ = enable
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) { types = [.external] } else { types = [.externalUnknown] }
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .muxed, position: .unspecified).devices
        let phones = found.filter(isPhoneScreen).map { PhoneDevice(id: $0.uniqueID, name: $0.localizedName) }
        return FakePhone.isOn ? phones + [FakePhone.device] : phones
    }

    /// Other devices, such as old camcorders, also give picture and sound together.
    static func isPhoneScreen(_ device: AVCaptureDevice) -> Bool {
        device.hasMediaType(.muxed) && device.modelID == "iOS Device"
    }
}

/// What `RecordingSession` needs from the thing that writes screen.mov.
protocol ScreenRecorder: AnyObject {
    /// Host time (CACurrentMediaTime base, seconds) of the first frame written.
    var firstFramePTSSeconds: Double? { get }
    var hasAudio: Bool { get }
    func pause()
    func resume()
    func stop() async throws
    func cancel() async
}

/// Records the screen (and sound) of a connected iPhone or iPad. The connection is opened before the
/// countdown (`open`), as the first picture can take seconds; `start` then begins at once.
final class PhoneCaptureEngine: NSObject, ScreenRecorder, @unchecked Sendable {
    enum PhoneError: LocalizedError {
        case notConnected(String), refused(String), noPicture(String), notSaved

        var errorDescription: String? {
            switch self {
            case .notConnected(let name): return "“\(name)” isn't connected."
            case .refused(let name): return "“\(name)” can't be recorded right now."
            case .noPicture(let name): return "No picture came from “\(name)”."
            case .notSaved: return "The recording of the iPhone couldn't be saved."
            }
        }
        var recoverySuggestion: String? {
            switch self {
            case .notConnected: return PhoneCaptureEngine.connectHelp
            case .refused: return "Another app may be using it. Close that app, or unplug the cable and plug it in again."
            case .noPicture: return "Unlock it and keep its screen on. If it asks whether to trust this Mac, tap Trust, then try again."
            case .notSaved: return "Check that there is free space on your Mac and try again."
            }
        }
    }

    static let connectHelp = "Connect it to this Mac with a cable, unlock it and tap Trust if it asks. It can take a few seconds to appear."

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "phone.session.queue")
    private let dataQueue = DispatchQueue(label: "phone.data.queue", qos: .userInitiated)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var observers: [NSObjectProtocol] = []
    private var fake: FakePhone?

    // Only touched on dataQueue.
    private var movie: PhoneMovieWriter?
    private var latest: CVPixelBuffer?
    private var lost = false

    /// Called once, on the main queue, when the phone is unplugged or stops sending.
    var onLost: (() -> Void)?

    private(set) var firstFramePTSSeconds: Double?
    private(set) var hasAudio = false
    /// The size of the video, known once `start` has returned.
    private(set) var videoSize: CGSize = .zero

    /// Connects to the phone and waits for its first picture.
    func open(_ device: PhoneDevice, sound: Bool) async throws {
        if device == FakePhone.device {
            let fake = FakePhone(sound: sound, queue: dataQueue) { [weak self] in self?.received($0, isVideo: $1, clock: nil) } unplugged: { [weak self] in self?.phoneLost() }
            self.fake = fake
            fake.start()
        } else {
            guard let phone = AVCaptureDevice(uniqueID: device.id) else { throw PhoneError.notConnected(device.name) }
            let ready = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                sessionQueue.async { done.resume(returning: self.connect(phone, sound: sound)) }
            }
            guard ready else { close(); throw PhoneError.refused(device.name) }
        }
        // A phone that has to wake up, or was used a moment ago, takes longer.
        for _ in 0..<150 {
            let (hasPicture, isLost) = dataQueue.sync { (latest != nil, lost) }
            if hasPicture { return }
            if isLost { close(); throw PhoneError.notConnected(device.name) }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        close()
        throw PhoneError.noPicture(device.name)
    }

    private func connect(_ phone: AVCaptureDevice, sound: Bool) -> Bool {
        guard let input = try? AVCaptureDeviceInput(device: phone) else { return false }
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(videoOutput) else { session.commitConfiguration(); return false }
        session.addInput(input)
        videoOutput.alwaysDiscardsLateVideoFrames = false
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.setSampleBufferDelegate(self, queue: dataQueue)
        session.addOutput(videoOutput)
        if sound, session.canAddOutput(audioOutput) {
            audioOutput.audioSettings = PhoneMovieWriter.pcm
            audioOutput.setSampleBufferDelegate(self, queue: dataQueue)
            session.addOutput(audioOutput)
        }
        session.commitConfiguration()

        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] note in
                guard (note.object as? AVCaptureDevice)?.uniqueID == phone.uniqueID else { return }
                self?.dataQueue.async { self?.phoneLost() }
            },
            center.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: nil) { [weak self] note in
                NSLog("PhoneCaptureEngine: session error \(String(describing: note.userInfo?[AVCaptureSessionErrorKey]))")
                self?.dataQueue.async { self?.phoneLost() }
            },
        ]
        session.startRunning()
        let ports = input.ports.map { "\($0.mediaType.rawValue)\($0.isEnabled ? "" : " off")" }.joined(separator: ",")
        NSLog("PhoneCaptureEngine: running=\(session.isRunning) suspended=\(phone.isSuspended) inUse=\(phone.isInUseByAnotherApplication) ports=\(ports) video=\(videoOutput.connections.map { $0.isActive }) sound=\(audioOutput.connections.map { $0.isActive }) formats=\(phone.formats.count)")
        return session.isRunning
    }

    /// On dataQueue.
    private func phoneLost() {
        guard !lost else { return }
        lost = true
        NSLog("PhoneCaptureEngine: the phone was disconnected")
        DispatchQueue.main.async { self.onLost?() }
    }

    /// Begins writing with the picture that is on the phone now.
    func start(outputURL: URL, sound: Bool, highQuality: Bool) throws {
        try dataQueue.sync {
            guard let latest, let movie = PhoneMovieWriter(url: outputURL, first: latest, at: Self.now, sound: sound, highQuality: highQuality) else {
                throw PhoneError.notSaved
            }
            self.movie = movie
            firstFramePTSSeconds = CMTimeGetSeconds(movie.start)
            hasAudio = sound
            videoSize = movie.size
        }
    }

    func pause() { dataQueue.sync { movie?.pause(at: Self.now) } }
    func resume() { dataQueue.sync { movie?.resume(at: Self.now, latest: latest) } }

    func stop() async throws {
        let movie = dataQueue.sync { () -> PhoneMovieWriter? in
            defer { self.movie = nil }
            self.movie?.close(at: Self.now)
            return self.movie
        }
        close()
        guard let movie, await movie.finish() else { throw PhoneError.notSaved }
    }

    func cancel() async {
        dataQueue.sync {
            movie?.discard()
            movie = nil
        }
        close()
    }

    /// Lets go of the phone, which then stops showing that it is being recorded.
    private func close() {
        onLost = nil
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        fake?.stop()
        fake = nil
        sessionQueue.async { [self] in
            if session.isRunning { session.stopRunning() }
            for input in session.inputs { session.removeInput(input) }
            for output in session.outputs { session.removeOutput(output) }
        }
        dataQueue.async { [self] in latest = nil }
    }

    private static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    /// On dataQueue.
    private func received(_ sample: CMSampleBuffer, isVideo: Bool, clock: CMClock?) {
        guard CMSampleBufferDataIsReady(sample) else { return }
        let time = WebcamCaptureEngine.hostPTS(CMSampleBufferGetPresentationTimeStamp(sample), clock: clock)
        if isVideo {
            guard let picture = CMSampleBufferGetImageBuffer(sample) else { return }
            latest = picture
            movie?.append(picture, at: time)
        } else {
            movie?.append(sound: sample, at: time)
        }
    }
}

extension PhoneCaptureEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        received(sampleBuffer, isVideo: output === videoOutput, clock: session.synchronizationClock)
    }
}

/// Writes a phone's pictures and sound to a movie. A phone only sends pictures while its screen
/// changes, and turning it changes their size; the movie keeps the size of the first one, and later
/// pictures of another size are fitted inside it. Not thread-safe.
final class PhoneMovieWriter {
    static let pcm: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 48000,
        AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: false,
    ]

    let start: CMTime
    let size: CGSize
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pictures: AVAssetWriterInputPixelBufferAdaptor
    private let audio: AVAssetWriterInput?
    // No colour conversion: only the shape changes, the colour tags are copied over.
    private let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
    private var last: CVPixelBuffer
    private var lastPictureTime = CMTime.invalid
    private var lastSoundTime = CMTime.invalid
    private var pausedAt: CMTime?
    private var pausedTotal = CMTime.zero
    private(set) var written = 0
    private(set) var dropped = 0

    init?(url: URL, first: CVPixelBuffer, at time: CMTime, sound: Bool, highQuality: Bool) {
        // Encoders need even sizes; an iPhone's width is often odd.
        let width = CVPixelBufferGetWidth(first) / 2 * 2, height = CVPixelBufferGetHeight(first) / 2 * 2
        guard width > 0, height > 0, let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return nil }
        // Fragments keep the file readable if the app stops mid-take.
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        let hevc = highQuality && ScreenCaptureEngine.hevcAvailable
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: VideoColor.rec709,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(8_000_000, Int(Double(width * height * 60) * 0.12)),
                AVVideoExpectedSourceFrameRateKey: 60,
                AVVideoMaxKeyFrameIntervalKey: 120,
            ],
        ])
        video.expectsMediaDataInRealTime = true
        pictures = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        guard writer.canAdd(video) else { return nil }
        writer.add(video)
        var audio: AVAssetWriterInput?
        if sound {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 48000,
                AVEncoderBitRateKey: 192_000,
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { return nil }
            writer.add(input)
            audio = input
        }
        self.audio = audio
        self.writer = writer
        size = CGSize(width: width, height: height)
        start = time
        last = first
        guard writer.startWriting() else {
            NSLog("PhoneMovieWriter: can't write \(String(describing: writer.error))")
            return nil
        }
        writer.startSession(atSourceTime: time)
        write(first, at: time)
    }

    func append(_ picture: CVPixelBuffer, at time: CMTime) {
        last = picture
        guard pausedAt == nil else { return }
        write(picture, at: CMTimeSubtract(time, pausedTotal))
    }

    func append(sound: CMSampleBuffer, at time: CMTime) {
        let time = CMTimeSubtract(time, pausedTotal)
        guard pausedAt == nil, let audio, writer.status == .writing, CMTimeCompare(time, start) >= 0,
              !lastSoundTime.isValid || CMTimeCompare(time, lastSoundTime) > 0, audio.isReadyForMoreMediaData,
              let shifted = WebcamCaptureEngine.retimed(sound, by: CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sound), time)) else { return }
        if audio.append(shifted) { lastSoundTime = time }
    }

    func pause(at time: CMTime) {
        if pausedAt == nil { pausedAt = time }
    }

    /// The screen may have changed while paused, and nothing new comes until it changes again.
    func resume(at time: CMTime, latest: CVPixelBuffer?) {
        guard let from = pausedAt else { return }
        pausedTotal = CMTimeAdd(pausedTotal, CMTimeSubtract(time, from))
        pausedAt = nil
        append(latest ?? last, at: time)
    }

    /// Repeats the last picture at the end, so a still ending isn't cut off.
    func close(at time: CMTime) {
        let end = CMTimeSubtract(pausedAt ?? time, pausedTotal)
        for _ in 0..<50 where !video.isReadyForMoreMediaData { usleep(10_000) }
        write(last, at: CMTimeSubtract(end, CMTime(value: 1, timescale: 60)))
        video.markAsFinished()
        audio?.markAsFinished()
        // Without an end, the last picture is given as long as the one before it: seconds, on a still screen.
        if writer.status == .writing { writer.endSession(atSourceTime: end) }
    }

    func finish() async -> Bool {
        guard writer.status == .writing else {
            NSLog("PhoneMovieWriter: failed \(String(describing: writer.error))")
            return false
        }
        await writer.finishWriting()
        NSLog("PhoneMovieWriter: finished status=\(writer.status.rawValue) \(Int(size.width))x\(Int(size.height)) pictures=\(written) dropped=\(dropped) error=\(String(describing: writer.error))")
        return writer.status == .completed
    }

    func discard() {
        writer.cancelWriting()
        try? FileManager.default.removeItem(at: writer.outputURL)
    }

    private func write(_ picture: CVPixelBuffer, at time: CMTime) {
        guard writer.status == .writing, !lastPictureTime.isValid || CMTimeCompare(time, lastPictureTime) > 0 else { return }
        guard video.isReadyForMoreMediaData, let fitted = fit(picture), pictures.append(fitted, withPresentationTime: time) else {
            dropped += 1
            return
        }
        written += 1
        lastPictureTime = time
    }

    private func fit(_ picture: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CGFloat(CVPixelBufferGetWidth(picture)), h = CGFloat(CVPixelBufferGetHeight(picture))
        if w == size.width, h == size.height, CVPixelBufferGetPixelFormatType(picture) == kCVPixelFormatType_32BGRA { return picture }
        guard let pool = pictures.pixelBufferPool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out else { return nil }
        let canvas = CGRect(origin: .zero, size: size)
        var image = CIImage(cvPixelBuffer: picture, options: [.colorSpace: NSNull()])
        // One pixel more is the odd size being cut to an even one: no scaling, so it stays sharp.
        if w - size.width > 1 || h - size.height > 1 || w < size.width || h < size.height {
            let scale = min(size.width / w, size.height / h)
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
                .transformed(by: CGAffineTransform(translationX: ((size.width - w * scale) / 2).rounded(), y: ((size.height - h * scale) / 2).rounded()))
        }
        context.render(image.composited(over: CIImage(color: .black)).cropped(to: canvas), to: out, bounds: canvas, colorSpace: nil)
        CVBufferRemoveAllAttachments(out)
        CVBufferPropagateAttachments(picture, out)
        return out
    }
}

/// Dev hook `TAKESHOT_TEST_PHONE=1`: a pretend iPhone, to test the pill, the recorder and the project
/// without one. It shows moving stripes, is turned on its side after 5 s and back after 7 s, then
/// stays still. `TAKESHOT_TEST_PHONE_UNPLUG=<s>` pulls its cable. Its sound is a quiet tone.
final class FakePhone: @unchecked Sendable {
    static let device = PhoneDevice(id: "takeshot-test-phone", name: "Test iPhone")
    static let isOn = ProcessInfo.processInfo.environment["TAKESHOT_TEST_PHONE"] == "1"

    private let sound: Bool
    private let queue: DispatchQueue
    private let send: (CMSampleBuffer, Bool) -> Void
    private let unplugged: () -> Void
    private var timer: DispatchSourceTimer?
    private var tick = 0
    private var soundFrames = 0
    private let context = CIContext()

    init(sound: Bool, queue: DispatchQueue, send: @escaping (CMSampleBuffer, Bool) -> Void, unplugged: @escaping () -> Void) {
        self.sound = sound
        self.queue = queue
        self.send = send
        self.unplugged = unplugged
    }

    func start() {
        let began = CMClockGetTime(CMClockGetHostTimeClock())
        let unplugAt = ProcessInfo.processInfo.environment["TAKESHOT_TEST_PHONE_UNPLUG"].flatMap(Double.init)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.3, repeating: 1.0 / 30)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            let t = CMTimeGetSeconds(CMTimeSubtract(now, began))
            if let unplugAt, t > unplugAt { self.stop(); self.unplugged(); return }
            if self.sound { self.sendTone(from: began, until: t) }
            // Still from 9 s on, like a phone nobody touches.
            if t < 9, let picture = self.picture(turned: t > 5 && t < 7) { self.send(picture, at: now) }
            self.tick += 1
        }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func send(_ picture: CVPixelBuffer, at time: CMTime) {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: picture, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard let format else { return }
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: picture, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        if let sample { send(sample, true) }
    }

    private func picture(turned: Bool) -> CVPixelBuffer? {
        let size = turned ? CGSize(width: 2556, height: 1179) : CGSize(width: 1179, height: 2556)
        var out: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary, &out)
        guard let out else { return nil }
        let bounds = CGRect(origin: .zero, size: size)
        let back = CIImage(color: turned ? CIColor(red: 0.1, green: 0.5, blue: 0.2) : CIColor(red: 0.15, green: 0.25, blue: 0.7)).cropped(to: bounds)
        let bar = CIImage(color: CIColor(red: 1, green: 0.8, blue: 0.1))
            .cropped(to: CGRect(x: 100, y: CGFloat(tick * 24 % Int(size.height - 200)), width: size.width - 200, height: 200))
        context.render(bar.composited(over: back), to: out)
        return out
    }

    private func sendTone(from began: CMTime, until t: Double) {
        let rate = 48000.0
        let count = Int(t * rate) - soundFrames
        guard count > 0, let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        guard let data = buffer.floatChannelData?[0] else { return }
        for i in 0..<count {
            let v = Float(sin(Double(soundFrames + i) / rate * 440 * 2 * .pi) * 0.1)
            data[i * 2] = v
            data[i * 2 + 1] = v
        }
        let time = CMTimeAdd(began, CMTime(value: CMTimeValue(soundFrames), timescale: 48000))
        soundFrames += count
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format.formatDescription, sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                             sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        guard let sample, CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                         flags: 0, bufferList: buffer.audioBufferList) == noErr else { return }
        send(sample, false)
    }
}
