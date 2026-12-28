import AVFoundation
import AppKit

/// Does what AI apps ask for, on the same models the editor uses. Times from outside are seconds in
/// the edited video; the project stores source time, so everything is converted here.
@MainActor
final class AITools {
    static let shared = AITools()

    /// How long a call waits for slow work before it answers with a job id. AI apps give up on a tool after about a minute.
    private let patience = 30.0
    private let jobs = AIJobs()

    func run(_ name: String, _ a: AIArguments) async throws -> AIToolResult {
        try a.checkNames()
        switch name {
        case "list_recordings": return try listRecordings(a)
        case "get_recording": return .object(details(try await model(a)))
        case "get_transcript": return try await transcript(a)
        case "look_at_video": return try await look(a)
        case "cut_video": return try await cut(a)
        case "change_speed": return try await changeSpeed(a)
        case "edit_zooms": return try await editZooms(a)
        case "edit_covers": return try await editCovers(a)
        case "hide_private_details": return try await hidePrivateDetails(a)
        case "edit_texts": return try await editTexts(a)
        case "edit_captions": return try await editCaptions(a)
        case "get_style": return .object(AIStyle.describe(try await model(a).project.style))
        case "set_style": return try await setStyle(a)
        case "rename_recording":
            let model = try await model(a)
            let name = try a.requiredString("name").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.count <= 200 else { throw AIToolError("Give a name of 1 to 200 characters.") }
            model.rename(name)
            return done(model, ["name": model.project.name])
        case "undo": return try await undo(a)
        case "export_video": return try await export(a)
        case "check_progress": return try await checkProgress(a)
        case "open_in_editor": return try open(a)
        case "import_video": return try await importVideo(a)
        case "list_recording_sources", "start_recording", "control_recording":
            guard AppSettings.shared.aiCanRecord else { throw AIToolError(AIToolCatalog.recordingOffMessage) }
            return try await AIRecording.run(name, a)
        default: throw AIToolError("There is no tool called \(name).")
        }
    }

    // MARK: Finding recordings

    private func library() -> [ProjectSummary] {
        let library = ProjectLibrary()
        library.reload()
        return library.projects
    }

