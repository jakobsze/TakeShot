import AppKit
import CoreImage
import CoreText

/// Draws captions: splits one into the parts shown at a time, marks the spoken word and animates it in.
final class CaptionRenderer {
    static let shared = CaptionRenderer()

    /// A word with the time it is spoken (source time) and what separates it from the word before.
    struct Token: Equatable {
        var text: String
        var glue: String
        var start: Double
    }

    /// The words shown together, from `start` until the next part starts.
    struct Part: Equatable {
        var tokens: [Token]
        var start: Double
    }

    private let lock = NSLock()
    private var parts: [String: [Part]] = [:]
    private var images: [String: CGImage] = [:]

    // MARK: Drawing

    /// - Parameter bottomInset: where captions at the bottom start, above any key presses on screen.
    func draw(over output: CIImage, caption: CaptionSegment, style: StyleConfig, t: Double, unit: CGFloat, canvas: CGSize, bottomInset: CGFloat) -> CIImage {
        let fontSize = 34 * unit * CGFloat(style.captionsSize)
        let maxWidth = canvas.width * 0.82
        let all = cachedParts(caption, style: style, fontSize: fontSize, maxWidth: maxWidth)
        guard let index = all.lastIndex(where: { $0.start <= t }) ?? all.indices.first else { return output }
        let part = all[index]
        let active = style.captionHighlight == .none ? nil : part.tokens.lastIndex { $0.start <= t }
        guard let image = cachedImage(part, active: active, style: style, fontSize: fontSize, maxWidth: maxWidth) else { return output }

        var layer = CIImage(cgImage: image)
        let size = layer.extent.size
        // Captions fade as a whole; parts of one follow each other without a gap.
        let fadeIn = min(1, (t - caption.start) / 0.12), fadeOut = min(1, (caption.end - t) / 0.12)
        let alpha = style.captionAnimation == .none ? 1 : max(0, min(fadeIn, fadeOut))
        let since = max(0, t - (index == 0 ? caption.start : part.start))
        var rise: CGFloat = 0
        switch style.captionAnimation {
        case .none, .fade:
            break
        case .pop:
            let s = Self.popScale(since)
            layer = layer.transformed(by: CGAffineTransform(translationX: size.width / 2, y: size.height / 2).scaledBy(x: s, y: s)
                .translatedBy(x: -size.width / 2, y: -size.height / 2))
        case .slide:
            let p = min(1, since / 0.22)
            rise = -CGFloat(pow(1 - p, 3)) * fontSize * 0.7
        }

        let side = canvas.width * 0.04
        let x: CGFloat
        switch style.captionHorizontal {
        case .left: x = side
        case .center: x = canvas.width / 2 - size.width / 2
        case .right: x = canvas.width - side - size.width
        }
        let y: CGFloat
        let edge = canvas.height * CGFloat(style.captionOffset)
        switch style.captionVertical {
        case .bottom: y = max(edge, bottomInset)
        case .middle: y = canvas.height / 2 - size.height / 2
        case .top: y = canvas.height - edge - size.height
        }
        layer = layer.transformed(by: CGAffineTransform(translationX: x, y: y + rise))
        if alpha < 0.999 { layer = layer.applyingFilter("CIColorMatrix", parameters: Self.alphaMatrix(alpha)) }
        return layer.composited(over: output)
    }

    private static func alphaMatrix(_ a: Double) -> [String: Any] {
        // Premultiplied input: every channel scales with alpha.
        let a = CGFloat(a)
        return ["inputRVector": CIVector(x: a, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: a, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: a, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: a)]
    }

    /// Grows from 80 %, slightly past full size, and settles.
    static func popScale(_ since: Double) -> CGFloat {
        let p = min(1, since / 0.2)
        guard p < 1 else { return 1 }
        let q = p - 1, c = 1.70158
        return CGFloat(0.8 + 0.2 * (1 + (c + 1) * q * q * q + c * q * q))
    }

    // MARK: Words

    /// The caption's words with their times. Recorded timings are used as long as the text still has the
    /// same words, or the same number of them (a corrected spelling); otherwise the time is shared out by length.
    static func tokens(_ caption: CaptionSegment) -> [Token] {
        let text = caption.text
        if let words = caption.words, !words.isEmpty {
            // In languages without spaces the words can only be found through the transcript.
            var found: [Token] = []
            var at = text.startIndex
            for word in words where !word.text.isEmpty {
                guard let r = text.range(of: word.text, range: at..<text.endIndex) else { found = []; break }
                let glue = String(text[at..<r.lowerBound])
                guard glue.allSatisfy(\.isWhitespace) else { found = []; break }
                found.append(Token(text: word.text, glue: glue, start: word.start))
                at = r.upperBound
            }
            if !found.isEmpty, text[at...].allSatisfy(\.isWhitespace) { return found }
        }
        var tokens: [Token] = []
        var glue = "", word = ""
        for ch in text {
            if ch.isWhitespace {
                if !word.isEmpty { tokens.append(Token(text: word, glue: glue, start: 0)); word = ""; glue = "" }
                glue.append(ch)
            } else {
                word.append(ch)
            }
        }
        if !word.isEmpty { tokens.append(Token(text: word, glue: glue, start: 0)) }
        if let words = caption.words, words.count == tokens.count {
            for i in tokens.indices { tokens[i].start = words[i].start }
            return tokens
        }
        let total = Double(tokens.reduce(0) { $0 + $1.text.count + 1 })
        var done = 0.0
        for i in tokens.indices {
            tokens[i].start = caption.start + (caption.end - caption.start) * done / max(1, total)
            done += Double(tokens[i].text.count + 1)
        }
        return tokens
    }

