import SwiftUI
import AVFoundation
import AppKit

struct ProjectSummary: Identifiable, Hashable {
    let folder: URL
    let name: String
    let date: Date
    let duration: Double
    var id: URL { folder }
}

@MainActor
final class ProjectLibrary: ObservableObject {
    @Published private(set) var projects: [ProjectSummary] = []
    @Published var search = ""
    /// Unfinished takes already tried once this launch (see `ProjectRecovery`).
    private static var recoveryTried: Set<URL> = []

    func reload() {
        let root = AppSettings.shared.projectsFolder
        let unfinished = ProjectRecovery.candidates(in: root).filter { !Self.recoveryTried.contains($0) }
        if !unfinished.isEmpty {
            Self.recoveryTried.formUnion(unfinished)
            Task {
                for folder in unfinished { await ProjectRecovery.recover(folder: folder) }
                reload()
            }
        }
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        projects = folders.compactMap { folder in
            guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(Project.fileName).path),
                  let project = try? Project.load(from: folder) else { return nil }
            let date = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? project.createdAt
            return ProjectSummary(folder: folder, name: project.name, date: date, duration: project.clipMap.outputDuration)
        }
        .sorted { $0.date > $1.date }
    }

    var filtered: [ProjectSummary] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return projects }
        return projects.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    func rename(_ project: ProjectSummary, to name: String) {
        guard var p = try? Project.load(from: project.folder) else { return }
        p.name = name
        try? p.save(to: project.folder)
        reload()
    }

    func duplicate(_ project: ProjectSummary) {
        let dest = project.folder.deletingLastPathComponent().appendingPathComponent(project.folder.lastPathComponent + " copy")
        try? FileManager.default.copyItem(at: project.folder, to: dest)
        if var p = try? Project.load(from: dest) {
            p.name += " copy"
            try? p.save(to: dest)
        }
        reload()
    }

    func moveToTrash(_ project: ProjectSummary) {
        ProjectLoader.evict(folder: project.folder)
        try? FileManager.default.trashItem(at: project.folder, resultingItemURL: nil)
        reload()
    }

    static func thumbnail(for folder: URL) async -> NSImage? {
        let thumbURL = folder.appendingPathComponent("thumbnail.jpg")
        if let image = NSImage(contentsOf: thumbURL) { return image }
        // An opened video keeps its own file type.
        let screen = (try? Project.load(from: folder))?.screenFileName ?? "screen.mov"
        let asset = AVURLAsset(url: folder.appendingPathComponent(screen))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        guard let cg = try? await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        if let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.75]) {
            try? data.write(to: thumbURL)
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

struct ProjectsWindow: View {
    @StateObject private var library = ProjectLibrary()
    @Environment(\.openWindow) private var openWindow
    @State private var renaming: ProjectSummary?
    @State private var renameDraft = ""
    @State private var trashing: ProjectSummary?
    @State private var showSupportBanner = Support.isBannerVisible
    @State private var showCombine = false
    @State private var isDropTarget = false

    var body: some View {
        VStack(spacing: 0) {
            // Donation banner, pinned below the toolbar (stays put while scrolling).
            if showSupportBanner {
                SupportBanner {
                    Support.snoozeBanner()
                    withAnimation { showSupportBanner = false }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if library.filtered.isEmpty {
                VStack(spacing: 10) {
                    symbolImage("film.stack", size: 48).font(.system(size: 40)).foregroundStyle(.secondary)
                    Text(library.projects.isEmpty ? "No recordings yet" : "No matches").font(.headline)
                    Text("Recordings are saved to \(AppSettings.shared.projectsFolder.path)").font(.caption).foregroundStyle(.secondary)
                    if library.projects.isEmpty {
                        Button("Open Video…") { VideoOpener.shared.choose() }.padding(.top, 6)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 16)], spacing: 16) {
                        ForEach(library.filtered) { project in projectCard(project) }
                    }
                    .padding(16)
                }
            }
        }
        .frame(minWidth: 620, minHeight: 420)
        .panelBackground()
        .flatTitleBar()
        .navigationTitle("Recordings")
        .navigationSubtitle("\(library.projects.count) recordings")
        .searchable(text: $library.search, placement: .toolbar, prompt: "Search recordings")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    VideoOpener.shared.choose()
                } label: { Label("Open Video", symbol: "film") }
                    .toolbarButton()
                    .tip("Edit an existing video (or drop one here)")
                Button {
                    library.reload()
                } label: { Label("Refresh", symbol: "arrow.clockwise") }
                    .toolbarButton()
                    .tip("Refresh")
                Button {
                    showCombine = true
                } label: { Label("Combine", symbol: "rectangle.stack.badge.plus") }
                    .toolbarButton()
                    .tip("Combine several recordings (takes) into one project")
                    .disabled(library.projects.count < 2)
                Button {
                    NSWorkspace.shared.open(AppSettings.shared.projectsFolder)
                } label: { Label("Show in Finder", symbol: "folder") }
                    .toolbarButton()
                    .tip("Open the recordings folder in Finder")
            }
            .flatItems()
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter { $0.isFileURL && !$0.hasDirectoryPath }
            VideoOpener.shared.open(files)
            return !files.isEmpty
        } isTargeted: { isDropTarget = $0 }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.accent, lineWidth: 2).padding(4).allowsHitTesting(false)
            }
        }
        .onAppear { library.reload() }
        .onReceive(NotificationCenter.default.publisher(for: VideoOpener.didAddProject)) { _ in library.reload() }
        .sheet(isPresented: $showCombine) {
            CombineTakesSheet(library: library, isPresented: $showCombine) { folder in openWindow(value: folder) }
        }
        .alert("Rename recording", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameDraft)
            Button("Rename") {
                if let renaming { library.rename(renaming, to: renameDraft) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmationDialog("Move “\(trashing?.name ?? "")” to the Trash?", isPresented: Binding(get: { trashing != nil }, set: { if !$0 { trashing = nil } })) {
            Button("Move to Trash", role: .destructive) {
                if let trashing { library.moveToTrash(trashing) }
                trashing = nil
            }
        } message: {
            Text("You can restore it from the Trash later.")
        }
    }

    private func projectCard(_ project: ProjectSummary) -> some View {
        ProjectCard(project: project)
            .onTapGesture(count: 2) { openWindow(value: project.folder) }
            .contextMenu {
                Button("Open") { openWindow(value: project.folder) }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([project.folder]) }
                Button("Rename…") {
                    renameDraft = project.name
                    renaming = project
                }
                Button("Duplicate") { library.duplicate(project) }
                Button("Combine with Other Recordings…") { showCombine = true }
                Divider()
                Button("Move to Trash", role: .destructive) { trashing = project }
            }
    }
}

