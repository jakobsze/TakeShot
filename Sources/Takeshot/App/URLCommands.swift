import Foundation
import AppKit

/// Automation through `takeshot://` links, e.g. from Shortcuts ("Open URLs"),
/// a launcher or a shell (`open takeshot://record`):
///
/// - `takeshot://record` starts a recording with the pill's current choices
///   (`?source=display|window|area|iphone` picks the source first)
/// - `takeshot://stop`, `takeshot://toggle`, `takeshot://pause`,
///   `takeshot://resume`, `takeshot://cancel`
/// - `takeshot://recordings` shows the Recordings window
/// - `takeshot://open-folder` opens the recordings folder in Finder
/// - `takeshot://open-last` opens the newest recording in the editor
enum URLCommand: String, CaseIterable {
    case record, stop, toggle, pause, resume, cancel, recordings
    case openFolder = "open-folder"
    case openLast = "open-last"

    static let scheme = "takeshot"
}

@MainActor
enum URLCommands {
    /// Set by the recording pill once it is on screen.
    static var handler: ((URLCommand, [String: String]) -> Void)? {
        didSet { flush() }
    }
    private static var queued: [(URLCommand, [String: String])] = []

    static func handle(_ url: URL) {
        guard url.scheme?.lowercased() == URLCommand.scheme else { return }
        // takeshot://record and takeshot:record both work.
        let name = (url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))).lowercased()
        guard let command = URLCommand(rawValue: name) else {
            NSLog("URLCommands: unknown command \(url.absoluteString)")
            return
        }
        var params: [String: String] = [:]
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            params[item.name.lowercased()] = item.value ?? ""
        }
        queued.append((command, params))
        flush()
    }

    private static func flush() {
        guard let handler else { return }
        let pending = queued
        queued = []
        for (command, params) in pending { handler(command, params) }
    }
}
