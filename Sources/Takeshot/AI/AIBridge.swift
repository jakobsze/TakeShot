import Foundation
import AppKit
import Darwin

/// Starts either the app or, with `--mcp`, the small connector that AI apps run.
@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains(AIBridge.flag) { AIBridge.run() }
        TakeshotApp.main()
    }
}

/// Where the connector and the app meet: a socket only this user can open.
enum AISocket {
    static let enabledKey = "aiAccess"

    static var path: String {
        if let path = ProcessInfo.processInfo.environment["TAKESHOT_AI_SOCKET"] { return path }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Takeshot/ai.sock").path
    }

    static func address(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    static func make() -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    /// nil when nothing is listening.
    static func connect(_ path: String = path) -> Int32? {
        guard var address = address(path) else { return nil }
        let fd = make()
        guard fd >= 0 else { return nil }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if result == 0 { return fd }
        close(fd)
        return nil
    }

    static func isThisUser(_ fd: Int32) -> Bool {
        var uid = uid_t(), gid = gid_t()
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }

    static func write(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + sent, raw.count - sent)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return false }
                sent += n
            }
            return true
        }
    }

    /// One line, without its newline. nil at the end, on an error, or over `limit`.
    static func readLine(from fd: Int32, limit: Int) -> Data? {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while data.count <= limit {
            let n = read(fd, &chunk, chunk.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return data.isEmpty ? nil : data }
            if let end = chunk[0..<n].firstIndex(of: 10) {
                data.append(contentsOf: chunk[0..<end])
                return data
            }
            data.append(contentsOf: chunk[0..<n])
        }
        return nil
    }
}

/// The connector: Claude or ChatGPT starts `Takeshot --mcp` and talks to it over stdin and stdout
/// (Model Context Protocol, one JSON message per line). It answers what it can itself and passes
/// tool calls to the running app, opening it when needed. No window, no Dock icon.
enum AIBridge {
    static let flag = "--mcp"
    static let protocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private static let output = NSLock()
    private static let launching = NSLock()
    private static let clientLock = NSLock()
    private static var client = "An AI app"

    static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        let work = DispatchGroup()
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else {
                send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Not valid JSON"]])
                continue
            }
            guard let message = object as? [String: Any], let method = message["method"] as? String else {
                send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "Not a request"]])
                continue
            }
            // Without an id it's a notification: nothing to answer.
            guard let id = message["id"], !(id is NSNull) else { continue }
            let params = message["params"] as? [String: Any] ?? [:]
            if method == "tools/call" {
                // Its own thread, so a slow tool doesn't hold up the others.
                work.enter()
                let thread = Thread { reply(id, call(params)); work.leave() }
                thread.stackSize = 1 << 20
                thread.start()
            } else {
                answer(id, method, params)
            }
        }
        _ = work.wait(timeout: .now() + 5)
        exit(0)
    }

    private static func answer(_ id: Any, _ method: String, _ params: [String: Any]) {
        switch method {
        case "initialize":
            if let info = params["clientInfo"] as? [String: Any], let name = (info["title"] ?? info["name"]) as? String {
                clientLock.withLock { client = String(name.prefix(60)) }
            }
            let asked = params["protocolVersion"] as? String ?? ""
            reply(id, [
                "protocolVersion": protocolVersions.contains(asked) ? asked : protocolVersions[1],
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "takeshot", "title": "Takeshot",
                               "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"],
                "instructions": AIToolCatalog.instructions,
            ])
        case "ping": reply(id, [String: Any]())
        case "tools/list": reply(id, ["tools": AIToolCatalog.tools.map(\.json)])
        default: send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Unknown method \(method)"]])
        }
    }

    private static func reply(_ id: Any, _ result: [String: Any]) { send(["jsonrpc": "2.0", "id": id, "result": result]) }

    private static func send(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message, options: .withoutEscapingSlashes) else { return }
        data.append(10)
        output.withLock { _ = AISocket.write(data, to: STDOUT_FILENO) }
    }

    /// The tool's result, or a plain explanation the AI can pass on.
    private static func call(_ params: [String: Any]) -> [String: Any] {
        guard let fd = connectToApp() else {
            return AIToolResult.failure(isOn ? "Takeshot didn't answer. Ask the user to open Takeshot, then try again." : AIToolCatalog.offMessage).json
        }
        defer { close(fd) }
        let request: [String: Any] = ["client": clientLock.withLock { client }, "name": params["name"] ?? "", "arguments": params["arguments"] ?? [String: Any]()]
        guard var data = try? JSONSerialization.data(withJSONObject: request) else { return AIToolResult.failure("Not a valid request.").json }
        data.append(10)
        guard AISocket.isThisUser(fd), AISocket.write(data, to: fd), let line = AISocket.readLine(from: fd, limit: 64 << 20),
              let result = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return AIToolResult.failure("Takeshot closed before it finished. Try again.").json
        }
        return result
    }

    private static var isOn: Bool {
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        return UserDefaults.standard.bool(forKey: AISocket.enabledKey)
    }

    private static func connectToApp() -> Int32? {
        if let fd = AISocket.connect() { return fd }
        // A test socket belongs to a test copy, which is never opened from here.
        guard ProcessInfo.processInfo.environment["TAKESHOT_AI_SOCKET"] == nil, isOn else { return nil }
        // One launch for several calls that arrive together.
        return launching.withLock {
            if let fd = AISocket.connect() { return fd }
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["-g", Bundle.main.bundlePath]
            open.standardOutput = FileHandle.nullDevice
            open.standardError = FileHandle.nullDevice
            guard (try? open.run()) != nil else { return nil }
            for _ in 0..<80 {
                usleep(250_000)
                if let fd = AISocket.connect() { return fd }
            }
            return nil
        }
    }
}