/// Picks recordings (in order) to join into a new project (`TakeMerger`).
private struct CombineTakesSheet: View {
    @ObservedObject var library: ProjectLibrary
    @Binding var isPresented: Bool
    let open: (URL) -> Void
    @State private var chosen: [URL] = []
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Combine recordings").font(.title2.weight(.semibold))
            Text("Pick takes in the order they should play. They are joined into a new recording; the originals stay as they are. Takes must have the same size.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List(library.projects) { project in
                let index = chosen.firstIndex(of: project.folder)
                Button {
                    if let index { chosen.remove(at: index) } else { chosen.append(project.folder) }
                } label: {
                    HStack {
                        symbolImage(index.map { "\($0 + 1).circle.fill" } ?? "circle")
                            .foregroundStyle(index == nil ? Color.secondary : Theme.accent)
                        Text(project.name).lineLimit(1)
                        Spacer()
                        Text(formatTime(project.duration, tenths: false)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .frame(height: 280)
            if let error {
                Label(error, symbol: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            HStack {
                if working { ProgressView().controlSize(.small); Text("Combining…").foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel") { isPresented = false }.keyboardShortcut(.cancelAction).disabled(working)
                Button("Combine \(chosen.count) Recordings") { combine() }
                    .prominentButton()
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen.count < 2 || working)
            }
        }
        .padding(20)
        .frame(width: 520)
        .panelBackground()
        .appStyle()
    }

    private func combine() {
        working = true
        error = nil
        let folders = chosen
        let destination = ProjectPaths.newProjectFolder()
        Task {
            do {
                let result = try await TakeMerger.merge(folders, into: destination)
                working = false
                library.reload()
                isPresented = false
                open(result)
            } catch {
                try? FileManager.default.removeItem(at: destination)
                working = false
                self.error = error.localizedDescription
            }
        }
    }
}

private struct ProjectCard: View {
    let project: ProjectSummary
    @State private var thumbnail: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let thumbnail {
                        Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle().fill(Color.gray.opacity(0.25))
                    }
                }
                .frame(height: 130)
                .clipped()
                Text(formatTime(project.duration, tenths: false))
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.ultraThinMaterial, in: Capsule(style: .continuous))
                    .padding(6)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text(project.name).font(.callout.weight(.medium)).lineLimit(1)
            Text(project.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .task(id: project.folder) { thumbnail = await ProjectLibrary.thumbnail(for: project.folder) }
    }
}

/// The standard macOS Settings window (⌘,), with toolbar tabs.
/// Which Settings tab shows, so other windows can open the right one.
@MainActor
final class SettingsPages: ObservableObject {
    static let shared = SettingsPages()
    /// Dev hook: TAKESHOT_TEST_SETTINGS_TAB=ai opens on that tab.
    @Published var current = ProcessInfo.processInfo.environment["TAKESHOT_TEST_SETTINGS_TAB"] ?? "general"
}

struct SettingsView: View {
    @ObservedObject private var pages = SettingsPages.shared

    var body: some View {
        TabView(selection: $pages.current) {
            GeneralSettingsTab()
                .tabItem { Label("General", symbol: "gearshape") }
                .tag("general")
            RecordingSettingsTab()
                .tabItem { Label("Recording", symbol: "record.circle") }
                .tag("recording")
            NewProjectSettingsTab()
                .tabItem { Label("New Projects", symbol: "doc.badge.plus") }
                .tag("new")
            ShortcutsSettingsTab(store: .shared)
                .tabItem { Label("Shortcuts", symbol: "keyboard") }
                .tag("shortcuts")
            AccountsSettingsTab()
                .tabItem { Label("Accounts", symbol: "person.crop.circle") }
                .tag("accounts")
            AIAppsSettingsTab()
                .tabItem { Label("AI Apps", symbol: "link") }
                .tag("ai")
        }
        .frame(width: 540)
        .onAppear {
            // Dev hook: TAKESHOT_TEST_SETTINGS_PICTURE=<file.png> draws this window there.
            guard let path = ProcessInfo.processInfo.environment["TAKESHOT_TEST_SETTINGS_PICTURE"] else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let view = NSApp.windows.filter({ $0.isVisible && $0.frame.width >= 540 }).max(by: { $0.frame.height < $1.frame.height })?.contentView?.superview,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
    }
}

private struct GeneralSettingsTab: View {
    @ObservedObject private var settings = AppSettings.shared
    @StateObject private var permissions = PermissionsModel()

    var body: some View {
        Form {
            Section {
                LabeledContent("Projects folder") {
                    HStack {
                        Text(settings.projectsFolderPath).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Button("Change…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            panel.canCreateDirectories = true
                            if panel.runModal() == .OK, let url = panel.url { settings.projectsFolderPath = url.path }
                        }
                    }
                }
                Toggle("Show in Dock", isOn: $settings.showInDock)
                Toggle("Launch at login", isOn: $settings.launchAtLogin)
            }
            UpdateSettingsSection()
            Section("Permissions") {
                PermissionRows(model: permissions)
                Text("Speech Recognition (captions) is asked for the first time you make captions. Screen Recording and Input Monitoring take effect after Takeshot restarts.")
                    .font(.callout).foregroundStyle(.secondary)
                Button("Open Privacy & Security…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy")!)
                }
            }
        }
        .formStyle(.grouped)
        .panelForm()
        .frame(height: 620)
        .onAppear { permissions.start() }
        .onDisappear { permissions.stop() }
    }
}

private struct RecordingSettingsTab: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        Form {
            Section("Capture") {
                Picker("Countdown", selection: $settings.countdownSeconds) {
                    Text("Off").tag(0)
                    Text("3 seconds").tag(3)
                    Text("5 seconds").tag(5)
                    Text("10 seconds").tag(10)
                }
                Picker("Frame rate", selection: $settings.recordingFps) {
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
                Toggle("High quality capture", isOn: $settings.highQualityCapture)
                    .help("Up to 4K with a higher bitrate")
                Picker("Camera quality", selection: $settings.cameraQuality) {
                    ForEach(CameraQuality.allCases) { Text($0.label).tag($0) }
                }
                .help("A camera that can't record this size uses its next size down")
                Toggle("Record keystrokes", isOn: $settings.recordKeystrokes)
                    .help("Needed for shortcut overlays")
                Toggle("Create automatic zooms from clicks", isOn: $settings.createAutomaticZooms)
            }
            Section("While recording") {
                Toggle("Hide desktop icons", isOn: $settings.hideDesktopIcons)
                Toggle("Hide Dock icon", isOn: $settings.hideDockIconWhileRecording)
                Toggle("Show recording controls", isOn: $settings.showRecordingWidget)
                Toggle("Show camera preview", isOn: $settings.showCameraPreview)
                Toggle("Play start and stop sounds", isOn: $settings.playRecordingSounds)
            }
            Section {
                Picker("After recording", selection: $settings.afterRecording) {
                    ForEach(AfterRecordingAction.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
        }
        .formStyle(.grouped)
        .panelForm()
        .frame(height: 520)
    }
}

private struct NewProjectSettingsTab: View {
    @ObservedObject private var settings = AppSettings.shared
    @State private var presets = PresetStore.names()

    var body: some View {
        Form {
            Section {
                Picker("Start with preset", selection: Binding(get: { settings.defaultPresetName ?? "" }, set: { settings.defaultPresetName = $0.isEmpty ? nil : $0 })) {
                    Text("Built-in defaults").tag("")
                    ForEach(presets, id: \.self) { Text($0).tag($0) }
                }
                Toggle("Otherwise start with my last used settings", isOn: $settings.useLastStyleForNewProjects)
            } footer: {
                Text("Save presets from the Presets menu in the editor toolbar.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .panelForm()
        .frame(height: 200)
        .onAppear { presets = PresetStore.names() }
    }
}

struct ShortcutsSettingsTab: View {
    @ObservedObject var store: ShortcutStore

    var body: some View {
        Form {
            Section("Anywhere") {
                ForEach(ShortcutAction.global) { ShortcutRow(action: $0, store: store) }
            }
            Section("Editor") {
                ForEach(ShortcutAction.editor) { ShortcutRow(action: $0, store: store) }
                LabeledContent("Play / pause") { Text("Space").monospaced() }
                LabeledContent("Delete selection") { Text("⌫").monospaced() }
                LabeledContent("Previous / next frame") { Text("← →").monospaced() }
                LabeledContent("Undo / redo") { Text("⌘Z  ⇧⌘Z").monospaced() }
            }
            Section {
                Button("Reset all shortcuts") { store.resetAll() }.disabled(store.changes.isEmpty)
            } footer: {
                Text("Click a shortcut and press the new keys. Space, ⌫, the arrows and undo can't be changed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Automation") {
                Text("Open these links from Shortcuts (Open URLs), a launcher or Terminal (open takeshot://record):")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach([("takeshot://record", "Start recording (?source=display, window or area)"),
                         ("takeshot://stop", "Stop and save"),
                         ("takeshot://toggle", "Start or stop"),
                         ("takeshot://pause  ·  resume  ·  cancel", "Pause, resume or discard"),
                         ("takeshot://recordings", "Show the Recordings window"),
                         ("takeshot://open-last", "Open the newest recording"),
                         ("takeshot://open-folder", "Open the recordings folder")], id: \.0) { link, what in
                    LabeledContent(what) { Text(link).monospaced().textSelection(.enabled) }
                }
            }
        }
        .formStyle(.grouped)
        .panelForm()
        .frame(height: 560)
        .onDisappear { store.recording = nil }
    }
}

/// Cloud accounts used by "Upload and copy link" after export.
private struct AccountsSettingsTab: View {
    @State private var refresh = 0
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                ForEach(CloudService.allCases) { service in
                    LabeledContent {
                        if !service.isConfigured {
                            Text("Not set up in this build").foregroundStyle(.secondary)
                        } else if service.isSignedIn {
                            Button("Sign Out") { CloudAuth.shared.signOut(service); refresh += 1 }
                        } else {
                            Button("Sign In…") {
                                Task {
                                    do { try await CloudAuth.shared.signIn(service) } catch CloudError.cancelled {} catch { self.error = error.localizedDescription }
                                    refresh += 1
                                }
                            }
                        }
                    } label: {
                        Label(service.label, symbol: service.icon)
                    }
                }
                .id(refresh)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Videos go to your own account. Sign-in is kept in your Keychain. Google Drive and Dropbox links can be opened by anyone who has them.")
                    Link("Privacy policy", destination: URL(string: "https://takeshot.co/privacy.html")!)
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            if let error {
                Label(error, symbol: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
        .formStyle(.grouped)
        .panelForm()
        .frame(height: 300)
    }
}
