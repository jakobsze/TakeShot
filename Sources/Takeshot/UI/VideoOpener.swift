import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Opens existing videos as projects: from the menus, the Recordings window, a drop, or Finder's
/// "Open With". One at a time; a small window with Cancel appears when a file needs converting.
@MainActor
final class VideoOpener: ObservableObject {
    static let shared = VideoOpener()

    @Published private(set) var fileName = ""
    @Published private(set) var progress = 0.0

    /// Opens an editor window; set by the recording pill once it is on screen.
    var openProject: ((URL) -> Void)? { didSet { next() } }
    /// Videos wait while a recording runs, so the editor doesn't appear in it.
    var isPaused = false { didSet { next() } }

    private var queue: [URL] = []
    private var current: Task<Void, Never>?
    private var panel: NSWindow?

    func choose() {
        NSApp.activate(ignoringOtherApps: true)
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.movie]
        picker.allowsMultipleSelection = true
        picker.message = "Choose a video to edit. The original file stays as it is."
        picker.prompt = "Open"
        if picker.runModal() == .OK { open(picker.urls) }
    }

    func open(_ urls: [URL]) {
        queue.append(contentsOf: urls)
        next()
    }

    func cancel() {
        queue = []
        current?.cancel()
    }

    private func next() {
        guard current == nil, !isPaused, let openProject, !queue.isEmpty else { return }
        let source = queue.removeFirst()
        fileName = source.lastPathComponent
        progress = 0
        current = Task {
            // Most files open at once; the window is only for those that take a while.
            let showing = Task {
                try await Task.sleep(nanoseconds: 500_000_000)
                showPanel()
            }
            do {
                let folder = try await VideoImporter.makeProject(from: source, in: AppSettings.shared.projectsFolder,
                                                                 style: AppSettings.shared.styleForNewProject()) { value in
                    Task { @MainActor in VideoOpener.shared.progress = value }
                }
                showing.cancel()
                hidePanel()
                NSApp.activate(ignoringOtherApps: true)
                openProject(folder)
                NotificationCenter.default.post(name: Self.didAddProject, object: nil)
            } catch {
                showing.cancel()
                hidePanel()
                if !Task.isCancelled { showError(error) }
            }
            current = nil
            next()
        }
    }

    static let didAddProject = Notification.Name("TakeshotDidAddProject")

    private func showError(_ error: Error) {
        NSLog("VideoOpener: \(error.localizedDescription)")
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "This video can't be opened"
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    private func showPanel() {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Opening Video"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: OpeningVideoView(opener: self).appStyle())
        window.setContentSize(window.contentView?.fittingSize ?? NSSize(width: 380, height: 130))
        window.center()
        window.makeKeyAndOrderFront(nil)
        panel = window
    }

    private func hidePanel() {
        panel?.close()
        panel = nil
    }
}

private struct OpeningVideoView: View {
    @ObservedObject var opener: VideoOpener

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Preparing “\(opener.fileName)”").font(.headline).lineLimit(1).truncationMode(.middle)
            ProgressView(value: opener.progress)
            HStack {
                Text("The original file stays as it is.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { opener.cancel() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .panelBackground()
    }
}
