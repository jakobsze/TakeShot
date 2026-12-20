import Foundation
import whisper

/// Speech to text with whisper.cpp, on this Mac. Returns words with their times.
enum WhisperTranscriber {
    enum WhisperError: LocalizedError {
        case model, failed
        var errorDescription: String? {
            switch self {
            case .model: return "The speech model couldn't be opened. Remove it in the Captions tab and download it again."
            case .failed: return "The speech couldn't be turned into text."
            }
        }
    }

    static let sampleRate = 16000
    /// True while the model is loaded. Leaving the app through `exit` then crashes inside
    /// whisper.cpp's Metal cleanup, see `AppDelegate.applicationWillTerminate`.
    private(set) static var isRunning = false

    /// "auto" or a Whisper language code.
    static var language: String { UserDefaults.standard.string(forKey: "captionLanguage") ?? "auto" }

    /// All languages Whisper knows, by name in the user's language.
    static let languages: [(code: String, name: String)] = (0...Int32(whisper_lang_max_id())).compactMap { id in
        guard let c = whisper_lang_str(id) else { return nil }
        let code = String(cString: c)
        if code == "yue" { return nil } // only the large models know Cantonese
        let fallback = whisper_lang_str_full(id).map { String(cString: $0).capitalized } ?? code
        let name = Locale.current.localizedString(forLanguageCode: code) ?? fallback
        return (code, name.prefix(1).uppercased() + name.dropFirst())
    }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

    /// Written without spaces between words.
    private static let unspaced: Set<String> = ["zh", "ja", "th", "lo", "my", "km", "bo"]

    struct Result {
        var words: [CaptionWord]
        var language: String
        /// What goes between words in a caption.
        var separator: String
    }

    /// `samples`: mono, 16 kHz. Blocks; call it off the main thread.
    static func transcribe(samples: [Float], language: String, progress: @escaping (Double) -> Void) throws -> Result {
        whisper_log_set({ _, _, _ in }, nil)
        isRunning = true
        defer { isRunning = false } // runs last, after the model is freed
        let chunks = try speechChunks(samples)
        guard !chunks.isEmpty else { return Result(words: [], language: language, separator: " ") }

        var cp = whisper_context_default_params()
        #if arch(arm64)
        cp.use_gpu = true
        #else
        cp.use_gpu = false // Metal on Intel Macs' GPUs is slow or wrong here.
        #endif
        // Word times come from where the model listens (DTW), which flash attention can't report.
        cp.flash_attn = false
        cp.dtw_token_timestamps = true
        cp.dtw_aheads_preset = WHISPER_AHEADS_SMALL
        guard let ctx = whisper_init_from_file_with_params(WhisperModel.path(WhisperModel.speech).path, cp) else { throw WhisperError.model }
        defer { whisper_free(ctx) }
        let threads = Int32(max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))

