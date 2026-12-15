import SwiftUI

/// History window: the last `DictationHistory.limit` dictations, newest on
/// top, each with a one-click Copy so a transcript that missed its target
/// can be pasted again by hand.
struct HistoryView: View {
    @ObservedObject var history = DictationHistory.shared
    @State private var copiedID: UUID?
    @State private var copiedResetTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Recent dictations")
                    .font(.headline)
                Spacer()
                Text("\(history.entries.count) of \(DictationHistory.limit)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button("Clear", role: .destructive) { history.clear() }
                    .disabled(history.entries.isEmpty)
                    .help("Remove all history entries")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()

            if history.entries.isEmpty {
                emptyState("No dictations yet",
                           "Everything you dictate will show up here, newest first.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(history.entries) { entry in
                            HistoryRow(entry: entry, copied: copiedID == entry.id) {
                                copy(entry)
                            } onDelete: {
                                history.remove(entry)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            Divider().padding(.leading, 12)
                        }
                    }
                }
            }
        }
        .frame(minWidth: 420, minHeight: 300)
    }

    private func emptyState(_ title: String, _ subtitle: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 32))
                .foregroundStyle(.tertiary)
            Text(title).font(.headline)
            Text(subtitle).font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private func copy(_ entry: DictationHistory.Entry) {
        history.copy(entry)
        copiedID = entry.id
        copiedResetTask?.cancel()
        copiedResetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copiedID = nil
        }
    }
}

private struct HistoryRow: View {
    let entry: DictationHistory.Entry
    let copied: Bool
    let onCopy: () -> Void
    let onDelete: () -> Void
    @State private var expanded = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.text)
                    .lineLimit(expanded ? nil : 3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text(entry.date, format: .relative(presentation: .named))
                    if entry.text.count > 160 {
                        Button(expanded ? "Show less" : "Show more") { expanded.toggle() }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tint)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button(action: onCopy) {
                Label(copied ? "Copied" : "Copy",
                      systemImage: copied ? "checkmark" : "doc.on.doc")
                    .frame(minWidth: 70)
            }
            .controlSize(.small)
            .tint(copied ? .green : nil)
            .help("Copy this dictation to the clipboard")
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Copy", action: onCopy)
            Divider()
            Button("Delete", role: .destructive, action: onDelete)
        }
    }
}
