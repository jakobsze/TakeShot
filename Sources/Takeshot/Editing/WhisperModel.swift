import Foundation
import CryptoKit

/// The Whisper speech model: downloaded once when the user asks for it, checked,
/// and kept in Application Support/Takeshot/Models. Captions use it when it is
/// there and Apple's speech recognition when it isn't.
@MainActor
final class WhisperModel: ObservableObject {
    static let shared = WhisperModel()

    struct File {
        let name: String
        let url: URL
        let bytes: Int64
        let sha256: String
    }

    /// Both are pinned to one commit, so the checksums always match.
    nonisolated static let speech = File(
        name: "ggml-small-q8_0.bin",
        url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-small-q8_0.bin")!,
        bytes: 264_464_607, sha256: "49c8fb02b65e6049d5fa6c04f81f53b867b5ec9540406812c643f177317f779f")
    /// Finds where someone speaks, so silent parts are skipped.
    nonisolated static let voice = File(
        name: "ggml-silero-v6.2.0.bin",
        url: URL(string: "https://huggingface.co/ggml-org/whisper-vad/resolve/9ffd54a1e1ee413ddf265af9913beaf518d1639b/ggml-silero-v6.2.0.bin")!,
        bytes: 885_098, sha256: "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987")

    nonisolated static var folder: URL {
        // Tests keep their files away from the user's.
        let url = ProcessInfo.processInfo.environment["TAKESHOT_TEST_MODELS_FOLDER"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? PresetStore.supportFolder.appendingPathComponent("Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    /// Tests download from a local server instead.
    nonisolated private static func source(_ file: File) -> URL {
        ProcessInfo.processInfo.environment["TAKESHOT_TEST_MODELS_URL"].flatMap(URL.init(string:))?.appendingPathComponent(file.name) ?? file.url
    }
    nonisolated static func path(_ file: File) -> URL { folder.appendingPathComponent(file.name) }
    /// A file only gets its final name after its checksum matched, so the size is enough here.
    nonisolated static var isInstalled: Bool {
        [speech, voice].allSatisfy { f in
            let size = (try? FileManager.default.attributesOfItem(atPath: path(f).resolvingSymlinksInPath().path)[.size]) as? NSNumber
            return size?.int64Value == f.bytes
        }
    }

    enum DownloadError: LocalizedError {
        case badResponse(Int), badChecksum
        var errorDescription: String? {
            switch self {
            case .badResponse(let code): return "The speech model couldn't be downloaded (server answer \(code)). Try again later."
            case .badChecksum: return "The downloaded speech model is damaged, so it was thrown away. Try again."
            }
        }
    }

    @Published private(set) var installed = WhisperModel.isInstalled
    /// 0...1 while downloading.
    @Published private(set) var progress: Double?
    @Published var error: String?
    private var task: Task<Void, Never>?

    func download() {
        guard task == nil else { return }
        error = nil
        progress = 0
        task = Task {
            do {
                // The small file first: if the server can't be reached, that shows at once.
                for file in [Self.voice, Self.speech] {
                    try await fetch(file)
                }
            } catch is CancellationError {
            } catch let e as URLError where e.code == .cancelled {
            } catch {
                self.error = error.localizedDescription
            }
            installed = Self.isInstalled
            progress = nil
            task = nil
        }
    }

    func cancel() { task?.cancel() }

    func remove() {
        for f in [Self.speech, Self.voice] { try? FileManager.default.removeItem(at: Self.path(f)) }
        installed = Self.isInstalled
    }

    private func fetch(_ file: File) async throws {
        let dest = Self.path(file)
        if let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size]) as? NSNumber, size.int64Value == file.bytes { return }
        let delegate = Progress { [weak self] done in
            Task { @MainActor in
                guard let self, self.progress != nil else { return }
                self.progress = min(1, Double(done) / Double(file.bytes))
            }
        }
        let (temp, response) = try await URLSession.shared.download(from: Self.source(file), delegate: delegate)
        defer { try? FileManager.default.removeItem(at: temp) }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw DownloadError.badResponse(http.statusCode) }
        let sum = try await Task.detached { try Self.sha256(temp) }.value
        try Task.checkCancellation()
        guard sum == file.sha256 else { throw DownloadError.badChecksum }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: temp, to: dest)
    }

    nonisolated static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private final class Progress: NSObject, URLSessionTaskDelegate {
        let report: (Int64) -> Void
        private var observation: NSKeyValueObservation?
        init(_ report: @escaping (Int64) -> Void) { self.report = report }
        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            observation = task.observe(\.countOfBytesReceived) { [report] t, _ in report(t.countOfBytesReceived) }
        }
    }
}
