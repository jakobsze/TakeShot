import Foundation
import Darwin

/// Listens for the connector while the user allows it (Settings › AI Apps) and runs its tool calls.
@MainActor
final class AIServer: ObservableObject {
    static let shared = AIServer()

    struct Activity: Identifiable {
        let id = UUID()
        let date = Date()
        let client: String
        let text: String
    }

    /// What AI apps did since Takeshot opened, newest first.
    @Published private(set) var activity: [Activity] = []
    @Published private(set) var problem: String?

    private var listener: Int32 = -1
    private var source: DispatchSourceRead?
    private let queue = DispatchQueue(label: "takeshot.ai", attributes: .concurrent)

    /// Starts or stops to match the setting.
    func update() {
        if AppSettings.shared.aiAccess { start() } else { stop() }
    }

    private func start() {
        guard source == nil else { return }
        problem = nil
        let path = AISocket.path
        // Another copy of Takeshot is already answering.
        if let other = AISocket.connect(path) {
            close(other)
            problem = "Another copy of Takeshot is already connected to AI apps. Quit it, then turn this off and on."
            return
        }
        _ = PresetStore.supportFolder
        unlink(path)
        guard var address = AISocket.address(path) else { problem = "The path to Takeshot's support folder is too long."; return }
        let fd = AISocket.make()
        let mask = umask(0o077)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(mask)
        guard fd >= 0, bound == 0, listen(fd, 16) == 0 else {
            problem = "Couldn't start: \(String(cString: strerror(errno)))"
            if fd >= 0 { close(fd) }
            return
        }
        chmod(path, 0o600)
        listener = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [queue] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            queue.async { Self.serve(client) }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    func stop() {
        guard let source else { return }
        source.cancel()
        self.source = nil
        listener = -1
        unlink(AISocket.path)
    }

    private nonisolated static func serve(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // A client that connects and never asks anything doesn't keep a thread.
        var wait = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        guard AISocket.isThisUser(fd), let line = AISocket.readLine(from: fd, limit: 4 << 20),
              let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let name = request["name"] as? String else { close(fd); return }
        let arguments = request["arguments"] as? [String: Any] ?? [:]
        let client = request["client"] as? String ?? "An AI app"
        Task { @MainActor in
            let result = await shared.run(name, arguments, client: client)
            DispatchQueue.global().async {
                if var data = try? JSONSerialization.data(withJSONObject: result.json, options: .withoutEscapingSlashes) {
                    data.append(10)
                    _ = AISocket.write(data, to: fd)
                }
                close(fd)
            }
        }
    }

    private func run(_ name: String, _ arguments: [String: Any], client: String) async -> AIToolResult {
        guard AppSettings.shared.aiAccess else { return .failure(AIToolCatalog.offMessage) }
        guard let tool = AIToolCatalog.tools.first(where: { $0.name == name }) else { return .failure("There is no tool called \(name).") }
        do {
            let result = try await AITools.shared.run(name, AIArguments(arguments, allowed: tool.parameterNames))
            note(client, tool.title)
            return result
        } catch {
            note(client, "\(tool.title): didn't work")
            return .failure(error.localizedDescription)
        }
    }

    private func note(_ client: String, _ text: String) {
        activity.insert(Activity(client: Self.displayName(client), text: text), at: 0)
        if activity.count > 30 { activity.removeLast(activity.count - 30) }
    }

    /// Apps introduce themselves with technical names.
    static func displayName(_ client: String) -> String {
        let name = client.lowercased()
        if name.contains("claude") { return name.contains("code") ? "Claude Code" : "Claude" }
        if name.contains("codex") || name.contains("chatgpt") || name.contains("openai") { return "ChatGPT" }
        return client
    }
}

struct AIToolResult {
    var content: [[String: Any]]
    var isError = false

    var json: [String: Any] { ["content": content, "isError": isError] }

    static func text(_ text: String) -> AIToolResult { AIToolResult(content: [["type": "text", "text": text]]) }
    static func failure(_ text: String) -> AIToolResult { AIToolResult(content: [["type": "text", "text": text]], isError: true) }

    /// Compact JSON: AI apps read it well and it costs the user less than an indented one.
    static func object(_ object: [String: Any]) -> AIToolResult {
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return .text(data.map { String(decoding: $0, as: UTF8.self) } ?? "{}")
    }
}

struct AIToolError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// A tool call's arguments, with clear messages when one is missing or wrong.
struct AIArguments {
    let values: [String: Any]
    private let unknown: [String]

    init(_ values: [String: Any], allowed: Set<String>) {
        self.values = values.filter { !($0.value is NSNull) }
        unknown = values.keys.filter { !allowed.contains($0) }.sorted()
    }

    func checkNames() throws {
        if !unknown.isEmpty { throw AIToolError("Unknown parameter: \(unknown.joined(separator: ", ")).") }
    }

    func has(_ key: String) -> Bool { values[key] != nil }

    func string(_ key: String) throws -> String? {
        guard let value = values[key] else { return nil }
        guard let text = value as? String else { throw AIToolError("“\(key)” must be text.") }
        return text
    }

    func requiredString(_ key: String) throws -> String {
        guard let text = try string(key), !text.isEmpty else { throw AIToolError("“\(key)” is missing.") }
        return text
    }

    func number(_ key: String) throws -> Double? {
        guard let value = values[key] else { return nil }
        // A JSON true is also an NSNumber.
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { throw AIToolError("“\(key)” must be a number.") }
        return n.doubleValue
    }

    func requiredNumber(_ key: String) throws -> Double {
        guard let n = try number(key) else { throw AIToolError("“\(key)” is missing.") }
        return n
    }

    func bool(_ key: String) throws -> Bool? {
        guard let value = values[key] else { return nil }
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw AIToolError("“\(key)” must be true or false.") }
        return n.boolValue
    }

    func choice<T: RawRepresentable & CaseIterable>(_ key: String, _ type: T.Type) throws -> T? where T.RawValue == String {
        guard let text = try string(key) else { return nil }
        guard let value = T(rawValue: text) else { throw AIToolError("“\(key)” must be one of: \(T.allCases.map(\.rawValue).joined(separator: ", ")).") }
        return value
    }

    func objects(_ key: String, allowed: Set<String>) throws -> [AIArguments] {
        guard let value = values[key] else { return [] }
        guard let list = value as? [[String: Any]] else { throw AIToolError("“\(key)” must be a list of objects.") }
        let items = list.map { AIArguments($0, allowed: allowed) }
        for item in items { try item.checkNames() }
        return items
    }

    func strings(_ key: String) throws -> [String] {
        guard let value = values[key] else { return [] }
        guard let list = value as? [String] else { throw AIToolError("“\(key)” must be a list of texts.") }
        return list
    }

    func ids(_ key: String) throws -> Set<UUID> {
        Set(try strings(key).map { text in
            guard let id = UUID(uuidString: text) else { throw AIToolError("“\(text)” isn't an id. Use the ids from get_recording.") }
            return id
        })
    }

    func id() throws -> UUID {
        guard let id = UUID(uuidString: try requiredString("id")) else { throw AIToolError("“id” must be an id from get_recording.") }
        return id
    }

    func hex(_ key: String) throws -> String? {
        guard let text = try string(key) else { return nil }
        guard let hex = Self.hex(text) else { throw AIToolError("“\(key)” must be a colour like FF4F00.") }
        return hex
    }

    static func hex(_ text: String) -> String? {
        let hex = (text.hasPrefix("#") ? String(text.dropFirst()) : text).uppercased()
        return hex.count == 6 && hex.allSatisfy(\.isHexDigit) ? hex : nil
    }
}
