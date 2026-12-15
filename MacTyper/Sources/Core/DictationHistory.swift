import Foundation
import AppKit

/// Persistent log of recent dictations, newest first, so a transcript that
/// landed in the wrong place (or nowhere) can be recovered from the History
/// window. Stored as JSON in Application Support; capped at `limit` entries.
@MainActor
final class DictationHistory: ObservableObject {
    static let shared = DictationHistory()

    struct Entry: Identifiable, Codable, Equatable {
        let id: UUID
        let text: String
        let date: Date
    }

    static let limit = 100

    @Published private(set) var entries: [Entry] = []

    private let fileURL: URL

    private init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
        load()
    }

    /// Test hook: an isolated store backed by a file of the caller's choosing.
    static func forTesting(fileURL: URL) -> DictationHistory {
        DictationHistory(fileURL: fileURL)
    }

    private static func defaultFileURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("MacTyper", isDirectory: true)
            .appendingPathComponent("history.json")
    }

    // MARK: - Mutations

    /// Record a finished dictation. Empty/whitespace-only text is ignored;
    /// the newest entry goes on top and the list is trimmed to `limit`.
    func record(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        entries.insert(Entry(id: UUID(), text: trimmed, date: Date()), at: 0)
        if entries.count > Self.limit {
            entries.removeLast(entries.count - Self.limit)
        }
        save()
    }

    func remove(_ entry: Entry) {
        entries.removeAll { $0.id == entry.id }
        save()
    }

    func clear() {
        entries = []
        save()
    }

    /// Put an entry's text on the general pasteboard for manual ⌘V.
    func copy(_ entry: Entry) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(entry.text, forType: .string)
    }

    // MARK: - Persistence

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let decoded = try decoder.decode([Entry].self, from: data)
            entries = Array(decoded.sorted { $0.date > $1.date }.prefix(Self.limit))
        } catch {
            Log.app.error("history load failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try encoder.encode(entries)
            // Transcripts are private: owner-only file permissions.
            try data.write(to: fileURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            Log.app.error("history save failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
