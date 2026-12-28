import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ExportSheet: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var job: ExportJob
    @Binding var isPresented: Bool
    @ObservedObject private var appSettings = AppSettings.shared
    @StateObject private var upload = CloudUploadJob()
    @State private var copiedVideo = false
    /// Set by the Upload button: upload to this service as soon as the export finishes.
    @State private var uploadAfterExport: CloudService?
    /// The temporary file an Upload export renders to; deleted when the sheet closes.
    @State private var temporaryExport: URL?
    @State private var presets = ExportPresetStore.all()
    @State private var showSavePreset = false
    @State private var presetNameDraft = ""

    private var settings: ExportSettings { model.project.export }

    private func binding<T>(_ keyPath: WritableKeyPath<ExportSettings, T>) -> Binding<T> {
        Binding(get: { model.project.export[keyPath: keyPath] },
                set: { v in model.mutate("export") { $0.export[keyPath: keyPath] = v } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Export").font(.title2.weight(.semibold))

            switch job.status {
            case .idle, .cancelled, .failed:
                form
                if case .failed(let message) = job.status {
                    Label(message, symbol: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { isPresented = false }.keyboardShortcut(.cancelAction)
                    Menu {
                        ForEach(CloudService.allCases) { service in
                            Button { exportAndUpload(to: service) } label: {
                                Label(service.isConfigured ? service.label : "\(service.label) (not set up)", symbol: service.icon)
                            }
                            .disabled(!service.isConfigured)
                        }
                    } label: {
                        Label("Upload", symbol: "icloud.and.arrow.up")
                    }
                    .fixedSize()
                    .disabled(!CloudService.allCases.contains { $0.isConfigured })
                    .help("Renders the video to a temporary file, uploads it and copies the link. Nothing is saved on this Mac.")
                    Button("Export…") { chooseDestination() }
                        .prominentButton()
                        .keyboardShortcut(.defaultAction)
                }
            case .running:
                ExportSupportCard()
                VStack(alignment: .leading, spacing: 8) {
                    ProgressView(value: job.progress)
                    Text("Rendering… \(Int(job.progress * 100))%").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button("Cancel export") { job.cancel() }
                }
            case .finished(let url):
                let isTemporary = url == temporaryExport
                Label(isTemporary ? "Rendered for upload" : "Exported \(url.lastPathComponent)", symbol: "checkmark.circle.fill").foregroundStyle(.green)
                Text(isTemporary ? "\(fileSize(url)) · temporary, removed when you close this" : fileSize(url)).font(.callout).foregroundStyle(.secondary)
                uploadSection(url)
                HStack {
                    if !isTemporary {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                    Button(copiedVideo ? "Copied" : "Copy video") {
                        NSPasteboard.general.copyFile(url)
                        copiedVideo = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedVideo = false }
                    }
                    .help("Copies the video file. Paste it in Finder, Mail, Messages or a chat app.")
                    Button("Open") { NSWorkspace.shared.open(url) }
                    Spacer()
                    Button("Done") { isPresented = false }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 460)
        .panelBackground()
        .appStyle()
        .onChange(of: job.status) { status in
            // Upload button: send the rendered file straight to the service.
            if case .finished(let url) = status, let service = uploadAfterExport, case .idle = upload.status {
                uploadAfterExport = nil
                upload.start(service, file: url, title: model.project.name)
            }
        }
        .alert("Save export preset", isPresented: $showSavePreset) {
            TextField("Preset name", text: $presetNameDraft)
            Button("Save") { savePreset() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves these export settings so you can pick them for any video.")
        }
        .onDisappear {
            upload.cancel()
            if let temporaryExport { try? FileManager.default.removeItem(at: temporaryExport.deletingLastPathComponent()) }
        }

    }

    @ViewBuilder
    private func uploadSection(_ url: URL) -> some View {
        switch upload.status {
        case .idle:
            Menu {
                ForEach(CloudService.allCases) { service in
                    Button { upload.start(service, file: url, title: model.project.name) } label: {
                        Label(service.isConfigured ? service.label : "\(service.label) (not set up)", symbol: service.icon)
                    }
                    .disabled(!service.isConfigured)
                }
            } label: {
                Label("Upload and copy link", symbol: "icloud.and.arrow.up")
            }
            .fixedSize()
        case .signingIn:
            HStack { ProgressView().controlSize(.small); Text("Signing in to \(upload.service?.label ?? "")…").foregroundStyle(.secondary) }
        case .uploading:
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: upload.progress)
                HStack {
                    Text("Uploading to \(upload.service?.label ?? "")… \(Int(upload.progress * 100))%").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel upload") { upload.cancel() }
                }
            }
        case .finished(let link):
            VStack(alignment: .leading, spacing: 4) {
                Label("Uploaded. Link copied to the clipboard.", symbol: "link").foregroundStyle(.green)
                HStack {
                    Link(link, destination: URL(string: link) ?? url).font(.callout).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Copy link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(link, forType: .string)
                    }
                }
                if upload.service == .googleDrive {
                    Text("Google Drive needs a few minutes to process a new video before it plays.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        case .failed(let message):
            Label(message, symbol: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private var form: some View {
        Form {
            HStack {
                Text("Preset")
                Spacer()
                presetMenu
            }
            Picker("Format", selection: binding(\.format)) {
                ForEach(ExportFormat.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            if settings.format.isAnimatedImage {
                Picker("Frame rate", selection: binding(\.gifFps)) {
                    ForEach([10, 15, 20, 25, 30], id: \.self) { Text("\($0) fps").tag($0) }
                }
                Picker("Max width", selection: binding(\.gifMaxWidth)) {
                    ForEach([480, 640, 800, 960, 1280], id: \.self) { Text("\($0) px").tag($0) }
                }
                if settings.format == .gif {
                    Toggle("Dither (smooth gradients)", isOn: binding(\.gifDither))
                } else {
                    Toggle("Transparent background", isOn: binding(\.transparentBackground))
                }
            } else {
                Picker("Codec", selection: binding(\.codec)) {
                    ForEach(ExportCodec.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                if model.project.style.aspectRatio == .custom {
                    LabeledContent("Resolution") {
                        Text("Custom size").foregroundStyle(.secondary)
                    }
                    .help("The video is exported at the custom size set in the toolbar's aspect ratio menu.")
                } else {
                    Picker("Resolution", selection: binding(\.resolution)) {
                        ForEach(ExportResolution.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                }
                Picker("Frame rate", selection: binding(\.fps)) {
                    ForEach([24, 30, 60], id: \.self) { Text("\($0) fps").tag($0) }
                }
                if !settings.codec.isProRes {
                    Picker("Quality", selection: binding(\.quality)) {
                        ForEach(ExportQuality.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Toggle("Multi-pass encoding (best quality, larger and slower)", isOn: binding(\.multiPass))
                }
                Toggle("Transparent background", isOn: Binding(
                    get: { settings.transparentBackground },
                    set: { on in
                        model.mutate("export") { p in
                            p.export.transparentBackground = on
                            // Only HEVC and ProRes 4444 keep transparency.
                            if on, !p.export.codec.supportsAlpha { p.export.codec = p.export.codec.isProRes ? .prores4444 : .hevc }
                        }
                    }))
                if settings.transparentBackground {
                    Text("Saved as a MOV with \(settings.codec.isProRes ? "ProRes 4444" : "HEVC") and an alpha channel.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.project.micSource != nil || model.project.hasSystemAudio || model.project.style.backgroundMusicPath != nil {
                    Toggle("Normalise loudness", isOn: binding(\.normalizeLoudness))
                    if settings.normalizeLoudness {
                        Picker("Target", selection: binding(\.loudnessTarget)) {
                            Text("-14 LUFS (video sites)").tag(-14.0)
                            Text("-16 LUFS (web, podcasts)").tag(-16.0)
                            Text("-23 LUFS (broadcast)").tag(-23.0)
                        }
                    }
                    if settings.writesMOV {
                        Toggle("Uncompressed audio (PCM)", isOn: binding(\.pcmAudio))
                    }
                }
                if !model.project.captions.isEmpty {
                    Picker("Caption file", selection: binding(\.captionFile)) {
                        ForEach(CaptionFileFormat.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                }
            }
            Toggle("Copy to clipboard when done", isOn: $appSettings.copyExportToClipboard)
            LabeledContent("Output size") {
                Text(outputSizeLabel).monospacedDigit()
            }
            LabeledContent("Duration") {
                Text(formatTime(model.duration))
            }
        }
        .formStyle(.grouped)
        .panelForm()
        .frame(minHeight: 260, idealHeight: 470)
    }

    private var presetMenu: some View {
        Menu {
            if presets.isEmpty { Text("No presets yet") }
            ForEach(presets) { preset in
                Button {
                    model.mutate { $0.export = preset.settings }
                } label: {
                    if preset.settings == settings { Label(preset.name, symbol: "checkmark") } else { Text(preset.name) }
                }
            }
            Divider()
            Button("Save these settings as preset…") {
                presetNameDraft = ""
                showSavePreset = true
            }
            if !presets.isEmpty {
                Menu("Delete preset") {
                    ForEach(presets) { preset in
                        Button(preset.name, role: .destructive) {
                            ExportPresetStore.delete(name: preset.name)
                            presets = ExportPresetStore.all()
                        }
                    }
                }
            }
        } label: {
            Label(presets.first { $0.settings == settings }?.name ?? "None", symbol: "chevron.down")
        }
        .fixedSize()
        .help("Export settings you saved. Changing a setting below leaves the saved preset as it is.")
    }

    private func savePreset() {
        let name = presetNameDraft.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        do {
            try ExportPresetStore.save(settings, name: name)
        } catch {
            model.errorMessage = "Couldn't save the preset: \(error.localizedDescription)"
        }
        presets = ExportPresetStore.all()
    }

    private var outputSizeLabel: String {
        var size = model.renderState.exportCanvasSize(shortSide: CGFloat(settings.resolution.shortSide))
        if settings.format.isAnimatedImage, size.width > CGFloat(settings.gifMaxWidth) {
            let s = CGFloat(settings.gifMaxWidth) / size.width
            size = CGSize(width: size.width * s, height: size.height * s)
        }
        return "\(Int(size.width)) × \(Int(size.height))"
    }

    private func chooseDestination() {
        let panel = NSSavePanel()
        let ext = settings.fileExtension
        panel.nameFieldStringValue = "\(model.project.name).\(ext)"
        panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .movie]
        panel.directoryURL = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        uploadAfterExport = nil
        model.saveNow()
        job.start(state: model.renderState, settings: settings, destination: url)
    }

    /// Renders into a temporary folder (no save panel) and uploads when done.
    private func exportAndUpload(to service: CloudService) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Takeshot-upload-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(model.project.name).\(settings.fileExtension)")
        temporaryExport = url
        uploadAfterExport = service
        model.saveNow()
        job.start(state: model.renderState, settings: settings, destination: url)
    }

    private func fileSize(_ url: URL) -> String {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

extension NSPasteboard {
    /// Puts a file on the clipboard the way Finder's Copy does: the file itself
    /// plus its name as text, so it pastes as a file in Finder, Mail and chat
    /// apps and as the name in plain text fields.
    func copyFile(_ url: URL) {
        clearContents()
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        item.setString(url.lastPathComponent, forType: .string)
        writeObjects([item])
    }
}