        var lang = language
        if lang == "auto" {
            // Listen to the longest stretch of speech: a short "OK" is easily taken for another language.
            let c = chunks.max { $0.count < $1.count }!
            lang = samples[c].withUnsafeBufferPointer { p in
                guard whisper_pcm_to_mel(ctx, p.baseAddress, Int32(p.count), threads) == 0 else { return "en" }
                let id = whisper_lang_auto_detect(ctx, 0, threads, nil)
                return id >= 0 ? String(cString: whisper_lang_str(id)) : "en"
            }
        }
        let spaced = !unspaced.contains(lang)
        let energy = Energy(samples)
        var words: [CaptionWord] = []
        let total = Double(chunks.reduce(0) { $0 + $1.count })
        var done = 0.0
        for c in chunks {
            try Task.checkCancellation()
            var audio = Array(samples[c])
            // Whisper ignores clips shorter than a second.
            if audio.count < sampleRate * 3 / 2 { audio += [Float](repeating: 0, count: sampleRate * 3 / 2 - audio.count) }
            var p = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH)
            p.n_threads = threads
            p.beam_search.beam_size = 5
            p.no_context = true
            p.suppress_nst = true
            p.print_progress = false
            p.print_realtime = false
            p.print_timestamps = false
            p.token_timestamps = true
            let ok = lang.withCString { l -> Bool in
                p.language = l
                return audio.withUnsafeBufferPointer { whisper_full(ctx, p, $0.baseAddress, Int32($0.count)) == 0 }
            }
            guard ok else { throw WhisperError.failed }
            let start = Double(c.lowerBound) / Double(sampleRate), end = Double(c.upperBound) / Double(sampleRate)
            words += timedWords(ctx, spaced: spaced, from: start, to: end, energy: energy)
            done += Double(c.count)
            progress(done / total)
        }
        return Result(words: words, language: lang, separator: spaced ? " " : "")
    }

    /// Stretches with speech, each at most one Whisper window (30 s), as sample ranges.
    private static func speechChunks(_ samples: [Float]) throws -> [Range<Int>] {
        var cp = whisper_vad_default_context_params()
        cp.use_gpu = false
        guard let vad = whisper_vad_init_from_file_with_params(WhisperModel.path(WhisperModel.voice).path, cp) else { throw WhisperError.model }
        defer { whisper_vad_free(vad) }
        var p = whisper_vad_default_params()
        p.min_silence_duration_ms = 200
        p.speech_pad_ms = 120
        p.max_speech_duration_s = 27
        guard let segs = samples.withUnsafeBufferPointer({ whisper_vad_segments_from_samples(vad, p, $0.baseAddress, Int32($0.count)) })
        else { throw WhisperError.failed }
        defer { whisper_vad_free_segments(segs) }
        var out: [Range<Int>] = []
        for i in 0..<whisper_vad_segments_n_segments(segs) {
            let a = max(0, Int(whisper_vad_segments_get_segment_t0(segs, i) * Float(sampleRate) / 100))
            let b = min(samples.count, Int(whisper_vad_segments_get_segment_t1(segs, i) * Float(sampleRate) / 100))
            guard b > a else { continue }
            // Sentences stay together (context makes the text better), long silences don't.
            if let last = out.last, a - last.upperBound < sampleRate * 3 / 2, b - last.lowerBound <= sampleRate * 28 {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, b)
            } else {
                out.append(max(a, out.last?.upperBound ?? 0)..<b)
            }
        }
        return out.filter { !$0.isEmpty }
    }

    /// The words of the last `whisper_full` call, which heard the audio `from`...`to` (seconds).
    private static func timedWords(_ ctx: OpaquePointer, spaced: Bool, from: Double, to: Double, energy: Energy) -> [CaptionWord] {
        // Tokens are pieces of words and even of letters ("ł" can be two), so collect bytes.
        // Whisper reports when a token has been heard, so it starts where the one before ended.
        struct Piece { var bytes: [UInt8]; var start: Double; var end: Double }
        var heard = from
        var pieces: [Piece] = []
        let eot = whisper_token_eot(ctx)
        for s in 0..<whisper_full_n_segments(ctx) {
            var newSegment = true
            for i in 0..<whisper_full_n_tokens(ctx, s) {
                let d = whisper_full_get_token_data(ctx, s, i)
                guard d.id < eot, let c = whisper_full_get_token_text(ctx, s, i) else { continue }
                let bytes = Array(UnsafeBufferPointer(start: UnsafeRawPointer(c).assumingMemoryBound(to: UInt8.self), count: strlen(c)))
                guard !bytes.isEmpty else { continue }
                let t = max(heard, from + Double(d.t_dtw >= 0 ? d.t_dtw : d.t1) / 100)
                defer { heard = t }
                let complete = pieces.last.map { String(validatingUTF8: $0.bytes.map { CChar(bitPattern: $0) } + [0]) != nil } ?? true
                let begins = spaced ? bytes[0] == 0x20 : complete
                if newSegment || begins {
                    pieces.append(Piece(bytes: bytes, start: heard, end: t))
                } else {
                    pieces[pieces.count - 1].bytes += bytes
                    pieces[pieces.count - 1].end = t
                }
                newSegment = false
            }
        }
        var words: [(text: String, start: Double, end: Double)] = []
        for p in pieces {
            let text = String(decoding: p.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            // Punctuation on its own belongs to the word before.
            if !text.contains(where: { $0.isLetter || $0.isNumber }), !words.isEmpty {
                words[words.count - 1].text += (spaced && text == "-" ? " " : "") + text
                words[words.count - 1].end = p.end
            } else {
                words.append((text, p.start, p.end))
            }
        }
        guard !words.isEmpty else { return [] }

        // Put each border between two words at the quietest moment near where the model heard it;
        // with a real pause there, the first word ends where it starts and the next begins where it ends.
        var starts = [Double](repeating: 0, count: words.count), ends = starts
        starts[0] = energy.soundStart(after: from, before: max(from, words[0].end - 0.05))
        for i in 1..<max(1, words.count) {
            let low = starts[i - 1] + 0.03
            // The reported times run about 50 ms early for starts, in every language tried.
            let gap = energy.border(near: max(low, words[i].start + 0.05), after: low, before: max(low, words[i].end))
            ends[i - 1] = gap.lowerBound
            starts[i] = gap.upperBound
        }
        ends[words.count - 1] = energy.soundEnd(before: to, after: starts[words.count - 1])
        return words.indices.map {
            CaptionWord(start: starts[$0], end: max(ends[$0], starts[$0] + 0.03), text: words[$0].text)
        }
    }

    /// Loudness in 5 ms steps, for placing word borders.
    struct Energy {
        static let step = 0.005
        private let db: [Float]
        private let quiet: Float

        init(_ x: [Float]) {
            let hop = Int(Double(sampleRate) * Self.step), half = hop
            var out = [Float](repeating: -90, count: x.count / hop + 1)
            for i in out.indices {
                let a = max(0, i * hop - half), b = min(x.count, i * hop + half)
                guard b > a else { continue }
                var sum: Float = 0
                for j in a..<b { sum += x[j] * x[j] }
                out[i] = max(-90, 10 * log10(sum / Float(b - a) + 1e-9))
            }
            db = out
            // Between the room's noise and the voice.
            let sorted = out.sorted()
            let floor = sorted[sorted.count / 10], loud = sorted[min(sorted.count - 1, sorted.count * 95 / 100)]
            quiet = max(floor + 6, loud - 32)
        }

        private func index(_ t: Double) -> Int { min(db.count - 1, max(0, Int((t / Self.step).rounded()))) }

        /// The gap between two words: a pause, or a single quietest moment.
        func border(near t: Double, after: Double, before: Double) -> ClosedRange<Double> {
            let lo = index(max(after, t - 0.1)), hi = max(lo, index(min(before, t + 0.1))), mid = Double(index(t))
            var best = lo
            var bestScore = Float.infinity
            for i in lo...hi {
                // Prefer the moment the model gave when two are about as quiet.
                let score = db[i] + Float(abs(Double(i) - mid)) * 0.25
                if score < bestScore { bestScore = score; best = i }
            }
            guard db[best] < quiet else { return Double(best) * Self.step...Double(best) * Self.step }
            var a = best, b = best
            let first = index(after), last = index(before)
            while a > first, db[a - 1] < quiet { a -= 1 }
            while b < last, db[b + 1] < quiet { b += 1 }
            // A short dip is the closure of a "p" or "t", part of the next word.
            if Double(b - a) * Self.step < 0.05 { return Double(a) * Self.step...Double(a) * Self.step }
            return Double(a) * Self.step...Double(b) * Self.step
        }

        func soundStart(after: Double, before: Double) -> Double {
            var i = index(after)
            let end = index(before)
            while i < end, db[i] < quiet { i += 1 }
            return Double(i) * Self.step
        }

        func soundEnd(before: Double, after: Double) -> Double {
            var i = index(before)
            let end = index(after)
            while i > end, db[i] < quiet { i -= 1 }
            return Double(i) * Self.step
        }
    }
}
