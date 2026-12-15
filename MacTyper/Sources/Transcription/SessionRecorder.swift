import Foundation

/// Local diagnostic capture of one transcription session: the exact PCM sent
/// on the wire (as a WAV) plus a JSONL timeline of server messages and
/// client milestones. When a dictation comes back missing words, the pair
/// can be replayed against the API to tell capture problems from model
/// drops. Kept in Application Support/MacTyper/Diagnostics, owner-only,
/// newest `keepSessions` sessions. Used from the session actor only;
/// `save()` hands the write to a background queue.
final class SessionRecorder: @unchecked Sendable {
    static let keepSessions = 30

    private let baseName: String
    private let startedAt = Date()
    private var pcm = Data()
    private var lines: [String] = []
    private var saved = false

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("MacTyper/Diagnostics", isDirectory: true)
    }

    /// `part` distinguishes rotated sessions of one long dictation.
    init(dictationID: String, part: Int) {
        baseName = "\(dictationID)-part\(part)"
    }

    static func newDictationID() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.string(from: Date())
    }

    func audio(_ chunk: Data) {
        pcm.append(chunk)
    }

    func event(_ kind: String, _ fields: [String: Any] = [:]) {
        var obj = fields
        obj["t_ms"] = Int(Date().timeIntervalSince(startedAt) * 1000)
        obj["kind"] = kind
        obj["audio_ms"] = pcm.count / 48  // 24 kHz × 2 bytes = 48 bytes/ms
        append(obj)
    }

    func server(_ message: [String: Any]) {
        event("server", ["msg": message])
    }

    private func append(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        lines.append(String(decoding: data, as: UTF8.self))
    }

    func save() {
        guard !saved else { return }
        saved = true
        let pcm = self.pcm, lines = self.lines, baseName = self.baseName
        DispatchQueue.global(qos: .utility).async {
            let dir = Self.directory
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let wav = dir.appendingPathComponent(baseName + ".wav")
                let log = dir.appendingPathComponent(baseName + ".jsonl")
                try Self.wavFile(pcm).write(to: wav, options: .atomic)
                try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: log, options: .atomic)
                for url in [wav, log] {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                }
                Self.prune(dir)
            } catch {
                Log.transcription.error("diagnostic save failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func prune(_ dir: URL) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        // Names start with a sortable timestamp; group by session base name.
        let bases = Set(names.map { ($0 as NSString).deletingPathExtension }).sorted(by: >)
        for base in bases.dropFirst(keepSessions) {
            for ext in ["wav", "jsonl"] {
                try? fm.removeItem(at: dir.appendingPathComponent(base + "." + ext))
            }
        }
    }

    /// 24 kHz mono 16-bit LE PCM → RIFF/WAVE.
    static func wavFile(_ pcm: Data) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + pcm.count))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(24000); u32(48000); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(pcm.count))
        d.append(pcm)
        return d
    }
}