    /// The caption as the video shows it: without the words that were cut out. nil when nothing of it is left.
    /// The project keeps the full text, so undoing a cut brings its words back.
    static func shown(_ caption: CaptionSegment, map: ClipMap) -> CaptionSegment? {
        guard let words = caption.words?.filter({ !$0.text.isEmpty }), !words.isEmpty else { return caption }
        let all = tokens(caption)
        // Rewritten with another number of words: no telling which of them were cut.
        guard all.count == words.count else { return caption }
        let kept = words.indices.filter { map.outputTime(atSource: (words[$0].start + words[$0].end) / 2) != nil }
        guard kept.count < words.count else { return caption }
        guard let first = kept.first else { return nil }
        var result = caption
        result.words = kept.map { i in
            var word = words[i]
            word.text = all[i].text
            return word
        }
        // "Um, here's…" becomes "Here's…".
        if first > 0, all[0].text.first?.isUppercase == true {
            result.words![0].text = all[first].text.prefix(1).uppercased() + all[first].text.dropFirst()
        }
        result.text = kept.indices.map { (($0 == 0) ? "" : all[kept[$0]].glue) + result.words![$0].text }.joined()
        return result
    }

    static func parts(_ caption: CaptionSegment, style: StyleConfig, fontSize: CGFloat, maxWidth: CGFloat) -> [Part] {
        let all = tokens(caption)
        guard !all.isEmpty else { return [] }
        var groups: [[Token]] = []
        if let most = style.captionAmount.words {
            groups = stride(from: 0, to: all.count, by: most).map { Array(all[$0..<min($0 + most, all.count)]) }
        } else if let most = style.captionAmount.lines {
            // Fill each part word by word until it needs another line.
            var group: [Token] = []
            for token in all {
                if !group.isEmpty, lineCount(group + [token], style: style, fontSize: fontSize, maxWidth: maxWidth) > most {
                    groups.append(group)
                    group = []
                }
                group.append(token)
            }
            groups.append(group)
        } else {
            groups = [all]
        }
        return groups.enumerated().map { i, group in
            var group = group
            group[0].glue = ""
            return Part(tokens: group, start: i == 0 ? min(caption.start, group[0].start) : group[0].start)
        }
    }

