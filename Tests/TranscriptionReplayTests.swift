import XCTest
@testable import MacTyper

/// Replays saved diagnostic recordings (Application Support/MacTyper/
/// Diagnostics) through several transcription configs side by side, to
/// compare quality on real dictations. Opt-in: runs only when the
/// MACTYPER_REPLAY env var is set (pass TEST_RUNNER_MACTYPER_REPLAY=<n
/// recordings> to xcodebuild); writes a report to MACTYPER_REPLAY_OUT.
final class TranscriptionReplayTests: XCTestCase {
    struct Variant {
        let name: String
        let model: String
        var noVerbatim = true
    }

    func testReplayRecordings() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let limitStr = env["MACTYPER_REPLAY"], let limit = Int(limitStr) else {
            throw XCTSkip("set TEST_RUNNER_MACTYPER_REPLAY=<count> to replay recordings")
        }
        guard let apiKey = ElevenLabsLiveIntegrationTests.loadAPIKey() else { throw XCTSkip("no key") }
        let only = env["MACTYPER_REPLAY_ONLY"].map { $0.split(separator: ",").map(String.init) }

        let dir = SessionRecorder.directory
        var wavs = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".wav") }.sorted(by: >)
        if let only { wavs = wavs.filter { w in only.contains { w.hasPrefix($0) } } }
        // Only 24 kHz recordings (the current wire format).
        wavs = wavs.filter { name in
            guard let d = try? Data(contentsOf: dir.appendingPathComponent(name)), d.count > 44 else { return false }
            let rate = d[24..<28].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            return rate == 24000 && d.count > 48000  // ≥ ~1 s
        }
        wavs = Array(wavs.prefix(limit))

        let settings = AppSettings.shared
        let languages = ElevenLabsTranscriptionSession.isoLanguages(fromHints: settings.languageHintList)
        let keywords = settings.vocabularyList
        let variants: [Variant] = [
            Variant(name: "scribe_v3_live (app default)", model: "scribe_v3_live"),
            Variant(name: "scribe_v3_live verbatim", model: "scribe_v3_live", noVerbatim: false),
            Variant(name: "scribe_v2_realtime", model: "scribe_v2_realtime"),
        ]

        var report = "languages=\(languages) keywords=\(keywords.count)\n"
        for wav in wavs {
            // Recordings get pruned while the app is in use — skip vanished ones.
            guard let wavData = try? Data(contentsOf: dir.appendingPathComponent(wav)),
                  let pcm = try? ElevenLabsLiveIntegrationTests.pcmPayload(wavData) else { continue }
            let seconds = Double(pcm.count) / AudioCapture.wireBytesPerSecond
            let results = await withTaskGroup(of: (Int, String).self) { group -> [Int: String] in
                for (i, v) in variants.enumerated() {
                    group.addTask {
                        var config = ElevenLabsTranscriptionSession.Config(
                            apiKey: apiKey, model: v.model, languages: languages,
                            keywords: keywords, finishTimeoutS: 20)
                        config.noVerbatim = v.noVerbatim
                        let r = await ElevenLabsLiveIntegrationTests.transcribe(pcm, config: config)
                        if let f = r.failure { return (i, "ERROR: \(f) | \(r.text ?? "")") }
                        return (i, "(\(r.ms) ms) \(r.text ?? "<nil>")")
                    }
                }
                var out: [Int: String] = [:]
                for await (i, r) in group { out[i] = r }
                return out
            }
            report += "\n## \(wav) (\(String(format: "%.1f", seconds)) s)\n"
            for (i, v) in variants.enumerated() {
                report += "- [\(v.name)] \(results[i] ?? "?")\n"
            }
            if let out = env["MACTYPER_REPLAY_OUT"] {
                try report.write(toFile: out, atomically: true, encoding: .utf8)
            }
        }
    }
}
