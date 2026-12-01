import Foundation
import CoreVideo

/// Animated GIF writer with its own colour reduction, so screen recordings
/// with gradients and wallpapers don't band:
/// - each frame gets its own 255-colour palette (median cut), with optional
///   Floyd–Steinberg dithering;
/// - only the part of a frame that changed is stored; unchanged pixels are
///   transparent and keep showing the previous frame, which also stops
///   dithering noise from shimmering on still areas;
/// - frames that don't change at all just lengthen the previous one.
final class GIFEncoder {
    let width: Int
    let height: Int
    let dither: Bool

    private var data = Data()
    /// Source colour (RGB) each pixel had when it was last written.
    private var shown: [UInt8]
    private var hasFrame = false
    /// The frame waiting for its duration (known once the next frame arrives).
    private var pending: (bytes: Data, time: Double)?
    /// Time already written as frame delays, in centiseconds.
    private var writtenCentiseconds = 0
    private static let transparentIndex: UInt8 = 255
    /// Sum of channel differences under which a pixel counts as unchanged.
    private static let unchangedTolerance = 6

    init(width: Int, height: Int, dither: Bool) {
        self.width = width
        self.height = height
        self.dither = dither
        shown = [UInt8](repeating: 0, count: width * height * 3)
        data.append(contentsOf: Array("GIF89a".utf8))
        appendShort(width)
        appendShort(height)
        data.append(contentsOf: [0x70, 0, 0]) // no global colour table, 8-bit colour resolution
        // Loop forever (NETSCAPE2.0 application extension).
        data.append(contentsOf: [0x21, 0xFF, 0x0B])
        data.append(contentsOf: Array("NETSCAPE2.0".utf8))
        data.append(contentsOf: [0x03, 0x01, 0x00, 0x00, 0x00])
    }

