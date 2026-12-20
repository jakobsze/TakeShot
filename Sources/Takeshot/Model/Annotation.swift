import Foundation
import CoreGraphics

enum AnnotationKind: String, Codable, CaseIterable {
    case text, arrow, image
    var label: String { rawValue.capitalized }
    var icon: String {
        switch self {
        case .text: return "textformat"
        case .arrow: return "arrow.up.right"
        case .image: return "photo"
        }
    }
}

enum AnnotationBackground: String, Codable, CaseIterable {
    case none, dark, light
    var label: String { rawValue.capitalized }
}

/// How an annotation comes in. All but `none` also fade out at the end.
enum AnnotationAnimation: String, Codable, CaseIterable {
    case none, fade, rise, pop, slide, typewriter, pulse

    static func choices(for kind: AnnotationKind) -> [AnnotationAnimation] {
        switch kind {
        case .text: return allCases
        case .arrow: return [.none, .fade, .typewriter, .pop, .pulse]
        case .image: return [.none, .fade, .rise, .pop, .slide, .pulse]
        }
    }

    func label(for kind: AnnotationKind) -> String {
        // An arrow is drawn from its tail to its tip.
        self == .typewriter && kind == .arrow ? "Draw" : rawValue.capitalized
    }
}

/// Text, an arrow or a picture over the video for a span. Source time.
struct Annotation: Codable, Identifiable, Equatable {
    var id = UUID()
    var start: Double
    var end: Double
    var kind: AnnotationKind
    /// On: positions are fractions of the *recording* (like masks), so it stays on what it points
    /// at through zooms, crops and padding. Off: fractions of the finished video. Top-left origin.
    var followsRecording = false
    /// Centre of a text or picture; tip of an arrow.
    var x: Double = 0.5
    var y: Double = 0.5
    /// Tail of an arrow.
    var tailX: Double = 0.4
    var tailY: Double = 0.6
    var text: String = ""
    /// Text size or arrow thickness, 1 = normal.
    var size: Double = 1
    var colorHex: String = "FFFFFF"
    var background: AnnotationBackground = .none
    var animation: AnnotationAnimation = .fade
    /// Picture: file in the project's `imageFolder`, and its width as a fraction of the video's.
    var imageFile: String?
    var imageName: String?
    var imageWidth: Double = 0.3

    static let imageFolder = "annotations"

    var label: String {
        switch kind {
        case .text: return text.isEmpty ? "Text" : text.replacingOccurrences(of: "\n", with: " ")
        case .arrow: return "Arrow"
        case .image: return imageName ?? "Image"
        }
    }

    /// How long the entrance takes, in seconds of finished video.
    func entrance(length: Double) -> Double {
        switch animation {
        case .none: return 0
        case .typewriter where kind == .text: return min(length * 0.6, Double(text.count) * 0.045)
        default: return min(0.45, length / 3)
        }
    }

    /// Rows for the timeline, so annotations shown at the same time don't cover each other there.
    static func lanes(_ all: [Annotation], max most: Int = 5) -> (lane: [UUID: Int], count: Int) {
        var ends: [Double] = []
        var lane: [UUID: Int] = [:]
        for a in all.sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) {
            if let i = ends.firstIndex(where: { $0 <= a.start + 0.001 }) {
                lane[a.id] = i; ends[i] = a.end
            } else if ends.count < most {
                lane[a.id] = ends.count; ends.append(a.end)
            } else {
                let i = ends.indices.min { ends[$0] < ends[$1] }!
                lane[a.id] = i; ends[i] = Swift.max(ends[i], a.end)
            }
        }
        return (lane, ends.count)
    }
}

extension Annotation {
    /// Missing or unknown values fall back to defaults, so a project from another version still opens.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(start: try c.decode(Double.self, forKey: .start), end: try c.decode(Double.self, forKey: .end),
                  kind: (try? c.decode(AnnotationKind.self, forKey: .kind)) ?? .text)
        func read<T: Decodable>(_ key: CodingKeys, _ value: inout T) { if let v = try? c.decode(T.self, forKey: key) { value = v } }
        read(.id, &id); read(.followsRecording, &followsRecording)
        read(.x, &x); read(.y, &y); read(.tailX, &tailX); read(.tailY, &tailY)
        read(.text, &text); read(.size, &size); read(.colorHex, &colorHex)
        read(.background, &background); read(.animation, &animation); read(.imageWidth, &imageWidth)
        imageFile = try? c.decode(String.self, forKey: .imageFile)
        imageName = try? c.decode(String.self, forKey: .imageName)
    }
}
