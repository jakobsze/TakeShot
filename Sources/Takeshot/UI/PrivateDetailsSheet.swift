import SwiftUI

/// Finds private details in the recording and covers the ones left ticked.
struct PrivateDetailsSheet: View {
    @ObservedObject var model: EditorModel
    @Binding var isPresented: Bool
    @State private var progress = 0.0
    @State private var findings: [PrivateFinding]?
    @State private var skipped: Set<UUID> = []
    @State private var error: String?
    @State private var scan: Task<Void, Never>?
    /// Solid first: a blur can sometimes be undone, a solid cover can't.
    @AppStorage("privateDetailsCover") private var cover: MaskKind = .solid

    private var chosen: [PrivateFinding] { (findings ?? []).filter { !skipped.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Find private details").font(.title2.weight(.semibold))
            if let error {
                Label(error, symbol: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                footer { EmptyView() }
            } else if let findings {
                if findings.isEmpty { nothing } else { results(findings) }
            } else {
                Text("Reading the text in your video. Everything happens on this Mac.").font(.callout).foregroundStyle(.secondary)
                if progress > 0 {
                    ProgressView(value: progress)
                } else {
                    ProgressView().progressViewStyle(.linear)
                    Text("Getting text recognition ready. The first time can take half a minute.").font(.caption).foregroundStyle(.secondary)
                }
                footer { EmptyView() }
            }
        }
        .padding(20)
        .frame(width: 560)
        .panelBackground()
        .appStyle()
        .onAppear(perform: start)
        .onDisappear { scan?.cancel() }
    }

    private var nothing: some View {
        Group {
            Text("Nothing new to cover").font(.headline)
            Text("No passwords, keys, card or account numbers, emails or phone numbers were recognised that aren't covered already. Names and addresses aren't looked for, and very small or stylised text can be missed, so watch the video before you share it.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            footer { EmptyView() }
        }
    }

    private func results(_ findings: [PrivateFinding]) -> some View {
        Group {
            Text("Untick anything that may stay visible.").font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(findings) { finding in
                        row(finding)
                        if finding.id != findings.last?.id { Divider() }
                    }
                }
            }
            .frame(height: min(380, CGFloat(findings.count) * 65))
            Picker("Cover with", selection: $cover) {
                ForEach([MaskKind.solid, .blur, .pixelate], id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            Text("Some details can be missed, above all while the page scrolls. Watch the video before you share it.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            footer {
                Button(chosen.count == 1 ? "Cover 1 Detail" : "Cover \(chosen.count) Details") {
                    model.cover(chosen, with: cover)
                    isPresented = false
                }
                .prominentButton()
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
    }

    private func row(_ finding: PrivateFinding) -> some View {
        let isOn = !skipped.contains(finding.id)
        return Button {
            if isOn { skipped.insert(finding.id) } else { skipped.remove(finding.id) }
        } label: {
            HStack(spacing: 12) {
                symbolImage(isOn ? "checkmark.circle.fill" : "circle").foregroundStyle(isOn ? Theme.accent : Color.secondary)
                Group {
                    if let picture = finding.picture {
                        Image(decorative: picture, scale: 2).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 170, height: 46)
                .background(Color.black.opacity(0.25))
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(finding.text).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                    Text("\(finding.kind.label) · \(times(finding))").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(finding.kind.label), \(finding.text)")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    /// When it can be seen in the edited video, e.g. "0:03 – 0:08, 0:15 – 0:20".
    private func times(_ finding: PrivateFinding) -> String {
        let map = model.renderState.clipMap
        var ranges: [(Double, Double)] = []
        for span in finding.spans.sorted(by: { $0.start < $1.start }) {
            let a = map.outputTimeClamped(atSource: span.start), b = map.outputTimeClamped(atSource: span.end)
            if let last = ranges.last, a <= last.1 + 0.1 { ranges[ranges.count - 1].1 = max(last.1, b) } else { ranges.append((a, b)) }
        }
        let shown = ranges.prefix(2).map { "\(formatTime($0.0, tenths: false)) – \(formatTime($0.1, tenths: false))" }.joined(separator: ", ")
        return ranges.count > 2 ? "\(shown) and \(ranges.count - 2) more" : shown
    }

    private func footer<Action: View>(@ViewBuilder _ action: () -> Action) -> some View {
        HStack {
            Spacer()
            Button(findings == nil || !(findings?.isEmpty ?? true) ? "Cancel" : "Done") { isPresented = false }.keyboardShortcut(.cancelAction)
            action()
        }
    }

    private func start() {
        guard scan == nil else { return }
        model.pause()
        let url = model.folder.appendingPathComponent(model.project.screenFileName), duration = model.project.duration
        scan = Task {
            do {
                let found = try await Task.detached(priority: .userInitiated) { [progress = $progress] in
                    try await PrivateDetailScanner.scan(url: url, duration: duration) { value in
                        Task { @MainActor in progress.wrappedValue = value }
                    }
                }.cancellable()
                findings = model.uncovered(found)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private extension Task where Failure == Error {
    /// The detached task's value; cancelling the waiting task cancels it too.
    func cancellable() async throws -> Success {
        try await withTaskCancellationHandler { try await value } onCancel: { cancel() }
    }
}
