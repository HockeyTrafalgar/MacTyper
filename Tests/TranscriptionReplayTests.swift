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
        var prompt: String? = OpenAITranscriptionSession.prompt
        var noiseReduction: String? = nil
        var delay: String? = nil
        var extraKeywords: [String] = []
    }


    func testReplayRecordings() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let limitStr = env["MACTYPER_REPLAY"], let limit = Int(limitStr) else {
            throw XCTSkip("set TEST_RUNNER_MACTYPER_REPLAY=<count> to replay recordings")
        }
        guard let apiKey = env["OPENAI_API_KEY"] ?? Keychain.loadAPIKey() else { throw XCTSkip("no key") }
        let only = env["MACTYPER_REPLAY_ONLY"].map { $0.split(separator: ",").map(String.init) }

        let dir = SessionRecorder.directory
        var wavs = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasSuffix(".wav") }.sorted(by: >)
        if let only { wavs = wavs.filter { w in only.contains { w.hasPrefix($0) } } }
        // Only 24 kHz (OpenAI-era) recordings.
        wavs = wavs.filter { name in
            guard let d = try? Data(contentsOf: dir.appendingPathComponent(name)), d.count > 44 else { return false }
            let rate = d[24..<28].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            return rate == 24000 && d.count > 48000  // ≥ ~1 s
        }
        wavs = Array(wavs.prefix(limit))

        let settings = AppSettings.shared
        let languages = OpenAITranscriptionSession.isoLanguages(fromHints: settings.languageHintList)
        let keywords = settings.vocabularyList
        let appPrompt = OpenAITranscriptionSession.prompt(forLanguages: languages)
        let variants: [Variant] = [
            Variant(name: "live, generic prompt", model: "gpt-live-transcribe"),
            Variant(name: "live, language prompt", model: "gpt-live-transcribe", prompt: appPrompt),
            Variant(name: "transcribe, language prompt (app default)", model: "gpt-transcribe", prompt: appPrompt),
        ]

        var report = "languages=\(languages) keywords=\(keywords.count)\n"
        for wav in wavs {
            // Recordings get pruned while the app is in use — skip vanished ones.
            guard let wavData = try? Data(contentsOf: dir.appendingPathComponent(wav)),
                  let pcm = try? OpenAILiveIntegrationTests.pcmPayload(wavData) else { continue }
            let seconds = Double(pcm.count) / AudioCapture.wireBytesPerSecond
            let results = await withTaskGroup(of: (Int, String).self) { group -> [Int: String] in
                for (i, v) in variants.enumerated() {
                    group.addTask {
                        var config = OpenAITranscriptionSession.Config(
                            apiKey: apiKey, model: v.model, languages: languages,
                            keywords: keywords + v.extraKeywords, finishTimeoutS: 20)
                        config.prompt = v.prompt
                        config.noiseReduction = v.noiseReduction
                        config.delay = v.delay
                        let r = await Self.run(pcm, config: config)
                        return (i, r)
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

    /// Stream at real-time pace, like the microphone, then commit.
    static func run(_ pcm: Data, config: OpenAITranscriptionSession.Config) async -> String {
        let session = OpenAITranscriptionSession(config: config, onInterim: { _ in })
        Task { await session.connect() }
        var offset = 0
        while offset < pcm.count {
            let end = min(offset + 4800, pcm.count)
            session.enqueue(pcm.subdata(in: offset..<end), level: 0.5)
            offset = end
            try? await Task.sleep(for: .milliseconds(100))
        }
        let t0 = Date()
        let text = await session.finish()
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        if let f = await session.failureDescription() { return "ERROR: \(f) | \(text ?? "")" }
        return "(\(ms) ms) \(text ?? "<nil>")"
    }
}
