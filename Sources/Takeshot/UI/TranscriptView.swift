import SwiftUI

/// Edit the video by editing its transcript: select words and cut them.
/// Click a word to jump to it; Shift-click selects a run of words. Words
/// already cut are struck through. Undo (⌘Z) brings cuts back.
struct TranscriptView: View {
    @ObservedObject var model: EditorModel
    @Binding var isPresented: Bool
    @State private var selection: Set<UUID> = []
    @State private var anchor: Int?

    var body: some View {
        let words = model.transcriptWords
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Transcript").font(.title2.weight(.semibold))
                Spacer()
                Text("\(words.filter { model.isWordKept($0) }.count) of \(words.count) words kept")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text("Click a word to jump to it, Shift-click to select a run of words, then cut them from the video.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                WordFlow(spacing: 3, lineSpacing: 6) {
                    ForEach(Array(words.enumerated()), id: \.element.id) { index, word in
                        wordToken(word, index: index, words: words)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color(nsColor: .separatorColor)))
            HStack {
                Button("Remove filler words") {
                    model.removeFillerWords()
                    selection = []
                }
                .help("Cuts “um”, “uh” and similar sounds found in the transcript")
                Spacer()
                Button("Select none") { selection = []; anchor = nil }
                    .disabled(selection.isEmpty)
                Button("Cut \(selection.count) word\(selection.count == 1 ? "" : "s")") {
                    model.cutWords(selection)
                    selection = []
                    anchor = nil
                }
                .disabled(selection.isEmpty)
                Button("Done") { isPresented = false }
                    .prominentButton()
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640, height: 520)
        .panelBackground()
        .appStyle()
    }

    private func wordToken(_ word: CaptionWord, index: Int, words: [CaptionWord]) -> some View {
        let kept = model.isWordKept(word)
        let selected = selection.contains(word.id)
        return Text(word.text)
            .font(.body)
            .strikethrough(!kept)
            .foregroundStyle(kept ? (word.isFiller ? Color(nsColor: .systemOrange) : .primary) : .secondary)
            .padding(.horizontal, 3)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(selected ? Theme.accent.opacity(0.3) : .clear))
            .contentShape(Rectangle())
            .onTapGesture {
                if NSEvent.modifierFlags.contains(.shift), let anchor {
                    let range = min(anchor, index)...max(anchor, index)
                    selection = Set(words[range].map(\.id))
                } else if NSEvent.modifierFlags.contains(.command) {
                    if selected { selection.remove(word.id) } else { selection.insert(word.id) }
                    anchor = index
                } else {
                    selection = [word.id]
                    anchor = index
                }
                if kept, let t = model.renderState.clipMap.outputTime(atSource: word.start) { model.seek(to: t) }
            }
            .help(String(format: "%.2f s", word.start))
    }
}

/// Lays children out left to right, wrapping onto new lines like text.
struct WordFlow: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: min(width, maxX), height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