    /// Adds a BGRA frame shown from `time` seconds.
    func add(_ buffer: CVPixelBuffer, time: Double) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self),
              CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height else { return }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            let row = base + y * rowBytes
            for x in 0..<width {
                let s = row + x * 4, d = (y * width + x) * 3
                rgb[d] = s[2]; rgb[d + 1] = s[1]; rgb[d + 2] = s[0]
            }
        }
        addRGB(rgb, time: time)
    }

    func addRGB(_ rgb: [UInt8], time: Double) {
        // Which pixels changed, and their bounding box.
        var changed = [Bool](repeating: !hasFrame, count: width * height)
        var minX = width, minY = height, maxX = -1, maxY = -1
        if hasFrame {
            for y in 0..<height {
                for x in 0..<width {
                    let i = y * width + x, p = i * 3
                    let diff = abs(Int(rgb[p]) - Int(shown[p])) + abs(Int(rgb[p + 1]) - Int(shown[p + 1])) + abs(Int(rgb[p + 2]) - Int(shown[p + 2]))
                    if diff > Self.unchangedTolerance {
                        changed[i] = true
                        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                    }
                }
            }
            guard maxX >= 0 else { return } // identical: the previous frame just lasts longer
        } else {
            minX = 0; minY = 0; maxX = width - 1; maxY = height - 1
        }
        let box = (x: minX, y: minY, w: maxX - minX + 1, h: maxY - minY + 1)
        let palette = Self.medianCut(rgb, changed: changed, width: width, box: box, colors: 255)
        let indices = quantize(rgb, changed: changed, box: box, palette: palette)
        for y in box.y..<(box.y + box.h) {
            for x in box.x..<(box.x + box.w) where changed[y * width + x] {
                let p = (y * width + x) * 3
                shown[p] = rgb[p]; shown[p + 1] = rgb[p + 1]; shown[p + 2] = rgb[p + 2]
            }
        }
        var frame = Data()
        // Image descriptor + local colour table (256 entries).
        frame.append(0x2C)
        Self.appendShort(box.x, to: &frame)
        Self.appendShort(box.y, to: &frame)
        Self.appendShort(box.w, to: &frame)
        Self.appendShort(box.h, to: &frame)
        frame.append(0x87)
        for i in 0..<256 {
            if i < palette.count {
                frame.append(contentsOf: [palette[i].r, palette[i].g, palette[i].b])
            } else {
                frame.append(contentsOf: [0, 0, 0])
            }
        }
        frame.append(8) // LZW minimum code size
        frame.append(Self.lzw(indices))
        flushPending(until: time)
        pending = (frame, time)
        hasFrame = true
    }

    /// Finishes the file; the last frame lasts until `endTime`.
    func finish(endTime: Double) -> Data {
        flushPending(until: max(endTime, (pending?.time ?? 0) + 0.02))
        data.append(0x3B)
        return data
    }

    private func flushPending(until time: Double) {
        guard let pending else { return }
        // Delays are whole centiseconds; rounding the running total keeps the
        // overall timing exact.
        let end = Int((time * 100).rounded())
        let delay = max(2, end - writtenCentiseconds)
        writtenCentiseconds += delay
        // Graphic control: keep the previous frame (disposal 1), index 255 is transparent.
        data.append(contentsOf: [0x21, 0xF9, 0x04, 0x05])
        appendShort(delay)
        data.append(contentsOf: [Self.transparentIndex, 0x00])
        data.append(pending.bytes)
        self.pending = nil
    }

    // MARK: - Palette

    struct RGB { var r: UInt8; var g: UInt8; var b: UInt8 }

    /// Median cut over a 5-bit-per-channel histogram of the changed pixels.
    static func medianCut(_ rgb: [UInt8], changed: [Bool], width: Int, box: (x: Int, y: Int, w: Int, h: Int), colors: Int) -> [RGB] {
        var counts = [Int](repeating: 0, count: 32768)
        var sums = [(Int, Int, Int)](repeating: (0, 0, 0), count: 32768)
        let total = box.w * box.h
        let step = max(1, Int(Double(total) / 250_000)) // sample big frames
        var n = 0
        for y in box.y..<(box.y + box.h) {
            for x in box.x..<(box.x + box.w) {
                n += 1
                guard n % step == 0 else { continue }
                let i = y * width + x
                guard changed[i] else { continue }
                let p = i * 3
                let key = Int(rgb[p] >> 3) << 10 | Int(rgb[p + 1] >> 3) << 5 | Int(rgb[p + 2] >> 3)
                counts[key] += 1
                sums[key].0 += Int(rgb[p]); sums[key].1 += Int(rgb[p + 1]); sums[key].2 += Int(rgb[p + 2])
            }
        }
        let bins = (0..<32768).filter { counts[$0] > 0 }
        if bins.isEmpty { return [RGB(r: 0, g: 0, b: 0)] }
        func channel(_ key: Int, _ c: Int) -> Int { (key >> (10 - 5 * c)) & 31 }
        struct Box { var bins: [Int]; var count: Int; var axis: Int; var range: Int }
        func makeBox(_ bins: [Int]) -> Box {
            var lo = [31, 31, 31], hi = [0, 0, 0], count = 0
            for k in bins {
                count += counts[k]
                for c in 0..<3 { let v = channel(k, c); lo[c] = min(lo[c], v); hi[c] = max(hi[c], v) }
            }
            let ranges = (0..<3).map { hi[$0] - lo[$0] }
            let axis = ranges.firstIndex(of: ranges.max()!)!
            return Box(bins: bins, count: count, axis: axis, range: ranges[axis])
        }
        var boxes = [makeBox(bins)]
        while boxes.count < colors {
            // Split the box with the most pixels spread over the widest range.
            guard let index = boxes.indices.filter({ boxes[$0].bins.count > 1 && boxes[$0].range > 0 })
                .max(by: { boxes[$0].count * boxes[$0].range < boxes[$1].count * boxes[$1].range }) else { break }
            let b = boxes.remove(at: index)
            let sorted = b.bins.sorted { channel($0, b.axis) < channel($1, b.axis) }
            var acc = 0, cut = 1
            for (i, k) in sorted.enumerated() {
                acc += counts[k]
                if acc * 2 >= b.count { cut = max(1, min(sorted.count - 1, i + 1)); break }
            }
            boxes.append(makeBox(Array(sorted[..<cut])))
            boxes.append(makeBox(Array(sorted[cut...])))
        }
        return boxes.map { b in
            var r = 0, g = 0, bl = 0, c = 0
            for k in b.bins { r += sums[k].0; g += sums[k].1; bl += sums[k].2; c += counts[k] }
            c = max(1, c)
            return RGB(r: UInt8(r / c), g: UInt8(g / c), b: UInt8(bl / c))
        }
    }

    // MARK: - Mapping

    private func quantize(_ rgb: [UInt8], changed: [Bool], box: (x: Int, y: Int, w: Int, h: Int), palette: [RGB]) -> [UInt8] {
        var out = [UInt8](repeating: Self.transparentIndex, count: box.w * box.h)
        // Nearest-colour cache on a 6-bit-per-channel grid.
        var cache = [Int16](repeating: -1, count: 1 << 18)
        func nearest(_ r: Int, _ g: Int, _ b: Int) -> Int {
            let key = (r >> 2) << 12 | (g >> 2) << 6 | (b >> 2)
            if cache[key] >= 0 { return Int(cache[key]) }
            var best = 0, bestD = Int.max
            for (i, c) in palette.enumerated() {
                let dr = r - Int(c.r), dg = g - Int(c.g), db = b - Int(c.b)
                let d = 2 * dr * dr + 4 * dg * dg + 3 * db * db
                if d < bestD { bestD = d; best = i }
            }
            cache[key] = Int16(best)
            return best
        }
        // Floyd–Steinberg error for this row and the next (×16), serpentine scan.
        var err = [[Int]](repeating: [Int](repeating: 0, count: (box.w + 2) * 3), count: 2)
        for row in 0..<box.h {
            let y = box.y + row
            let leftToRight = row % 2 == 0
            err[1] = [Int](repeating: 0, count: (box.w + 2) * 3)
            for step in 0..<box.w {
                let col = leftToRight ? step : box.w - 1 - step
                let i = y * width + box.x + col
                guard changed[i] else { continue }
                let p = i * 3, e = (col + 1) * 3
                var r = Int(rgb[p]), g = Int(rgb[p + 1]), b = Int(rgb[p + 2])
                if dither {
                    r = max(0, min(255, r + err[0][e] / 16))
                    g = max(0, min(255, g + err[0][e + 1] / 16))
                    b = max(0, min(255, b + err[0][e + 2] / 16))
                }
                let index = nearest(r, g, b)
                out[row * box.w + col] = UInt8(index)
                guard dither else { continue }
                let c = palette[index]
                let er = r - Int(c.r), eg = g - Int(c.g), eb = b - Int(c.b)
                let ahead = leftToRight ? 3 : -3
                for (k, ev) in [er, eg, eb].enumerated() {
                    err[0][e + ahead + k] += ev * 7
                    err[1][e - ahead + k] += ev * 3
                    err[1][e + k] += ev * 5
                    err[1][e + ahead + k] += ev
                }
            }
            err.swapAt(0, 1)
        }
        return out
    }

    // MARK: - LZW (variable-length codes, 8-bit symbols)

    static func lzw(_ pixels: [UInt8]) -> Data {
        let hashSize = 5003
        let clearCode = 256, endCode = 257
        var hashKeys = [Int](repeating: -1, count: hashSize)
        var hashCodes = [Int](repeating: 0, count: hashSize)
        var nextCode = 258
        var bits = 9
        var bitBuffer = 0, bitCount = 0
        var bytes: [UInt8] = []
        var out = Data()
        func emit(_ code: Int) {
            bitBuffer |= code << bitCount
            bitCount += bits
            while bitCount >= 8 {
                bytes.append(UInt8(bitBuffer & 0xFF))
                bitBuffer >>= 8
                bitCount -= 8
                if bytes.count == 255 { out.append(255); out.append(contentsOf: bytes); bytes.removeAll(keepingCapacity: true) }
            }
        }
        func clear() {
            emit(clearCode)
            for i in 0..<hashSize { hashKeys[i] = -1 }
            nextCode = 258
            bits = 9
        }
        clear()
        guard var prefix = pixels.first.map(Int.init) else {
            emit(endCode)
            return out
        }
        for k in 1..<pixels.count {
            let c = Int(pixels[k])
            let key = (c << 12) | prefix
            var h = ((c << 4) ^ prefix) % hashSize
            var found = false
            while hashKeys[h] >= 0 {
                if hashKeys[h] == key { prefix = hashCodes[h]; found = true; break }
                h = h == 0 ? hashSize - 1 : h - 1
            }
            if found { continue }
            emit(prefix)
            prefix = c
            if nextCode < 4096 {
                hashKeys[h] = key
                hashCodes[h] = nextCode
                // A decoder adds this code one step later, so widen once it would
                // need the next width.
                if nextCode >= (1 << bits) && bits < 12 { bits += 1 }
                nextCode += 1
            } else {
                clear()
            }
        }
        emit(prefix)
        if nextCode >= (1 << bits) && bits < 12 { bits += 1 }
        emit(endCode)
        if bitCount > 0 { bytes.append(UInt8(bitBuffer & 0xFF)) }
        if !bytes.isEmpty { out.append(UInt8(bytes.count)); out.append(contentsOf: bytes) }
        out.append(0)
        return out
    }

    private func appendShort(_ v: Int) { Self.appendShort(v, to: &data) }
    private static func appendShort(_ v: Int, to data: inout Data) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
    }
}
