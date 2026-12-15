import SwiftUI

/// Chip-style editor for the custom vocabulary. The backing store stays the
/// comma-separated `AppSettings.vocabulary` string; this view presents it as
/// removable tags plus an "add" field, so users never hand-edit commas.
///
/// Niceties:
/// - Enter (or comma) commits the current entry.
/// - Pasting "a, b, c" or newline-separated lists adds every term at once.
/// - Case-insensitive de-duplication.
/// - Backspace in the empty field removes the last chip (standard tag-field
///   behavior).
struct VocabularyEditor: View {
    @Binding var vocabulary: String
    @State private var draft = ""
    @FocusState private var fieldFocused: Bool

    private var terms: [String] {
        vocabulary.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                TextField("Add a name or term…", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .focused($fieldFocused)
                    .onSubmit { commitDraft() }
                    .onChange(of: draft) { _, value in
                        // A typed/pasted separator commits immediately.
                        if value.contains(",") || value.contains("\n") {
                            commitDraft()
                        }
                    }
                    .onKeyPress(.delete) {
                        guard draft.isEmpty, let last = terms.last else { return .ignored }
                        remove(last)
                        return .handled
                    }
                Button {
                    commitDraft()
                } label: {
                    Image(systemName: "plus.circle.fill")
                }
                .buttonStyle(.borderless)
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                .help("Add to vocabulary")
            }

            if terms.isEmpty {
                Text("No terms yet. Add names, product words, or jargon the transcriber keeps getting wrong — e.g. “Timur”, “Supabase”.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ChipFlowLayout(spacing: 6) {
                    ForEach(terms, id: \.self) { term in
                        VocabularyChip(term: term) { remove(term) }
                    }
                }
                HStack {
                    Text("\(terms.count) term\(terms.count == 1 ? "" : "s") — press Enter to add, paste comma-separated lists to add many.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear All") { vocabulary = "" }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func commitDraft() {
        let additions = draft.split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        draft = ""
        guard !additions.isEmpty else { return }
        var updated = terms
        var seen = Set(updated.map { $0.lowercased() })
        for term in additions where !seen.contains(term.lowercased()) {
            updated.append(term)
            seen.insert(term.lowercased())
        }
        vocabulary = updated.joined(separator: ", ")
        fieldFocused = true
    }

    private func remove(_ term: String) {
        vocabulary = terms.filter { $0 != term }.joined(separator: ", ")
    }
}

private struct VocabularyChip: View {
    let term: String
    let onRemove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Text(term)
                .lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(hovering ? .primary : .tertiary)
            }
            .buttonStyle(.borderless)
            .help("Remove “\(term)”")
        }
        .font(.callout)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.accentColor.opacity(hovering ? 0.22 : 0.14)))
        .overlay(Capsule().stroke(Color.accentColor.opacity(0.3)))
        .onHover { hovering = $0 }
    }
}

/// Left-aligned wrapping layout for the chips.
struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(in: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let positions = arrange(in: bounds.width, subviews: subviews).positions
        for (subview, position) in zip(subviews, positions) {
            subview.place(
                at: CGPoint(x: bounds.minX + position.x, y: bounds.minY + position.y),
                proposal: .unspecified)
        }
    }

    private func arrange(in width: CGFloat, subviews: Subviews) -> (size: CGSize, positions: [CGPoint]) {
        var positions: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            positions.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowHeight), positions)
    }
}
