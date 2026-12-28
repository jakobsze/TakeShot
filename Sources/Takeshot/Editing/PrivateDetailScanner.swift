import AVFoundation
import CoreImage
import Vision

/// One private detail found in a recording, with every place and time it can be seen.
struct PrivateFinding: Identifiable {
    struct Span: Equatable {
        /// Normalized, top-left origin, like a mask.
        var rect: CGRect
        var start: Double
        var end: Double
    }
    let id = UUID()
    let kind: PrivateKind
    let text: String
    let spans: [Span]
    /// The place where it stays the longest, with a little around it.
    let picture: CGImage?
}

/// Reads the text in a recording on this Mac (Vision) and finds private details in it.
///
/// Looks at a frame every 0.2 s and reads only those whose picture changed. A detail is followed
/// from frame to frame. Where the exact moment or place isn't known (it appears between two
/// frames, it moves), the cover is made longer and bigger rather than too small.
enum PrivateDetailScanner {
    static let step = 0.2

    struct Line: @unchecked Sendable {
        let text: String
        let box: CGRect
        /// Knows where each part of the text is.
        var recognized: VNRecognizedText?

        func box(of range: Range<String.Index>) -> CGRect {
            (try? recognized?.boundingBox(for: range)).map { PrivateDetailScanner.flipped($0.boundingBox) } ?? box
        }
    }
    struct Detail {
        let kind: PrivateKind
        let text: String
        let box: CGRect
    }
    /// What could be read from `start` until `end`, while the picture stayed the same.
    struct Reading {
        var start: Double
        var end: Double
        var lines: [Line] = []
        var details: [Detail] = []
    }

