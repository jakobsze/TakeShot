import Foundation
import CoreGraphics

/// Generates automatic zoom ranges from click activity: clicks close together
/// in time are clustered into one "follow the cursor" zoom that starts just
/// before the first click and lingers a little after the last. A press that is held
/// (a drag, a selection) keeps its zoom until the button is released. Only runs
/// right after recording (or on explicit "Regenerate"), so manual edits are
/// never clobbered.
enum AutoZoomGenerator {
    static let leadIn: Double = 0.7
    static let holdAfter: Double = 1.6
    /// A held press stays zoomed at least this long after the release, to show what it did.
    static let holdAfterRelease: Double = 1.0
    static let mergeGap: Double = 1.2
    static let minLength: Double = 1.4

    static func generate(events: [InputEvent], project: Project) -> [ZoomRange] {
        let offset = project.screenOffset
        let duration = project.duration
        let clicks = presses(events).map { (press: $0.press - offset, release: $0.release - offset) }
            .filter { $0.press >= 0 && $0.press <= duration }
        guard !clicks.isEmpty else { return [] }

        var spans: [(Double, Double)] = []
        for click in clicks {
            let s = max(0, click.press - leadIn)
            let e = min(duration, max(click.press + holdAfter, click.release + holdAfterRelease))
            if let last = spans.last, s - last.1 <= mergeGap {
                spans[spans.count - 1].1 = max(last.1, e)
            } else {
                spans.append((s, e))
            }
        }
        return spans.compactMap { s, e in
            guard e - s >= 0.3 else { return nil }
            let end = max(e, min(duration, s + minLength))
            return ZoomRange(start: s, end: end, scale: project.style.defaultZoom, mode: .auto)
        }
    }

    /// Every button press with its release, by press time. A release that was never recorded (the
    /// recording was paused or stopped meanwhile) counts as an ordinary click.
    static func presses(_ events: [InputEvent]) -> [(press: Double, release: Double)] {
        var result: [(press: Double, release: Double)] = []
        var open: [InputEvent.Kind: Int] = [:]
        for event in events.sorted(by: { $0.t < $1.t }) {
            switch event.kind {
            case .leftDown, .rightDown:
                open[event.kind] = result.count
                result.append((event.t, event.t))
            case .leftUp, .rightUp:
                if let i = open.removeValue(forKey: event.kind == .leftUp ? .leftDown : .rightDown) { result[i].release = event.t }
            default: break
            }
        }
        return result
    }
}