    private static func lineCount(_ tokens: [Token], style: StyleConfig, fontSize: CGFloat, maxWidth: CGFloat) -> Int {
        var tokens = tokens
        tokens[0].glue = ""
        let (text, _) = attributed(tokens, active: nil, style: style, fontSize: fontSize)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: max(10, maxWidth - fontSize * 1.4), height: 100_000), transform: nil)
        let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(text), CFRange(), path, nil)
        return CFArrayGetCount(CTFrameGetLines(frame))
    }

    // MARK: Text image

    private static func attributed(_ tokens: [Token], active: Int?, style: StyleConfig, fontSize: CGFloat) -> (NSMutableAttributedString, NSRange?) {
        var string = ""
        var activeRange: NSRange?
        for (i, token) in tokens.enumerated() {
            string += token.glue
            let word = style.captionUppercase ? token.text.uppercased() : token.text
            if i == active { activeRange = NSRange(location: string.utf16.count, length: word.utf16.count) }
            string += word
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = style.captionHorizontal == .left ? .left : style.captionHorizontal == .right ? .right : .center
        let text = NSMutableAttributedString(string: string, attributes: [
            .font: BrandFont.font(family: style.captionFontName, size: fontSize, weight: style.captionWeight.font),
            .foregroundColor: NSColor(cgColor: .fromHex(style.captionColorHex)) ?? .white,
            .paragraphStyle: paragraph,
        ])
        return (text, activeRange)
    }

    static func image(_ tokens: [Token], active: Int?, style: StyleConfig, fontSize: CGFloat, maxWidth: CGFloat) -> CGImage? {
        guard !tokens.isEmpty, fontSize > 1 else { return nil }
        let (text, activeRange) = attributed(tokens, active: active, style: style, fontSize: fontSize)
        if let activeRange {
            let hex = style.captionHighlight == .box ? readableHex(on: style.captionHighlightHex) : style.captionHighlightHex
            text.addAttribute(.foregroundColor, value: NSColor(cgColor: .fromHex(hex)) ?? .white, range: activeRange)
        }
        let setter = CTFramesetterCreateWithAttributedString(text)
        let padX = fontSize * 0.7, padY = fontSize * 0.42
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil,
                                                               CGSize(width: max(10, maxWidth - padX * 2), height: .greatestFiniteMagnitude), nil)
        let width = Int(ceil(fit.width + padX * 2)), height = Int(ceil(fit.height + padY * 2))
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if style.captionBackgroundOpacity > 0.001 {
            ctx.addPath(ContinuousCorners.path(in: CGRect(x: 0, y: 0, width: width, height: height), radius: min(CGFloat(height) / 2, fontSize * 0.6)))
            ctx.setFillColor(.fromHex(style.captionBackgroundHex, alpha: CGFloat(style.captionBackgroundOpacity)))
            ctx.fillPath()
        }
        let path = CGPath(rect: CGRect(x: padX, y: padY, width: ceil(fit.width) + 1, height: ceil(fit.height)), transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(), path, nil)

        // The outline goes under everything, so it never eats into the letters.
        if style.captionOutline > 0.001 {
            let outline = NSMutableAttributedString(attributedString: text)
            let all = NSRange(location: 0, length: outline.length)
            outline.addAttributes([.strokeWidth: style.captionOutline * 20,
                                   .strokeColor: NSColor(cgColor: .fromHex(style.captionBackgroundHex)) ?? .black], range: all)
            ctx.saveGState()
            ctx.setLineJoin(.round)
            CTFrameDraw(CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(outline), CFRange(), path, nil), ctx)
            ctx.restoreGState()
        }
        if let activeRange, style.captionHighlight == .box {
            ctx.setFillColor(.fromHex(style.captionHighlightHex))
            for box in boxes(of: activeRange, in: frame, origin: CGPoint(x: padX, y: padY), fontSize: fontSize) {
                ctx.addPath(ContinuousCorners.path(in: box, radius: fontSize * 0.22))
                ctx.fillPath()
            }
        }
        CTFrameDraw(frame, ctx)
        return ctx.makeImage()
    }

    /// Rectangles around part of the text, one per line it touches.
    private static func boxes(of range: NSRange, in frame: CTFrame, origin: CGPoint, fontSize: CGFloat) -> [CGRect] {
        let lines = CTFrameGetLines(frame) as! [CTLine]
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(), &origins)
        return zip(lines, origins).compactMap { line, at in
            let r = CTLineGetStringRange(line)
            guard let part = NSRange(location: r.location, length: r.length).intersection(range), part.length > 0 else { return nil }
            // Right-to-left text runs the other way.
            let a = CTLineGetOffsetForStringIndex(line, part.location, nil), b = CTLineGetOffsetForStringIndex(line, part.location + part.length, nil)
            var ascent: CGFloat = 0, descent: CGFloat = 0
            _ = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            return CGRect(x: origin.x + at.x + min(a, b), y: origin.y + at.y - descent, width: abs(b - a), height: ascent + descent)
                .insetBy(dx: -fontSize * 0.13, dy: -fontSize * 0.02)
        }
    }

    /// Black or white, whichever reads better on the colour.
    static func readableHex(on hex: String) -> String {
        let (r, g, b) = hexComponents(hex)
        return 0.299 * r + 0.587 * g + 0.114 * b > 0.6 ? "111114" : "FFFFFF"
    }

    // MARK: Caches

    private static func key(_ style: StyleConfig, _ fontSize: CGFloat, _ maxWidth: CGFloat) -> String {
        [style.captionFontName, style.captionWeight.rawValue, style.captionColorHex, style.captionBackgroundHex, "\(style.captionBackgroundOpacity)",
         "\(style.captionOutline)", "\(style.captionUppercase)", style.captionHorizontal.rawValue, style.captionHighlight.rawValue, style.captionHighlightHex,
         style.captionAmount.rawValue, "\(Int(fontSize * 10))", "\(Int(maxWidth))"].joined(separator: "|")
    }

    private func cachedParts(_ caption: CaptionSegment, style: StyleConfig, fontSize: CGFloat, maxWidth: CGFloat) -> [Part] {
        let key = "\(caption.id)|\(caption.start)|\(caption.end)|\(caption.words?.first?.id.uuidString ?? "")|\(caption.text)|" + Self.key(style, fontSize, maxWidth)
        lock.lock()
        if let cached = parts[key] { lock.unlock(); return cached }
        lock.unlock()
        let made = Self.parts(caption, style: style, fontSize: fontSize, maxWidth: maxWidth)
        lock.lock()
        if parts.count > 300 { parts.removeAll() }
        parts[key] = made
        lock.unlock()
        return made
    }

    private func cachedImage(_ part: Part, active: Int?, style: StyleConfig, fontSize: CGFloat, maxWidth: CGFloat) -> CGImage? {
        let key = part.tokens.map { $0.glue + $0.text }.joined(separator: "\u{1}") + "|\(active ?? -1)|" + Self.key(style, fontSize, maxWidth)
        lock.lock()
        if let cached = images[key] { lock.unlock(); return cached }
        lock.unlock()
        let made = Self.image(part.tokens, active: active, style: style, fontSize: fontSize, maxWidth: maxWidth)
        lock.lock()
        if images.count > 120 { images.removeAll() }
        images[key] = made
        lock.unlock()
        return made
    }
}
