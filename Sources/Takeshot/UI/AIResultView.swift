import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Runs one `AIAssistant` task and shows the text, ready to copy or save.
struct AIResultView: View {
    let task: AIAssistant.Task
    let state: RenderState
    let projectName: String
    @Binding var isPresented: Bool
    @State private var text = ""
    @State private var error: String?
    @State private var working = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(task.label, symbol: task.icon).font(.title2.weight(.semibold))
            if working {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Writing on this Mac…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error {
                Label(error, symbol: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                TextEditor(text: $text)
                    .font(.body)
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color(nsColor: .separatorColor)))
            }
            Text("Written by Apple Intelligence from the transcript. Check it before you publish it.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Try again") { Task { await run() } }.disabled(working)
                Spacer()
                Button("Save…") { save() }.disabled(working || text.isEmpty)
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .disabled(working || text.isEmpty)
                Button("Done") { isPresented = false }
                    .prominentButton()
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560, height: 440)
        .panelBackground()
        .appStyle()
        .task { await run() }
    }

    private func run() async {
        working = true
        error = nil
        do {
            text = try await AIAssistant.run(task, state: state)
        } catch {
            self.error = error.localizedDescription
        }
        working = false
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(projectName) – \(task.label).txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}
