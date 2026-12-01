import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Writes a summary, chapters or a step-by-step guide from the transcript,
/// with the language model built into macOS 26+ (Apple Intelligence). It
/// runs on this Mac: nothing is uploaded.
enum AIAssistant {
    enum Task: String, CaseIterable, Identifiable {
        case summary, chapters, guide
        var id: String { rawValue }
        var label: String {
            switch self {
            case .summary: return "Summary"
            case .chapters: return "Chapters"
            case .guide: return "Step-by-step guide"
            }
        }
        var icon: String {
            switch self {
            case .summary: return "text.alignleft"
            case .chapters: return "list.bullet.indent"
            case .guide: return "list.number"
            }
        }
    }

    enum AIError: LocalizedError {
        case unavailable(String)
        case noTranscript
        var errorDescription: String? {
            switch self {
            case .unavailable(let why): return why
            case .noTranscript: return "Generate captions first: the text is written from the transcript."
            }
        }
    }

    /// nil when the model can be used, else why not.
    static var unavailableReason: String? {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return nil
            case .unavailable(.deviceNotEligible): return "This Mac doesn't support Apple Intelligence."
            case .unavailable(.appleIntelligenceNotEnabled): return "Turn on Apple Intelligence in System Settings to use this."
            case .unavailable(.modelNotReady): return "Apple Intelligence is still downloading. Try again later."
            case .unavailable: return "Apple Intelligence isn't available right now."
            }
        }
        #endif
        return "Needs macOS 26 or later with Apple Intelligence."
    }

    /// Transcript lines with their time in the edited video, e.g. "[1:05] text".
    static func transcript(state: RenderState) -> [String] {
        CaptionFiles.cues(state: state).map { "[\(clock($0.start))] \($0.text)" }
    }

    static func clock(_ t: Double) -> String {
        let s = Int(t.rounded(.down))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    static func run(_ task: Task, state: RenderState) async throws -> String {
        let lines = transcript(state: state)
        guard !lines.isEmpty else { throw AIError.noTranscript }
        if let reason = unavailableReason { throw AIError.unavailable(reason) }
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            // The on-device model has a small context, so long transcripts are
            // handled in parts and the parts combined.
            let chunks = chunked(lines, maxCharacters: 5000)
            switch task {
            case .summary:
                var parts: [String] = []
                for chunk in chunks {
                    parts.append(try await ask(
                        "You summarise screen recordings from their transcript. Write plain, concise prose without a heading.",
                        "Summarise this part of a screen recording's transcript in 2–4 sentences:\n\n\(chunk)"))
                }
                if parts.count == 1 { return parts[0] }
                return try await ask(
                    "You summarise screen recordings. Write plain, concise prose without a heading.",
                    "Combine these partial summaries of one video into a single summary of one short paragraph:\n\n" + parts.joined(separator: "\n\n"))
            case .chapters:
                var chapters: [String] = []
                for chunk in chunks {
                    let answer = try await ask(
                        "You split videos into chapters. Answer only with lines of the form \"M:SS Title\" using times that appear in the transcript. Titles have at most six words.",
                        "Suggest 1–5 chapters for this part of a video transcript:\n\n\(chunk)")
                    chapters += answer.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { $0.first?.isNumber == true }
                }
                // Video sites expect the first chapter at 0:00.
                if let first = chapters.first, !first.hasPrefix("0:00") {
                    chapters.insert("0:00 Introduction", at: 0)
                }
                return chapters.joined(separator: "\n")
            case .guide:
                var steps: [String] = []
                for chunk in chunks {
                    let answer = try await ask(
                        "You turn screen recording transcripts into how-to guides. Answer only with short imperative steps, one per line, without numbers.",
                        "Write the steps a viewer should follow, based on this part of a screen recording's transcript:\n\n\(chunk)")
                    steps += answer.split(separator: "\n")
                        .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " -•*0123456789.)\t")) }
                        .filter { !$0.isEmpty }
                }
                return steps.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "\n")
            }
        }
        #endif
        throw AIError.unavailable("Needs macOS 26 or later with Apple Intelligence.")
    }

    #if canImport(FoundationModels)
    @available(macOS 26, *)
    private static func ask(_ instructions: String, _ prompt: String) async throws -> String {
        let session = LanguageModelSession(instructions: instructions)
        let response = try await session.respond(to: prompt)
        return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    #endif

    static func chunked(_ lines: [String], maxCharacters: Int) -> [String] {
        var chunks: [String] = []
        var current = ""
        for line in lines {
            if !current.isEmpty && current.count + line.count + 1 > maxCharacters {
                chunks.append(current)
                current = ""
            }
            current += (current.isEmpty ? "" : "\n") + line
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}
