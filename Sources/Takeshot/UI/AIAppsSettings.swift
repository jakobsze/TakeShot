import SwiftUI
import AppKit

/// Settings › AI Apps: lets Claude, ChatGPT and others use Takeshot, and helps connect them.
struct AIAppsSettingsTab: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var server = AIServer.shared
    @State private var chatGPT = AIConnect.chatGPTState
    @State private var message: String?
    @State private var copied: String?

    var body: some View {
        Form {
            Section {
                Toggle("Let AI apps use Takeshot", isOn: $settings.aiAccess)
                Toggle("Let them start recordings", isOn: $settings.aiCanRecord)
                    .disabled(!settings.aiAccess)
                Text("Ask Claude or ChatGPT to cut, zoom, blur, caption and export your recordings. They can't delete a recording or upload anything, and you can undo every edit. A recording they start always shows a countdown first.")
                    .font(.callout).foregroundStyle(.secondary)
                Label("What they read or look at is sent to that AI company: pictures from the video, transcripts, names of recordings and windows. The recording itself stays on this Mac.", symbol: "exclamationmark.triangle")
                    .font(.callout)
                if let problem = server.problem { Text(problem).font(.callout).foregroundStyle(.red) }
            }
            Section("Connect") {
                if let warning = AIConnect.locationWarning {
                    Text(warning).font(.callout).foregroundStyle(.red)
                }
                row("Claude", "Opens Claude, which asks you to install Takeshot.") {
                    Button("Connect") { run { try AIConnect.connectClaude() } }
                }
                row("ChatGPT", chatGPT == .connected ? "Connected. Restart ChatGPT if it doesn't see Takeshot." : "Adds Takeshot to the ChatGPT app and Codex on this Mac.") {
                    switch chatGPT {
                    case .connected: Button("Disconnect") { run { try AIConnect.disconnectChatGPT() } }
                    case .notConnected: Button("Connect") { run { try AIConnect.connectChatGPT() } }
                    case .notInstalled: Text("Not on this Mac").foregroundStyle(.secondary)
                    }
                }
                row("Claude Code", "Paste this command into Terminal.") {
                    Button(copied == "code" ? "Copied" : "Copy command") { copy(AIConnect.claudeCodeCommand, "code") }
                }
                row("Other AI apps", "For apps that can use a local MCP server.") {
                    Button(copied == "other" ? "Copied" : "Copy settings") { copy(AIConnect.otherSettings, "other") }
                }
                if let message { Text(message).font(.callout).foregroundStyle(.secondary) }
            }
            .disabled(!settings.aiAccess || AIConnect.locationWarning != nil)
            Section("Try asking") {
                Text("“Cut the silences from my latest Takeshot recording, zoom in where I click, and export it.”")
                Text("“Blur the email address in my last recording and check that it's hidden.”")
            }
            .foregroundStyle(.secondary)
            if !server.activity.isEmpty {
                Section("Since Takeshot opened") {
                    ForEach(server.activity.prefix(8)) { item in
                        LabeledContent(item.text) { Text("\(item.client), \(item.date.formatted(date: .omitted, time: .shortened))") }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .panelForm()
        .frame(height: 620)
        .onAppear { chatGPT = AIConnect.chatGPTState }
    }

    private func row<Content: View>(_ title: String, _ detail: String, @ViewBuilder button: () -> Content) -> some View {
        LabeledContent {
            button()
        } label: {
            Text(title)
            Text(detail)
        }
    }

    private func run(_ action: () throws -> String) {
        do { message = try action() } catch { message = error.localizedDescription }
        chatGPT = AIConnect.chatGPTState
    }

    private func copy(_ text: String, _ key: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = key
    }
}

/// Tells AI apps where the connector is. Everything here runs only from a button in Settings.
enum AIConnect {
    static var program: String { Bundle.main.executablePath ?? "/Applications/Takeshot.app/Contents/MacOS/Takeshot" }

    /// The AI apps remember this place, so it has to stay.
    static var locationWarning: String? {
        let path = Bundle.main.bundlePath
        guard path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/") else { return nil }
        return "Move Takeshot to the Applications folder and open it from there first."
    }

    static var claudeCodeCommand: String { "claude mcp add --scope user takeshot -- \(shellQuoted(program)) \(AIBridge.flag)" }

    static var otherSettings: String {
        let object: [String: Any] = ["mcpServers": ["takeshot": ["command": program, "args": [AIBridge.flag]] as [String: Any]]]
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    static func shellQuoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    // MARK: Claude

    /// Makes Claude's own kind of extension file and opens it. Claude shows what it is and asks before installing.
    static func connectClaude() throws -> String {
        guard let claude = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") else {
            throw AIToolError("The Claude app isn't on this Mac. Get it from claude.com/download, then try again.")
        }
        let file = try makeExtension(in: FileManager.default.temporaryDirectory.appendingPathComponent("Takeshot-\(UUID().uuidString)"))
        NSWorkspace.shared.open([file], withApplicationAt: claude, configuration: NSWorkspace.OpenConfiguration())
        return "Click Install in Claude to finish."
    }

    static func makeExtension(in folder: URL) throws -> URL {
        let fm = FileManager.default
        let contents = folder.appendingPathComponent("contents"), server = contents.appendingPathComponent("server")
        try fm.createDirectory(at: server, withIntermediateDirectories: true)
        let script = server.appendingPathComponent("takeshot")
        try "#!/bin/sh\n# Starts the connector inside the Takeshot app.\nexec \(shellQuoted(program)) \(AIBridge.flag)\n".write(to: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let manifest: [String: Any] = [
            "manifest_version": "0.3", "name": "takeshot", "display_name": "Takeshot",
            "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
            "description": "Edit, export and make screen recordings in Takeshot on this Mac.",
            "long_description": "Works with the Takeshot app on this Mac. Turn it on in Takeshot: Settings, AI Apps. What Claude reads or looks at (pictures from the video, transcripts, names) is sent to Anthropic. The recording itself stays on the Mac.",
            "author": ["name": "Takeshot", "url": "https://takeshot.co"], "homepage": "https://takeshot.co", "icon": "icon.png",
            "server": ["type": "binary", "entry_point": "server/takeshot",
                       // Through sh, so it also starts if unpacking drops the script's permission to run.
                       "mcp_config": ["command": "/bin/sh", "args": ["${__dirname}/server/takeshot"], "env": [String: String]()] as [String: Any]] as [String: Any],
            "tools": AIToolCatalog.tools.map { ["name": $0.name, "description": $0.title] },
            "compatibility": ["platforms": ["darwin"]],
        ]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            .write(to: contents.appendingPathComponent("manifest.json"))
        if let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath).bitmap(side: 256) { try icon.write(to: contents.appendingPathComponent("icon.png")) }
        let file = folder.appendingPathComponent("Takeshot.mcpb")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", "-r", "-X", file.path, "."]
        zip.currentDirectoryURL = contents
        try zip.run()
        zip.waitUntilExit()
        guard zip.terminationStatus == 0 else { throw AIToolError("Couldn't make the file for Claude.") }
        return file
    }

    // MARK: ChatGPT and Codex (they share one settings file)

    enum ChatGPTState { case notInstalled, notConnected, connected }

    private static let begin = "# Takeshot (added by Takeshot, Settings, AI Apps)"
    private static let end = "# End of Takeshot"

    static var codexFolder: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex", isDirectory: true)
    }
    private static var config: URL { codexFolder.appendingPathComponent("config.toml").resolvingSymlinksInPath() }

    static var chatGPTState: ChatGPTState {
        guard FileManager.default.fileExists(atPath: codexFolder.path) else { return .notInstalled }
        return (try? String(contentsOf: config, encoding: .utf8)).map(hasTakeshot) == true ? .connected : .notConnected
    }

    private static func hasTakeshot(_ text: String) -> Bool {
        text.range(of: #"(?m)^\s*\[\s*mcp_servers\s*\.\s*"?takeshot"?\s*\]"#, options: .regularExpression) != nil
    }

    static func connectChatGPT() throws -> String {
        var text = ""
        if FileManager.default.fileExists(atPath: config.path) { text = try String(contentsOf: config, encoding: .utf8) }
        guard !hasTakeshot(text) else { return "ChatGPT already has Takeshot." }
        // A JSON string is also a valid TOML string.
        let path = String(decoding: try JSONSerialization.data(withJSONObject: program, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
        if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        text += "\n\(begin)\n[mcp_servers.takeshot]\ncommand = \(path)\nargs = [\"\(AIBridge.flag)\"]\n\(end)\n"
        try save(text)
        return "Quit and reopen ChatGPT to finish."
    }

    /// Removes only what `connectChatGPT` added.
    static func disconnectChatGPT() throws -> String {
        let text = try String(contentsOf: config, encoding: .utf8)
        guard let a = text.range(of: "\n\(begin)\n"), let b = text.range(of: "\(end)\n", range: a.upperBound..<text.endIndex) else {
            throw AIToolError("Takeshot was added by hand, so remove it in ChatGPT: Settings, MCP servers.")
        }
        try save(text.replacingCharacters(in: a.lowerBound..<b.upperBound, with: ""))
        return "Takeshot was removed. Quit and reopen ChatGPT to finish."
    }

    /// Keeps the file's permissions: it may hold keys.
    private static func save(_ text: String) throws {
        let fm = FileManager.default
        let mode = (try? fm.attributesOfItem(atPath: config.path)[.posixPermissions]) ?? 0o600
        try text.write(to: config, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: config.path)
    }
}

private extension NSImage {
    func bitmap(side: Int) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}

/// In the editor's toolbar, left of Export: opens Settings on the AI Apps page.
struct AIToolbarButton: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        Button {
            SettingsPages.shared.current = "ai"
            openAppSettings()
        } label: {
            HStack(spacing: 6) {
                if settings.aiAccess { Circle().fill(.green).frame(width: 7, height: 7) } else { symbolImage("link") }
                Text(settings.aiAccess ? "AI on" : "Connect AI")
            }
        }
        .fixedSize()
        .toolbarButton()
        .tip(settings.aiAccess ? "AI apps can use Takeshot. Click to change it." : "Let Claude or ChatGPT edit your recordings")
    }
}