    /// Only folders directly inside the projects folder can be reached.
    private func folder(_ a: AIArguments) throws -> URL {
        let wanted = try a.requiredString("recording")
        let all = library()
        if wanted.lowercased() == "latest" {
            guard let newest = all.first else { throw AIToolError("There are no recordings yet.") }
            return newest.folder
        }
        if let match = all.first(where: { $0.folder.lastPathComponent == wanted }) { return match.folder }
        let named = all.filter { $0.name.compare(wanted, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        guard let match = named.first else { throw AIToolError("No recording is called “\(wanted)”. Use list_recordings to see them.") }
        guard named.count == 1 else { throw AIToolError("\(named.count) recordings are called “\(wanted)”. Use an id: \(named.map(\.folder.lastPathComponent).joined(separator: "; ")).") }
        return match.folder
    }

    private func model(_ a: AIArguments) async throws -> EditorModel { try await ProjectLoader.shared(folder: try folder(a)) }

    private func listRecordings(_ a: AIArguments) throws -> AIToolResult {
        let limit = Int(min(max(try a.number("limit") ?? 20, 1), 100))
        let search = try a.string("search") ?? ""
        let all = library().filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
        let dates = ISO8601DateFormatter()
        dates.timeZone = .current
        return .object(["total": all.count, "recordings": all.prefix(limit).map {
            ["id": $0.folder.lastPathComponent, "name": $0.name, "changed": dates.string(from: $0.date), "seconds": round2($0.duration)] as [String: Any]
        }])
    }

    // MARK: Describing one

    private func details(_ model: EditorModel) -> [String: Any] {
        let p = model.project, map = p.clipMap, size = model.renderState.recordingSize
        var result = summary(model)
        result["original_seconds"] = round2(p.duration)
        result["screen_pixels"] = ["width": Int(size.width), "height": Int(size.height)]
        result["has"] = ["microphone": p.micSource != nil, "system_audio": p.hasSystemAudio, "camera": p.hasCameraVideo]
        result["texts"] = p.annotations.compactMap { item -> [String: Any]? in
            guard var row = times(map, item.start, item.end, id: item.id) else { return nil }
            row["kind"] = item.kind.rawValue; row["x"] = round3(item.x); row["y"] = round3(item.y); row["on_recording"] = item.followsRecording
            if item.kind == .text { row["text"] = item.text }
            if item.kind == .arrow { row["tail_x"] = round3(item.tailX); row["tail_y"] = round3(item.tailY) }
            return row
        }
        result["captions"] = ["count": p.captions.count, "shown": p.style.showCaptions && !p.captions.isEmpty] as [String: Any]
        for kind in TitleCardKind.allCases {
            guard let range = p.style.cardRange(kind, total: map.outputDuration) else { continue }
            result[kind == .intro ? "intro_card" : "outro_card"] = ["start": round2(range.start), "end": round2(range.end), "title": p.style.cardTitle(kind)] as [String: Any]
        }
        let frame = p.displayFrame
        let clicks = model.events.filter { $0.kind == .leftDown || $0.kind == .rightDown }.compactMap { event -> [String: Any]? in
            guard frame.width > 0, frame.height > 0, let t = map.outputTime(atSource: event.t - p.screenOffset) else { return nil }
            let x = (event.x - frame.minX) / frame.width, y = (event.y - frame.minY) / frame.height
            guard (0...1).contains(x), (0...1).contains(y) else { return nil }
            return ["t": round2(t), "x": round3(x), "y": round3(y)]
        }
        result["clicks"] = Array(clicks.prefix(300))
        if clicks.count > 300 { result["clicks_not_listed"] = clicks.count - 300 }
        // Only when, never what.
        result["typing"] = model.typingSpans.compactMap { times(map, $0.0, $0.1) }
        return result
    }

    /// The parts that move with every edit.
    private func summary(_ model: EditorModel) -> [String: Any] {
        let p = model.project, map = p.clipMap
        return [
            "id": model.folder.lastPathComponent, "name": p.name, "seconds": round2(map.outputDuration),
            "clips": map.entries.map { ["start": round2($0.outputStart), "end": round2($0.outputEnd), "speed": round2($0.clip.speed)] },
            "zooms": p.zoomRanges.sorted { $0.start < $1.start }.compactMap { zoom -> [String: Any]? in
                guard var row = times(map, zoom.start, zoom.end, id: zoom.id) else { return nil }
                row["scale"] = round2(zoom.scale)
                if zoom.mode == .auto { row["follow_cursor"] = true } else { row["x"] = round3(zoom.targetX); row["y"] = round3(zoom.targetY) }
                if zoom.disabled { row["turned_off"] = true }
                return row
            },
            "covers": p.masks.sorted { $0.start < $1.start }.compactMap { mask -> [String: Any]? in
                guard var row = times(map, mask.start, mask.end, id: mask.id) else { return nil }
                row["kind"] = mask.kind.rawValue
                row["x"] = round3(mask.x); row["y"] = round3(mask.y); row["width"] = round3(mask.w); row["height"] = round3(mask.h)
                return row
            },
        ]
    }

    /// Saves and answers with how the video is now.
    private func done(_ model: EditorModel, _ extra: [String: Any] = [:]) -> AIToolResult {
        model.saveNow()
        return .object(["done": true, "recording": summary(model)].merging(extra) { _, new in new })
    }

    /// Where a source range shows in the edited video; nil when all of it is cut out.
    private func times(_ map: ClipMap, _ start: Double, _ end: Double, id: UUID? = nil) -> [String: Any]? {
        let shown = map.entries.filter { $0.clip.sourceEnd > start + 0.001 && $0.clip.sourceStart < end - 0.001 }
        guard let first = shown.first, let last = shown.last else { return nil }
        let a = first.outputStart + max(0, start - first.clip.sourceStart) / first.clip.speed
        let b = last.outputStart + (min(end, last.clip.sourceEnd) - last.clip.sourceStart) / last.clip.speed
        var row: [String: Any] = ["start": round2(a), "end": round2(b)]
        if let id { row["id"] = id.uuidString }
        return row
    }

    // MARK: Times

    private func range(_ a: AIArguments, _ map: ClipMap) throws -> (start: Double, end: Double) {
        try range(try a.requiredNumber("start"), try a.requiredNumber("end"), map)
    }

    private func range(_ start: Double, _ end: Double, _ map: ClipMap) throws -> (start: Double, end: Double) {
        let total = map.outputDuration
        guard end > start else { throw AIToolError("The end (\(show(end)) s) must be after the start (\(show(start)) s).") }
        guard start >= -0.01, start < total, end <= total + 0.1 else {
            throw AIToolError("\(show(start)) to \(show(end)) s isn't inside the video, which is \(show(total)) s long now.")
        }
        guard min(end, total) - max(0, start) >= 0.05 else { throw AIToolError("\(show(start)) to \(show(end)) s is too short.") }
        return (max(0, start), min(end, total))
    }

    /// One source range; a cut in between is included.
    private func source(_ r: (start: Double, end: Double), _ map: ClipMap) -> (start: Double, end: Double) {
        // A hair inside, so a range that ends at a cut doesn't reach over it.
        (map.sourceTime(atOutput: r.start + 0.0005), map.sourceTime(atOutput: r.end - 0.0005))
    }

    /// The source parts of the clips under a range, without what is already cut.
    private func pieces(_ r: (start: Double, end: Double), _ map: ClipMap) -> [(Double, Double)] {
        map.entries.compactMap { entry in
            let a = max(r.start, entry.outputStart), b = min(r.end, entry.outputEnd)
            guard b - a > 0.001 else { return nil }
            let clip = entry.clip
            return (clip.sourceStart + (a - entry.outputStart) * clip.speed, clip.sourceStart + (b - entry.outputStart) * clip.speed)
        }
    }

    // MARK: Cutting and speed

    private func cut(_ a: AIArguments) async throws -> AIToolResult {
        let model = try await model(a)
        let remove = try a.objects("remove", allowed: ["start", "end"])
        let silence = try a.number("silences_longer_than"), fillers = try a.bool("filler_words") ?? false
        let map = model.project.clipMap, before = map.outputDuration
        if try a.bool("restore_all") == true {
            guard remove.isEmpty, silence == nil, !fillers else { throw AIToolError("restore_all can't be used together with cuts.") }
            model.resetCuts()
            return done(model, ["restored": true])
        }
        guard !remove.isEmpty || silence != nil || fillers else { throw AIToolError("Say what to cut: remove, silences_longer_than or filler_words.") }
        var spans: [(Double, Double)] = []
        for item in remove { spans += pieces(try range(item, map), map) }
        var answer: [String: Any] = [:]
        if let silence {
            guard (0.4...10).contains(silence) else { throw AIToolError("silences_longer_than must be 0.4 to 10.") }
            let level = try a.number("silence_level_db") ?? -38
            guard (-60 ... -20).contains(level) else { throw AIToolError("silence_level_db must be -60 to -20.") }
            guard model.project.micSource != nil || model.project.hasSystemAudio else { throw AIToolError("This recording has no sound, so it has no silences.") }
            for _ in 0..<200 where model.waveform.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
            guard !model.waveform.isEmpty else { throw AIToolError("The sound is still being read. Try again in a moment.") }
            let found = model.silentSpans(thresholdDb: level, minDuration: silence).filter { span in
                model.project.clips.contains { $0.sourceStart < span.1 - 0.05 && $0.sourceEnd > span.0 + 0.05 }
            }
            answer["silences_cut"] = found.count
            spans += found
        }
        if fillers {
            guard model.project.captions.contains(where: { $0.words != nil }) else { throw AIToolError("There is no transcript yet. Call get_transcript first.") }
            let found = model.fillerSpans
            answer["filler_parts_cut"] = found.count
            spans += found
        }
        guard Self.kept(model.project.clips, without: spans) > 0.2 else { throw AIToolError("That would cut the whole video. Nothing was changed.") }
        model.cutSpans(spans)
        answer["seconds_removed"] = round2(before - model.project.clipMap.outputDuration)
        return done(model, answer)
    }

    /// Source seconds left after cutting `spans`.
    static func kept(_ clips: [Clip], without spans: [(Double, Double)]) -> Double {
        clips.reduce(0) { total, clip in
            var position = clip.sourceStart, left = 0.0
            for (a, b) in spans.sorted(by: { $0.0 < $1.0 }) where b > position && a < clip.sourceEnd {
                left += max(0, a - position)
                position = max(position, b)
            }
            return total + left + max(0, clip.sourceEnd - position)
        }
    }

    private func changeSpeed(_ a: AIArguments) async throws -> AIToolResult {
        let model = try await model(a)
        let speed = try a.requiredNumber("speed")
        guard (0.25...16).contains(speed) else { throw AIToolError("speed must be 0.25 to 16.") }
        let spans: [(Double, Double)]
        if try a.bool("typing") == true {
            guard !a.has("start"), !a.has("end") else { throw AIToolError("Use either typing or a start and end.") }
            spans = model.typingSpans
            guard !spans.isEmpty else { throw AIToolError("No longer typing was found in this recording.") }
        } else {
            let map = model.project.clipMap
            spans = pieces(try range(a, map), map)
            guard !spans.isEmpty else { throw AIToolError("That is on the intro or outro card. Its length is introDuration or outroDuration in set_style.") }
        }
        model.setSpeed(speed, spans: spans)
        return done(model)
    }

    // MARK: Zooms

    private static let zoomNames: Set<String> = ["id", "start", "end", "scale", "x", "y", "follow_cursor"]

    private func apply(_ a: AIArguments, to zoom: inout ZoomRange, _ map: ClipMap) throws {
        try move(&zoom.start, &zoom.end, a, map)
        if let scale = try a.number("scale") {
            guard (1...5).contains(scale) else { throw AIToolError("scale must be 1 to 5.") }
            zoom.scale = scale
        }
        if let x = try fraction(a, "x") { zoom.targetX = x; zoom.mode = .manual }
        if let y = try fraction(a, "y") { zoom.targetY = y; zoom.mode = .manual }
        if let follow = try a.bool("follow_cursor") { zoom.mode = follow ? .auto : .manual }
    }

    /// Changes only the side that was given.
    private func move(_ start: inout Double, _ end: inout Double, _ a: AIArguments, _ map: ClipMap) throws {
        guard a.has("start") || a.has("end") else { return }
        let now = times(map, start, end)
        let from = try a.number("start") ?? now?["start"] as? Double ?? 0
        let to = try a.number("end") ?? now?["end"] as? Double ?? map.outputDuration
        let s = source(try range(from, to, map), map)
        if a.has("start") { start = s.start }
        if a.has("end") { end = s.end }
    }

    private func fraction(_ a: AIArguments, _ key: String) throws -> Double? {
        guard let n = try a.number(key) else { return nil }
        guard (0...1).contains(n) else { throw AIToolError("“\(key)” must be 0 to 1, a fraction of the picture.") }
        return n
    }

    private func editZooms(_ a: AIArguments) async throws -> AIToolResult {
        let model = try await model(a), map = model.project.clipMap
        let add = try a.objects("add", allowed: Self.zoomNames.subtracting(["id"])), change = try a.objects("change", allowed: Self.zoomNames)
        let remove = try a.ids("remove")
        let automatic = try a.bool("automatic") ?? false, removeAll = try a.bool("remove_all") ?? false
        guard !add.isEmpty || !change.isEmpty || !remove.isEmpty || automatic || removeAll else { throw AIToolError("Say what to do: add, change, remove, automatic or remove_all.") }
        var zooms = model.project.zoomRanges
        try checkIDs(remove, zooms.map(\.id), "zoom")
        if removeAll { zooms = [] }
        if automatic {
            zooms = AutoZoomGenerator.generate(events: model.events, project: model.project)
            if zooms.isEmpty { throw AIToolError("There are no clicks to make automatic zooms from. Add zooms with start, end, x and y instead.") }
        }
        zooms.removeAll { remove.contains($0.id) }
        for item in change {
            guard let i = zooms.firstIndex(where: { $0.id == (try? item.id()) }) else { throw AIToolError("There is no zoom with id \(try item.requiredString("id")).") }
            try apply(item, to: &zooms[i], map)
        }
        for item in add {
            var zoom = ZoomRange(start: 0, end: 0, scale: model.project.style.defaultZoom)
            try apply(item, to: &zoom, map)
            zooms.append(zoom)
        }
        zooms.sort { $0.start < $1.start }
        for (first, second) in zip(zooms, zooms.dropFirst()) where second.start < first.end - 0.01 {
            let places = [first, second].compactMap { times(map, $0.start, $0.end) }.map { "\(show($0["start"] as? Double ?? 0)) to \(show($0["end"] as? Double ?? 0)) s" }
            throw AIToolError("Zooms can't overlap: \(places.joined(separator: " and ")). Nothing was changed.")
        }
        if let short = zooms.first(where: { $0.end - $0.start < 0.3 }) { throw AIToolError("A zoom of \(show(short.end - short.start)) s is too short. Nothing was changed.") }
        model.mutate { $0.zoomRanges = zooms }
        return done(model)
    }

    private func checkIDs(_ ids: Set<UUID>, _ known: [UUID], _ what: String) throws {
        if let missing = ids.first(where: { !known.contains($0) }) { throw AIToolError("There is no \(what) with id \(missing.uuidString).") }
    }

    // MARK: Covers

    private static let coverNames: Set<String> = ["id", "start", "end", "kind", "x", "y", "width", "height", "strength", "color"]

    private func apply(_ a: AIArguments, to mask: inout MaskRange, _ map: ClipMap) throws {
        try move(&mask.start, &mask.end, a, map)
        if let kind = try a.choice("kind", MaskKind.self) { mask.kind = kind }
        if let x = try fraction(a, "x") { mask.x = x }
        if let y = try fraction(a, "y") { mask.y = y }
        if let w = try fraction(a, "width") { mask.w = w }
        if let h = try fraction(a, "height") { mask.h = h }
        if let strength = try fraction(a, "strength") { mask.intensity = strength }
        if let color = try a.hex("color") { mask.colorHex = color }
        // Only the part on the screen, never moved elsewhere: a moved cover would show what it should hide.
        mask.w = min(mask.w, 1 - mask.x)
        mask.h = min(mask.h, 1 - mask.y)
        guard mask.w >= 0.005, mask.h >= 0.005 else { throw AIToolError("That cover is too small or outside the screen.") }
    }

    private func editCovers(_ a: AIArguments) async throws -> AIToolResult {
        let model = try await model(a), map = model.project.clipMap
        let add = try a.objects("add", allowed: Self.coverNames.subtracting(["id"])), change = try a.objects("change", allowed: Self.coverNames)
        let remove = try a.ids("remove")
        guard !add.isEmpty || !change.isEmpty || !remove.isEmpty else { throw AIToolError("Say what to do: add, change or remove.") }
        var masks = model.project.masks
        try checkIDs(remove, masks.map(\.id), "cover")
        masks.removeAll { remove.contains($0.id) }
        for item in change {
            guard let i = masks.firstIndex(where: { $0.id == (try? item.id()) }) else { throw AIToolError("There is no cover with id \(try item.requiredString("id")).") }
            try apply(item, to: &masks[i], map)
        }
        for item in add {
            for key in ["start", "end", "x", "y", "width", "height"] { _ = try item.requiredNumber(key) }
            var mask = MaskRange(start: 0, end: 0)
            try apply(item, to: &mask, map)
            masks.append(mask)
        }
        model.mutate { $0.masks = masks }
        return done(model)
    }

    private func hidePrivateDetails(_ a: AIArguments) async throws -> AIToolResult {
        let model = try await model(a)
        let kind = try a.choice("kind", MaskKind.self) ?? .solid
        guard kind != .highlight else { throw AIToolError("“kind” must be solid, blur or pixelate.") }
        let only = try a.strings("only").map { text -> PrivateKind in
            guard let kind = PrivateKind(rawValue: text) else { throw AIToolError("“\(text)” isn't one of: \(PrivateKind.allCases.map(\.rawValue).joined(separator: ", ")).") }
            return kind
        }
        let url = model.folder.appendingPathComponent(model.project.screenFileName), duration = model.project.duration
        return await answer(jobs.start("Finding private details", key: "private \(model.folder.path)") { progress in
            let all = try await PrivateDetailScanner.scan(url: url, duration: duration, progress: progress)
            try Task.checkCancellation()
            let found = model.uncovered(all).filter { only.isEmpty || only.contains($0.kind) }
            model.cover(found, with: kind)
            model.saveNow()
            let map = model.project.clipMap
            // Never the text itself: it would leave the Mac.
            return .object(["covered": found.map { item in
                ["what": item.kind.label, "places": item.spans.compactMap { self.times(map, $0.start, $0.end) }] as [String: Any]
            }, "note": found.isEmpty ? "Nothing new was found. It can miss details, so the user should check the video." : "Covered in one undo step. It can miss details, so the user should check the video."])
        })
    }

    // MARK: Texts

    private static let textNames: Set<String> = ["id", "kind", "start", "end", "text", "x", "y", "tail_x", "tail_y", "on_recording", "size", "color", "background", "animation"]

    private func apply(_ a: AIArguments, to item: inout Annotation, _ map: ClipMap) throws {
        try move(&item.start, &item.end, a, map)
        if let text = try a.string("text") { item.text = String(text.prefix(1000)) }
        if let x = try fraction(a, "x") { item.x = x }
        if let y = try fraction(a, "y") { item.y = y }
        if let x = try fraction(a, "tail_x") { item.tailX = x }
        if let y = try fraction(a, "tail_y") { item.tailY = y }
        if let follows = try a.bool("on_recording") { item.followsRecording = follows }
        if let size = try a.number("size") {
            guard (0.3...4).contains(size) else { throw AIToolError("size must be 0.3 to 4.") }
            item.size = size
        }
        if let color = try a.hex("color") { item.colorHex = color }
        if let background = try a.choice("background", AnnotationBackground.self) { item.background = background }
        if let animation = try a.choice("animation", AnnotationAnimation.self) {
            guard AnnotationAnimation.choices(for: item.kind).contains(animation) else {
                throw AIToolError("An \(item.kind.rawValue) can't use \(animation.rawValue). Use: \(AnnotationAnimation.choices(for: item.kind).map(\.rawValue).joined(separator: ", ")).")
            }
            item.animation = animation
        }
        if item.kind == .text, item.text.isEmpty { throw AIToolError("“text” is missing.") }
    }

    private func editTexts(_ a: AIArguments) async throws -> AIToolResult {
        let model = try await model(a), map = model.project.clipMap
        let add = try a.objects("add", allowed: Self.textNames.subtracting(["id"])), change = try a.objects("change", allowed: Self.textNames.subtracting(["kind"]))
        let remove = try a.ids("remove")
        guard !add.isEmpty || !change.isEmpty || !remove.isEmpty else { throw AIToolError("Say what to do: add, change or remove.") }
        var items = model.project.annotations
        try checkIDs(remove, items.map(\.id), "text")
        items.removeAll { remove.contains($0.id) }
        for item in change {
            guard let i = items.firstIndex(where: { $0.id == (try? item.id()) }) else { throw AIToolError("There is no text with id \(try item.requiredString("id")).") }
            try apply(item, to: &items[i], map)
        }
        for item in add {
            for key in ["start", "end", "x", "y"] { _ = try item.requiredNumber(key) }
            let kind = try item.choice("kind", AnnotationKind.self) ?? .text
            guard kind != .image else { throw AIToolError("Pictures are added in the editor.") }
            // The same looks as the editor's own buttons.
            var new = kind == .text ? Annotation(start: 0, end: 0, kind: .text, background: .dark, animation: .rise)
                : Annotation(start: 0, end: 0, kind: .arrow, followsRecording: true, colorHex: "FF3B30", animation: .typewriter)
            if kind == .arrow {
                let x = try item.requiredNumber("x"), y = try item.requiredNumber("y")
                new.tailX = x > 0.5 ? x - 0.12 : x + 0.12
                new.tailY = y > 0.5 ? y - 0.16 : y + 0.16
            }
            try apply(item, to: &new, map)
            items.append(new)
        }
        model.mutate { $0.annotations = items }
        return done(model, ["texts": details(model)["texts"] ?? []])
    }

    // MARK: Captions

    private func transcribe(_ model: EditorModel) -> AIJobs.Job {
        jobs.start("Transcribing", key: "transcribe \(model.folder.path)") { progress in
            if model.project.captions.isEmpty {
                let captions = try await Transcriber.transcribe(project: model.project, folder: model.folder, progress: progress)
                try Task.checkCancellation()
                guard !captions.isEmpty else { throw AIToolError("No speech was recognised.") }
                model.mutate { $0.captions = captions; $0.style.showCaptions = false }
                model.saveNow()
            }
            return .object(self.transcript(model))
        }
    }

    private func transcript(_ model: EditorModel) -> [String: Any] {
        let p = model.project, map = p.clipMap
        let rows = p.captions.sorted { $0.start < $1.start }.map { caption -> [String: Any] in
            // Without the words that were cut out.
            let kept = caption.words?.filter { map.outputTime(atSource: ($0.start + $0.end) / 2) != nil }
            var row = times(map, caption.start, caption.end, id: caption.id) ?? ["id": caption.id.uuidString, "cut_out": true]
            row["text"] = caption.text
            if let kept, let words = caption.words, !kept.isEmpty, kept.count < words.count { row["still_in_video"] = kept.map(\.text).joined(separator: " ") }
            return row
        }
        return ["captions": rows, "shown_in_video": p.style.showCaptions, "seconds": round2(map.outputDuration)]
    }

    private func transcript(_ a: AIArguments) async throws -> AIToolResult {
        let model = try await model(a)
        return model.project.captions.isEmpty ? await answer(transcribe(model)) : .object(transcript(model))
    }

    private func editCaptions(_ a: AIArguments) async throws -> AIToolResult {
        let model = try await model(a)
        let show = try a.bool("show"), change = try a.objects("change", allowed: ["id", "text"]), remove = try a.ids("remove")
        guard show != nil || !change.isEmpty || !remove.isEmpty else { throw AIToolError("Say what to do: show, change or remove.") }
        if model.project.captions.isEmpty {
            guard change.isEmpty, remove.isEmpty else { throw AIToolError("There are no captions yet. Call get_transcript first.") }
            guard show == true else { return done(model) }
            let job = transcribe(model)
            return await answer(jobs.start("Making captions", key: "captions \(model.folder.path)") { progress in
                while job.isRunning {
                    progress(job.progress)
                    if Task.isCancelled { job.cancel() }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                if case .failed(let text) = job.state { throw AIToolError(text) }
                model.updateStyle { $0.showCaptions = true }
                model.saveNow()
                return .object(self.transcript(model))
            })
        }
        try checkIDs(remove, model.project.captions.map(\.id), "caption")
        let texts = try change.map { (try $0.id(), try $0.requiredString("text")) }
        try checkIDs(Set(texts.map(\.0)), model.project.captions.map(\.id), "caption")
        model.mutate { p in
            for (id, text) in texts { if let i = p.captions.firstIndex(where: { $0.id == id }) { p.captions[i].text = text } }
            p.captions.removeAll { remove.contains($0.id) }
            if let show { p.style.showCaptions = show }
        }
        model.saveNow()
        return .object(["done": true].merging(transcript(model)) { a, _ in a })
    }

    // MARK: Style and undo

    private func setStyle(_ a: AIArguments) async throws -> AIToolResult {
        let model = try await model(a)
        var style = model.project.style
        guard a.has("style") || a.has("preset") || a.has("wallpaper") else { throw AIToolError("Say what to change: style, preset or wallpaper.") }
        if let name = try a.string("preset") {
            guard let match = PresetStore.names().first(where: { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
                throw AIToolError("There is no preset called “\(name)”. Presets: \(PresetStore.names().joined(separator: ", ")).")
            }
            style = model.style(style, applying: match) ?? style
        }
        if let name = try a.string("wallpaper") {
            guard let wallpaper = Wallpaper.all.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
                throw AIToolError("There is no wallpaper called “\(name)”. get_style lists them.")
            }
            style.backgroundType = .wallpaper
            style.wallpaperPath = wallpaper.path
        }
        var changes: [String: Any] = [:]
        if let value = a.values["style"] {
            guard let object = value as? [String: Any] else { throw AIToolError("“style” must be an object with settings.") }
            changes = object
        }
        // This one makes a new sound file first.
        let improve = changes.removeValue(forKey: "improveMicrophone")
        style = try AIStyle.apply(changes, to: style)
        model.updateStyle { $0 = style }
        if let improve {
            guard let on = improve as? Bool else { throw AIToolError("improveMicrophone must be true or false.") }
            if on, model.project.micSource == nil { throw AIToolError("This recording has no microphone sound to improve.") }
            model.setImproveMicrophone(on)
            for _ in 0..<300 where model.busyMessage != nil { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        return done(model, ["style": AIStyle.values(model.project.style)])
    }

    private func undo(_ a: AIArguments) async throws -> AIToolResult {
        let model = try await model(a)
        let steps = Int(min(max(try a.number("steps") ?? 1, 1), 50)), redo = try a.bool("redo") ?? false
        var count = 0
        while count < steps, redo ? model.canRedo : model.canUndo {
            if redo { model.redo() } else { model.undo() }
            count += 1
        }
        guard count > 0 else { throw AIToolError(redo ? "There is nothing to redo." : "There is nothing to undo since Takeshot opened.") }
        return done(model, ["steps": count])
    }

    // MARK: Looking

    private func look(_ a: AIArguments) async throws -> AIToolResult {
        let model = try await model(a)
        let view = try a.string("view") ?? "edited"
        guard ["edited", "recording"].contains(view) else { throw AIToolError("“view” must be edited or recording.") }
        let state = await model.freshState(), total = state.clipMap.outputDuration
        var times = [0.1, 0.37, 0.63, 0.9].map { $0 * total }
        if let value = a.values["times"] {
            guard let list = value as? [NSNumber], !list.isEmpty else { throw AIToolError("“times” must be a list of numbers.") }
            guard list.count <= 4 else { throw AIToolError("Up to 4 pictures at a time.") }
            times = list.map(\.doubleValue)
            if let wrong = times.first(where: { $0 < 0 || $0 > total + 0.1 }) { throw AIToolError("\(show(wrong)) s isn't inside the video, which is \(show(total)) s long.") }
        }
        times = times.map { min($0, max(0, total - 0.05)) }
        let images = view == "edited" ? try await AIFrames.edited(state, at: times) : try await AIFrames.recording(state, at: times)
        var content: [[String: Any]] = []
        for (t, image) in zip(times, images) {
            content.append(["type": "text", "text": "\(show(t)) s"])
            content.append(["type": "image", "data": image.base64EncodedString(), "mimeType": "image/jpeg"])
        }
        return AIToolResult(content: content)
    }

    // MARK: Export, import, opening

    private func export(_ a: AIArguments) async throws -> AIToolResult {
        let model = try await model(a)
        var settings = model.project.export
        settings.format = .mp4
        settings.transparentBackground = false
        settings.captionFile = .none
        if settings.codec.isProRes { settings.codec = .h264 }
        if let format = try a.choice("format", ExportFormat.self) { settings.format = format }
        if let size = try a.string("resolution") {
            guard let resolution = ["720p": ExportResolution.p720, "1080p": .p1080, "1440p": .p1440, "4k": .p2160][size.lowercased()] else { throw AIToolError("“resolution” must be 720p, 1080p, 1440p or 4k.") }
            settings.resolution = resolution
        } else { settings.resolution = .p1080 }
        if let fps = try a.number("fps") {
            if settings.format.isAnimatedImage {
                guard (5...30).contains(fps) else { throw AIToolError("A gif's fps must be 5 to 30.") }
                settings.gifFps = Int(fps)
            } else {
                guard [24, 30, 60].contains(fps) else { throw AIToolError("fps must be 24, 30 or 60.") }
                settings.fps = Int(fps)
            }
        }
        if let quality = try a.choice("quality", ExportQuality.self) { settings.quality = quality }
        if let width = try a.number("gif_width") {
            guard (240...1920).contains(width) else { throw AIToolError("gif_width must be 240 to 1920.") }
            settings.gifMaxWidth = Int(width)
        }
        if let file = try a.choice("captions_file", CaptionFileFormat.self), file != .none {
            guard !model.project.captions.isEmpty else { throw AIToolError("There are no captions yet. Call get_transcript first.") }
            settings.captionFile = file
        }
        let url = try Self.newFile(named: try a.string("file_name") ?? model.project.name, extension: settings.fileExtension)
        model.saveNow()
        let state = await model.freshState(), export = ExportJob(), final = settings
        return await answer(jobs.start("Exporting") { progress in
            export.start(state: state, settings: final, destination: url)
            while export.isRunning {
                progress(export.progress)
                if Task.isCancelled { export.cancel() }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            switch export.status {
            case .finished(let file):
                let bytes = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
                return .object(["done": true, "file": file.path, "megabytes": round2(Double(bytes) / 1_000_000), "seconds": round2(state.clipMap.outputDuration)])
            case .failed(let text): throw AIToolError("The export didn't work: \(text)")
            default: throw CancellationError()
            }
        })
    }

    /// A free name in the Movies folder.
    static func newFile(named name: String, extension ext: String) throws -> URL {
        let folder = ProcessInfo.processInfo.environment["TAKESHOT_AI_EXPORTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        var clean = name.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters).union(.newlines)).joined(separator: "-")
        clean = String(clean.trimmingCharacters(in: CharacterSet(charactersIn: ".- ")).prefix(100))
        if clean.lowercased().hasSuffix("." + ext) { clean.removeLast(ext.count + 1) }
        if clean.isEmpty { clean = "Video" }
        for i in 1...999 {
            let base = i == 1 ? clean : "\(clean) \(i)"
            // The captions file beside it must be new too.
            let taken = [ext, "srt", "vtt"].contains { FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(base).\($0)").path) }
            if !taken, reserved.insert("\(base).\(ext)").inserted { return folder.appendingPathComponent("\(base).\(ext)") }
        }
        throw AIToolError("There are too many files with that name in Movies.")
    }
    /// Names given to exports that may not have made their file yet.
    private static var reserved: Set<String> = []

    private func importVideo(_ a: AIArguments) async throws -> AIToolResult {
        let path = (try a.requiredString("path") as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { throw AIToolError("Give the full path, starting with /.") }
        guard FileManager.default.fileExists(atPath: path) else { throw AIToolError("There is no file at \(path).") }
        return await answer(jobs.start("Opening the video", key: "import \(path)") { progress in
            let folder = try await VideoImporter.makeProject(from: URL(fileURLWithPath: path), in: AppSettings.shared.projectsFolder,
                                                             style: AppSettings.shared.styleForNewProject(), progress: progress)
            return .object(self.details(try await ProjectLoader.shared(folder: folder)))
        })
    }

    private func open(_ a: AIArguments) throws -> AIToolResult {
        let folder = try folder(a)
        guard let open = VideoOpener.shared.openProject else { throw AIToolError("Takeshot is still starting. Try again in a moment.") }
        open(folder)
        NSApp.activate(ignoringOtherApps: true)
        return .object(["done": true])
    }

    // MARK: Jobs

    private func answer(_ job: AIJobs.Job) async -> AIToolResult {
        let until = Date().addingTimeInterval(patience)
        while job.isRunning, Date() < until { try? await Task.sleep(nanoseconds: 50_000_000) }
        switch job.state {
        case .running: return .object(["status": "working", "what": job.title, "job_id": job.id, "percent": Int(job.progress * 100), "next": "Call check_progress with this job_id."])
        case .finished(let result): return result
        case .failed(let text): return .failure(text)
        }
    }

    private func checkProgress(_ a: AIArguments) async throws -> AIToolResult {
        guard let job = jobs.find(try a.requiredString("job_id")) else { throw AIToolError("There is no such job. Takeshot may have been restarted since.") }
        if try a.bool("cancel") == true, job.isRunning { job.cancel() }
        return await answer(job)
    }
}

/// Slow work that goes on after a tool call has answered.
@MainActor
final class AIJobs {
    enum State { case running, finished(AIToolResult), failed(String) }

    @MainActor
    final class Job {
        let id = String(UUID().uuidString.prefix(8))
        let title: String
        let key: String?
        fileprivate(set) var state = State.running
        fileprivate(set) var progress = 0.0
        fileprivate var task: Task<Void, Never>?

        init(title: String, key: String?) { self.title = title; self.key = key }
        var isRunning: Bool { if case .running = state { return true }; return false }
        func cancel() { task?.cancel() }
    }

    private var jobs: [Job] = []

    /// `key`: the same work asked for twice is done once.
    func start(_ title: String, key: String? = nil, _ work: @escaping @MainActor (@escaping @Sendable (Double) -> Void) async throws -> AIToolResult) -> Job {
        if let key, let running = jobs.first(where: { $0.key == key && $0.isRunning }) { return running }
        let job = Job(title: title, key: key)
        jobs.append(job)
        if jobs.count > 40, let old = jobs.firstIndex(where: { !$0.isRunning }) { jobs.remove(at: old) }
        job.task = Task {
            do {
                let result = try await work { value in Task { @MainActor in job.progress = min(1, max(job.progress, value)) } }
                job.state = .finished(result)
            } catch {
                job.state = .failed(Task.isCancelled || error is CancellationError ? "Stopped." : error.localizedDescription)
            }
        }
        return job
    }

    func find(_ id: String) -> Job? { jobs.first { $0.id == id } }
}

func round2(_ x: Double) -> Double { (x * 100).rounded() / 100 }
func round3(_ x: Double) -> Double { (x * 1000).rounded() / 1000 }
private func show(_ x: Double) -> String { String(format: "%g", round2(x)) }