    static func scan(url: URL, duration: Double, progress: @escaping @Sendable (Double) -> Void) async throws -> [PrivateFinding] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return [] }
        let first = CMTimeGetSeconds(try await track.load(.timeRange).start)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        defer { reader.cancelReading() }

        var readings: [Reading] = []
        // Reading text takes far longer than reading frames; three at a time keeps the Mac usable.
        try await withThrowingTaskGroup(of: (Int, [Line], [Detail]).self) { group in
            var running = 0
            // macOS may need half a minute to load text recognition; no progress is reported until then.
            var hasRead = false
            var lastLook = -1.0
            var lastRead: [UInt8] = []
            func collect() async throws {
                guard let (i, lines, details) = try await group.next() else { return }
                readings[i].lines = lines
                readings[i].details = details
                running -= 1
                hasRead = true
            }
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)) - first
                guard t - lastLook >= step - 0.005, let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
                lastLook = t
                if hasRead { progress(min(1, max(0, t / max(duration, 0.1)))) }
                let look = thumbnail(of: buffer)
                if !readings.isEmpty, !differs(look, lastRead) {
                    readings[readings.count - 1].end = t
                    continue
                }
                lastRead = look
                let index = readings.count
                readings.append(Reading(start: t, end: t))
                if running >= 3 { try await collect() }
                running += 1
                nonisolated(unsafe) let frame = buffer
                group.addTask(priority: .userInitiated) {
                    let (lines, details) = try read(frame)
                    return (index, lines, details)
                }
            }
            while running > 0 { try await collect() }
        }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()

        lookAgain(&readings)
        let grouped = follow(readings, duration: duration)
        let pictures = AVAssetImageGenerator(asset: asset)
        pictures.appliesPreferredTrackTransform = true
        pictures.requestedTimeToleranceBefore = .zero
        pictures.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        var findings: [PrivateFinding] = []
        for item in grouped {
            let frame = try? await pictures.image(at: CMTime(seconds: first + item.seenAt, preferredTimescale: 600)).image
            findings.append(PrivateFinding(kind: item.kind, text: item.text, spans: item.spans, picture: frame.flatMap { crop($0, around: item.seenBox) }))
        }
        return findings
    }

    // MARK: Pictures

    /// The brightness of the picture, 480 wide, each point the average of what it stands for, so
    /// one typed letter still changes it.
    private static func thumbnail(of buffer: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return [] }
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0), h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let cell = max(1, w / 480)
        let cols = w / cell, rows = h / cell
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: cols * rows)
        out.withUnsafeMutableBufferPointer { out in
            for r in 0..<rows {
                for c in 0..<cols {
                    var sum = 0
                    for y in 0..<cell {
                        let line = pixels + (r * cell + y) * row + c * cell
                        for x in 0..<cell { sum += Int(line[x]) }
                    }
                    out[r * cols + c] = UInt8(sum / (cell * cell))
                }
            }
        }
        return out
    }

    private static func differs(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return true }
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > 10 { return true }
        return false
    }

    private static func crop(_ image: CGImage, around box: CGRect) -> CGImage? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let r = CGRect(x: box.minX * w, y: box.minY * h, width: box.width * w, height: box.height * h)
        return image.cropping(to: r.insetBy(dx: -r.height * 2, dy: -r.height * 0.6).intersection(CGRect(x: 0, y: 0, width: w, height: h)).integral)
    }

    // MARK: Text

    static func read(_ buffer: CVPixelBuffer) throws -> ([Line], [Detail]) {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // It would "correct" keys and addresses into words.
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.005
        try VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]).perform([request])
        var lines: [Line] = []
        var details: [Detail] = []
        for observation in request.results ?? [] {
            guard let best = observation.topCandidates(1).first else { continue }
            let line = Line(text: best.string, box: flipped(observation.boundingBox), recognized: best)
            lines.append(line)
            for match in PrivateDetails.find(in: best.string) {
                details.append(Detail(kind: match.kind, text: String(best.string[match.range]), box: line.box(of: match.range)))
            }
        }
        // A label on its own: the value is to its right, or right below it.
        for label in lines where PrivateDetails.isSecretLabel(label.text) {
            let h = label.box.height
            for line in lines where PrivateDetails.looksLikeSecret(line.text) {
                let right = abs(line.box.midY - label.box.midY) < h && line.box.minX >= label.box.maxX && line.box.minX - label.box.maxX < 0.3
                let below = line.box.minY >= label.box.midY && line.box.minY - label.box.maxY < 2.5 * h && abs(line.box.minX - label.box.minX) < 0.06
                if right || below, !details.contains(where: { $0.box.intersects(line.box) }) {
                    details.append(Detail(kind: .password, text: line.text.trimmingCharacters(in: .whitespaces), box: line.box))
                }
            }
        }
        return (lines, details)
    }

    fileprivate static func flipped(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    /// Looks for every detail found anywhere in all other readings too: there it may have been misread
    /// just enough not to be recognised, or stand without the label that gave it away.
    static func lookAgain(_ readings: inout [Reading]) {
        var known: [(kind: PrivateKind, letters: [Character])] = []
        for detail in readings.flatMap(\.details) {
            let letters = Array(detail.text.lowercased().filter { !$0.isWhitespace })
            if letters.count >= 6, !known.contains(where: { $0.letters == letters }) { known.append((detail.kind, letters)) }
        }
        guard !known.isEmpty else { return }
        for i in readings.indices {
            for line in readings[i].lines {
                let places = line.text.indices.filter { !line.text[$0].isWhitespace }
                let letters = places.map { Character(line.text[$0].lowercased().prefix(1).description) }
                for item in known where item.letters.count <= letters.count {
                    let n = item.letters.count, allowed = n / 8
                    var at = 0
                    while at + n <= letters.count {
                        var wrong = 0
                        for k in 0..<n where letters[at + k] != item.letters[k] {
                            wrong += 1
                            if wrong > allowed { break }
                        }
                        guard wrong <= allowed else { at += 1; continue }
                        let range = places[at]..<line.text.index(after: places[at + n - 1])
                        let box = line.box(of: range)
                        if !readings[i].details.contains(where: { overlap($0.box, box) > 0.5 }) {
                            readings[i].details.append(Detail(kind: item.kind, text: String(line.text[range]), box: box))
                        }
                        at += n
                    }
                }
            }
        }
    }

    // MARK: Following a detail over time

    struct Followed {
        let kind: PrivateKind
        var text: String
        var spans: [PrivateFinding.Span]
        let seenAt: Double
        let seenBox: CGRect
    }

    private struct Trail {
        let kind: PrivateKind
        var points: [(reading: Int, detail: Detail)]
    }

    /// Text recognition may read a letter differently from one frame to the next.
    static func isSame(_ a: String, _ b: String) -> Bool {
        let x = Array(a.lowercased().filter { !$0.isWhitespace }), y = Array(b.lowercased().filter { !$0.isWhitespace })
        if x == y { return true }
        let allowed = min(x.count, y.count) / 8
        guard allowed > 0, abs(x.count - y.count) <= allowed else { return false }
        var row = Array(0...y.count)
        for i in 1...x.count {
            var previous = row[0]
            row[0] = i
            for j in 1...y.count {
                let above = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (x[i - 1] == y[j - 1] ? 0 : 1))
                previous = above
            }
        }
        return row[y.count] <= allowed
    }

    static func follow(_ readings: [Reading], duration: Double) -> [Followed] {
        // 1. Link what is seen in one reading to the same detail in a later one. A detail may be
        //    missed for a moment without being gone.
        var trails: [Trail] = []
        for (i, reading) in readings.enumerated() {
            var taken: Set<Int> = []
            for detail in reading.details {
                let candidates = trails.indices.filter { n in
                    guard !taken.contains(n), trails[n].kind == detail.kind, let last = trails[n].points.last, last.reading < i,
                          reading.start - readings[last.reading].end <= 1.5 else { return false }
                    return isSame(last.detail.text, detail.text) || overlap(last.detail.box, detail.box) > 0.5
                }
                if let n = candidates.min(by: { distance(trails[$0].points.last!.detail.box, detail.box) < distance(trails[$1].points.last!.detail.box, detail.box) }) {
                    trails[n].points.append((i, detail))
                    taken.insert(n)
                } else {
                    trails.append(Trail(kind: detail.kind, points: [(i, detail)]))
                    taken.insert(trails.count - 1)
                }
            }
        }
        // 2. Turn each trail into covers, and put the same detail seen at several times together.
        var result: [Followed] = []
        for trail in trails {
            let spans = covers(for: trail, readings: readings, duration: duration)
            let counts = Dictionary(grouping: trail.points.map(\.detail.text), by: { $0 }).mapValues(\.count)
            let text = counts.max { ($0.value, $0.key) < ($1.value, $1.key) }!.key
            if let n = result.firstIndex(where: { $0.kind == trail.kind && isSame($0.text, text) }) {
                result[n].spans += spans
            } else {
                // For its picture: where it stays still the longest.
                let seen = trail.points.max { readings[$0.reading].end - readings[$0.reading].start < readings[$1.reading].end - readings[$1.reading].start }!
                result.append(Followed(kind: trail.kind, text: text, spans: spans, seenAt: readings[seen.reading].start, seenBox: seen.detail.box))
            }
        }
        return result
    }

    private static func covers(for trail: Trail, readings: [Reading], duration: Double) -> [PrivateFinding.Span] {
        typealias Span = PrivateFinding.Span
        var pieces: [Span] = []
        let points = trail.points
        let firstPoint = points[0], lastPoint = points[points.count - 1]

        // Before it could be recognised: while it was being typed, then back to the last look
        // without it. Something that moves was already a step back.
        var from = firstPoint.reading
        while from > 0, isPartly(firstPoint.detail, in: readings[from - 1]) { from -= 1 }
        let begins = from > 0 ? readings[from - 1].end : 0
        var box = firstPoint.detail.box
        if points.count > 1 { box = box.union(moved(box, by: firstPoint.detail.box, from: points[1].detail.box)) }
        pieces.append(Span(rect: box, start: begins, end: readings[firstPoint.reading].start))

        for (n, point) in points.enumerated() {
            let reading = readings[point.reading]
            pieces.append(Span(rect: point.detail.box, start: reading.start, end: reading.end))
            if n + 1 < points.count {
                let next = points[n + 1]
                pieces.append(Span(rect: point.detail.box.union(next.detail.box), start: reading.end, end: readings[next.reading].start))
            }
        }

        var to = lastPoint.reading
        while to + 1 < readings.count, isPartly(lastPoint.detail, in: readings[to + 1]) { to += 1 }
        let ends = to + 1 < readings.count ? readings[to + 1].start : duration
        box = lastPoint.detail.box
        if points.count > 1 { box = box.union(moved(box, by: lastPoint.detail.box, from: points[points.count - 2].detail.box)) }
        pieces.append(Span(rect: box, start: readings[lastPoint.reading].end, end: ends))

        // One cover while it stays in place; a few bigger ones while it moves.
        var out: [Span] = []
        for piece in pieces where piece.end > piece.start || pieces.count == 1 {
            guard var last = out.last else { out.append(piece); continue }
            let both = last.rect.union(piece.rect)
            let stays = area(both) <= 1.2 * min(area(last.rect), area(piece.rect))
            let moves = piece.end - last.start <= 1 && area(both) <= 6 * area(trail.points[0].detail.box)
            if stays || moves {
                last.rect = both
                last.end = max(last.end, piece.end)
                out[out.count - 1] = last
            } else {
                out.append(piece)
            }
        }
        return out.map { span in
            // Room for the parts of letters outside the measured box, and for one frame either way.
            let h = span.rect.height
            let padded = span.rect.insetBy(dx: -min(0.012, h * 0.4), dy: -h * 0.25).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            let start = max(0, span.start - 0.02)
            return Span(rect: padded, start: start, end: min(duration, max(span.end + 0.02, start + 0.2)))
        }
    }

    /// Whether the beginning of the detail can be read in the same place: it is being typed or deleted.
    private static func isPartly(_ detail: Detail, in reading: Reading) -> Bool {
        let beginning = String(detail.text.prefix(3))
        guard beginning.count == 3 else { return false }
        return reading.lines.contains { $0.box.intersects(detail.box) && $0.text.contains(beginning) }
    }

    /// `box` carried one step further along the way from `other` to `current`.
    private static func moved(_ box: CGRect, by current: CGRect, from other: CGRect) -> CGRect {
        let dx = current.minX - other.minX, dy = current.minY - other.minY
        guard abs(dx) > 0.004 || abs(dy) > 0.004 else { return box }
        return box.offsetBy(dx: dx, dy: dy)
    }

    private static func area(_ r: CGRect) -> CGFloat { r.width * r.height }
    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat { hypot(a.midX - b.midX, a.midY - b.midY) }
    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        return i.isNull ? 0 : area(i) / max(1e-9, min(area(a), area(b)))
    }
}
