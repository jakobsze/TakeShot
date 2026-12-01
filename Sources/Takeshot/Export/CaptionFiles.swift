import Foundation

/// SRT and WebVTT subtitle files from the project's captions, in output
/// (edited) time: captions inside cuts are dropped, the rest follow speed
/// changes.
enum CaptionFiles {
    struct Cue {
        var start: Double
        var end: Double
        var text: String
    }

    static func cues(state: RenderState) -> [Cue] {
        let map = state.clipMap
        return state.project.captions.sorted { $0.start < $1.start }.compactMap { caption in
            let a = map.outputTimeClamped(atSource: caption.start)
            let b = map.outputTimeClamped(atSource: caption.end)
            let text = caption.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard b - a > 0.05, !text.isEmpty else { return nil }
            return Cue(start: a, end: b, text: text)
        }
    }

    static func text(_ cues: [Cue], format: CaptionFileFormat) -> String {
        switch format {
        case .none:
            return ""
        case .srt:
            return cues.enumerated().map { i, cue in
                "\(i + 1)\n\(stamp(cue.start, separator: ",")) --> \(stamp(cue.end, separator: ","))\n\(cue.text)\n"
            }.joined(separator: "\n")
        case .vtt:
            return "WEBVTT\n\n" + cues.map { cue in
                "\(stamp(cue.start, separator: ".")) --> \(stamp(cue.end, separator: "."))\n\(cue.text)\n"
            }.joined(separator: "\n")
        }
    }

    /// Writes the file next to `video` (same name, .srt/.vtt). Returns its URL.
    @discardableResult
    static func write(state: RenderState, format: CaptionFileFormat, nextTo video: URL) throws -> URL? {
        guard format != .none else { return nil }
        let url = video.deletingPathExtension().appendingPathExtension(format.rawValue)
        try text(cues(state: state), format: format).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    enum ParseError: LocalizedError {
        case noCues
        var errorDescription: String? { "No captions found. Choose an SRT or WebVTT (.vtt) file." }
    }

    /// Reads SRT or WebVTT: every block with a "start --> end" line. Formatting
    /// tags (<i>, <v Name>, {\an8}…) are removed and lines joined with spaces.
    static func parse(_ text: String) throws -> [Cue] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var cues: [Cue] = []
        for block in normalized.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let i = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[i].components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = seconds(parts[0]),
                  let end = seconds(parts[1].split(separator: " ", omittingEmptySubsequences: true).first.map(String.init) ?? "") else { continue }
            let body = lines[(i + 1)...]
                .map { $0.replacingOccurrences(of: "<[^>]*>|\\{[^}]*\\}", with: "", options: .regularExpression) }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            guard end > start, !body.isEmpty else { continue }
            cues.append(Cue(start: start, end: end, text: body))
        }
        guard !cues.isEmpty else { throw ParseError.noCues }
        return cues.sorted { $0.start < $1.start }
    }

    /// "01:02:03,450", "02:03.450" or "3.45" → seconds.
    static func seconds(_ stamp: String) -> Double? {
        let parts = stamp.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0.0
        for part in parts {
            guard let v = Double(part) else { return nil }
            total = total * 60 + v
        }
        return total
    }

    /// 00:01:02,345 (SRT) or 00:01:02.345 (WebVTT).
    static func stamp(_ t: Double, separator: String) -> String {
        let ms = Int((max(0, t) * 1000).rounded())
        return String(format: "%02d:%02d:%02d%@%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, separator, ms % 1000)
    }
}
