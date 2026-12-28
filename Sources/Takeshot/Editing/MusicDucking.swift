import Foundation

/// Lowers the background music while someone speaks.
enum MusicDucking {
    /// The music is down when the speech starts, stays down over short pauses and comes back gently.
    static let down = 0.3, hold = 0.35, up = 0.8
    /// Shorter pauses than this keep the music down, so it doesn't pump between sentences.
    static let shortestPause = 1.8

    /// Where someone speaks, in the peaks' own time (`AudioTools.peaksPerSecond` values a second).
    /// The threshold follows the recording: quiet microphones and noisy rooms both work.
    static func speech(peaks: [Float]) -> [ClosedRange<Double>] {
        let rate = AudioTools.peaksPerSecond
        let db = peaks.map { 20 * log10(max(Double($0), 1e-6)) }
        // Leaves out digital silence (a mic that started late, cuts).
        let heard = db.filter { $0 > -90 }.sorted()
        guard heard.count > 10 else { return [] }
        let floor = heard[heard.count / 10], loud = heard[heard.count * 95 / 100]
        guard loud > -50 else { return [] }
        // Even sound from start to end: talking without a pause when it is loud, room noise when it isn't.
        if loud - floor < 9, loud < -30 { return [] }
        let threshold = max(-55, min(floor + max(8, (loud - floor) * 0.35), loud - 6))
        // Speech is loud for most of a quarter second; a mouse click or a key press isn't.
        let half = Int(rate * 0.12)
        var above = [Int](repeating: 0, count: db.count + 1)
        for i in db.indices { above[i + 1] = above[i] + (db[i] > threshold ? 1 : 0) }
        var result: [ClosedRange<Double>] = []
        var start: Int?
        for i in 0...db.count {
            let a = max(0, i - half), b = min(db.count, i + half + 1)
            let on = i < db.count && Double(above[b] - above[a]) >= Double(b - a) * 0.5
            if on, start == nil { start = i }
            if !on, let s = start {
                if i - s >= Int(rate * 0.16) { result.append(Double(s) / rate...Double(i) / rate) }
                start = nil
            }
        }
        return result
    }

    /// Speech in the edited video: cuts, speed and muted clips applied, short pauses closed.
    /// `offset` is where the audio file starts in source time.
    static func outputSpans(_ speech: [ClosedRange<Double>], offset: Double, map: ClipMap) -> [ClosedRange<Double>] {
        var spans: [ClosedRange<Double>] = []
        for entry in map.entries where entry.clip.volume > 0.001 {
            let clip = entry.clip
            for s in speech {
                let a = max(clip.sourceStart, s.lowerBound + offset), b = min(clip.sourceEnd, s.upperBound + offset)
                guard b - a > 0.02 else { continue }
                spans.append(entry.outputStart + (a - clip.sourceStart) / clip.speed...entry.outputStart + (b - clip.sourceStart) / clip.speed)
            }
        }
        var merged: [ClosedRange<Double>] = []
        for s in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, s.lowerBound - last.upperBound < shortestPause {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, s.upperBound)
            } else {
                merged.append(s)
            }
        }
        return merged
    }

    /// The music's level over the video as points joined by straight lines: 1 is its full volume,
    /// `low` its volume under speech. Ends with a fade-out of `fade` seconds.
    static func envelope(spans: [ClosedRange<Double>], low: Double, duration: Double, fade: Double) -> [(t: Double, level: Double)] {
        // How far down the music is at a time (0 = not at all).
        func depth(_ t: Double) -> Double {
            spans.map { s in
                if t < s.lowerBound { return max(0, 1 - (s.lowerBound - t) / down) }
                return min(1, max(0, 1 - (t - s.upperBound - hold) / up))
            }.max() ?? 0
        }
        let fadeStart = duration - fade
        var times: [Double] = [0, fadeStart, duration]
        for s in spans { times += [s.lowerBound - down, s.lowerBound, s.upperBound + hold, s.upperBound + hold + up] }
        // Two slopes at once aren't a straight line: follow them in small steps during the fade.
        if !spans.isEmpty, fade > 0 { times += stride(from: fadeStart, to: duration, by: 0.1) }
        var points: [(t: Double, level: Double)] = []
        for t in times.sorted() where t >= 0 && t <= duration {
            if let last = points.last, t - last.t < 0.002 { continue }
            let out = fade > 0 && t > fadeStart ? max(0, (duration - t) / fade) : 1
            points.append((t, (1 - depth(t) * (1 - low)) * out))
        }
        if let last = points.last, duration - last.t < 0.002, fade > 0 { points[points.count - 1].level = 0 }
        return points
    }

    /// Speech that lowers the music, in output time: the microphone, or the recording's own sound without one.
    static func spans(state: RenderState) async -> [ClosedRange<Double>] {
        let project = state.project, style = project.style
        let url: URL, offset: Double
        if let mic = project.micSource, !style.muteMicrophone, style.microphoneVolume > 0.001 {
            url = state.folder.appendingPathComponent(mic.fileName)
            offset = mic.offset
        } else if project.hasSystemAudio, !style.muteSystemAudio, style.systemAudioVolume > 0.001 {
            url = state.folder.appendingPathComponent(project.screenFileName)
            offset = 0
        } else {
            return []
        }
        return outputSpans(await SpeechCache.shared.speech(url), offset: offset, map: state.clipMap)
    }
}

/// Remembers where the speech is in a file: the composition is rebuilt on every edit, and reading an hour of sound takes seconds.
private actor SpeechCache {
    static let shared = SpeechCache()
    private var found: [String: Task<[ClosedRange<Double>], Never>] = [:]

    func speech(_ url: URL) async -> [ClosedRange<Double>] {
        let info = try? FileManager.default.attributesOfItem(atPath: url.path)
        let key = "\(url.path)|\(info?[.size] ?? 0)|\((info?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        if let task = found[key] { return await task.value }
        let task = Task.detached(priority: .userInitiated) { MusicDucking.speech(peaks: await AudioTools.peaks(url: url)) }
        if found.count > 20 { found.removeAll() }
        found[key] = task
        return await task.value
    }
}
