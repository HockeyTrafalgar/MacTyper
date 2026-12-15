import XCTest
@testable import MacTyper

/// Pure config helpers of the OpenAI session.
final class OpenAITranscriptionConfigTests: XCTestCase {
    func testISOLanguagesFromHints() {
        XCTAssertEqual(OpenAITranscriptionSession.isoLanguages(fromHints: ["en-US", "en-GB", "ru-RU"]), ["en", "ru"])
        XCTAssertEqual(OpenAITranscriptionSession.isoLanguages(fromHints: ["fil-PH"]), ["tl"])
        XCTAssertEqual(OpenAITranscriptionSession.isoLanguages(fromHints: []), [])
    }

    func testPromptNamesMixedLanguages() {
        XCTAssertEqual(OpenAITranscriptionSession.prompt(forLanguages: ["en"]), OpenAITranscriptionSession.prompt)
        let p = OpenAITranscriptionSession.prompt(forLanguages: ["ru", "en"])
        XCTAssertTrue(p.contains("Russian and English"), p)
        XCTAssertTrue(p.contains("never translate"), p)
    }

    func testKeywordsSanitized() {
        XCTAssertEqual(OpenAITranscriptionSession.sanitizedKeywords(["<Altegio>", "Strapi\n", " ", "Strapi", "BPMN"]),
                       ["Altegio", "Strapi", "BPMN"])
    }

    func testSessionUpdateShape() throws {
        let config = OpenAITranscriptionSession.Config(apiKey: "k", model: "gpt-live-transcribe",
                                                       languages: ["en"], keywords: ["Supabase"], finishTimeoutS: 5)
        let obj = OpenAITranscriptionSession.sessionUpdate(for: config)
        XCTAssertEqual(obj["type"] as? String, "session.update")
        let session = try XCTUnwrap(obj["session"] as? [String: Any])
        XCTAssertEqual(session["type"] as? String, "transcription")
        let input = try XCTUnwrap((session["audio"] as? [String: Any])?["input"] as? [String: Any])
        XCTAssertTrue(input["turn_detection"] is NSNull)
        XCTAssertEqual((input["format"] as? [String: Any])?["rate"] as? Int, 24000)
        let t = try XCTUnwrap(input["transcription"] as? [String: Any])
        XCTAssertEqual(t["model"] as? String, "gpt-live-transcribe")
        XCTAssertEqual(t["languages"] as? [String], ["en"])
        XCTAssertEqual(t["keywords"] as? [String], ["Supabase"])
        XCTAssertNotNil(try? JSONSerialization.data(withJSONObject: obj))
    }

    func testEmptyLanguagesAndKeywordsOmitted() throws {
        let config = OpenAITranscriptionSession.Config(apiKey: "k", model: "gpt-transcribe",
                                                       languages: [], keywords: [], finishTimeoutS: 5)
        let obj = OpenAITranscriptionSession.sessionUpdate(for: config)
        let t = (((obj["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any])?["transcription"] as? [String: Any]
        XCTAssertNil(t?["languages"])
        XCTAssertNil(t?["keywords"])
    }
}

/// Live-API integration tests: feed synthesized speech through the real
/// OpenAITranscriptionSession. Needs an OpenAI API key — the
/// OPENAI_API_KEY env var, else the key saved in MacTyper Settings
/// (Keychain) — and network access; skipped when no key is available.
final class OpenAILiveIntegrationTests: XCTestCase {
    private func loadAPIKey() -> String? {
        if let k = ProcessInfo.processInfo.environment["OPENAI_API_KEY"], !k.isEmpty { return k }
        return Keychain.loadAPIKey()
    }

    /// 24 kHz mono Int16 PCM of spoken text, synthesized with `say`.
    private func speechPCM(_ text: String, name: String) throws -> Data {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("mactyper-\(name)-24k.wav")
        if !FileManager.default.fileExists(atPath: wav.path) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            p.arguments = ["-o", wav.path, "--data-format=LEI16@24000", text]
            try p.run()
            p.waitUntilExit()
        }
        return try Self.pcmPayload(Data(contentsOf: wav))
    }

    /// Raw PCM from a WAV (finds the `data` chunk; `say` may add others).
    static func pcmPayload(_ wav: Data) throws -> Data {
        var i = 12
        while i + 8 <= wav.count {
            let id = String(decoding: wav[i..<i + 4], as: UTF8.self)
            let size = wav[i + 4..<i + 8].withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
            if id == "data" { return wav.subdata(in: (i + 8)..<min(wav.count, i + 8 + size)) }
            i += 8 + size + (size & 1)
        }
        throw XCTSkip("no data chunk in WAV")
    }

    private func transcribe(_ pcm: Data, model: String, keywords: [String] = []) async throws -> (String?, Int, String?) {
        guard let apiKey = loadAPIKey() else { throw XCTSkip("no OpenAI API key available") }
        let interims = InterimBox()
        let config = OpenAITranscriptionSession.Config(apiKey: apiKey, model: model, languages: ["en"],
                                                       keywords: keywords, finishTimeoutS: 20)
        let session = OpenAITranscriptionSession(config: config) { interims.append($0) }
        // Like the app: audio starts flowing before the handshake is done.
        Task { await session.connect() }
        var offset = 0
        let chunk = 4800  // 0.1 s at 24 kHz
        while offset < pcm.count {
            let end = min(offset + chunk, pcm.count)
            session.enqueue(pcm.subdata(in: offset..<end), level: 0.5)
            offset = end
            try await Task.sleep(for: .milliseconds(100))  // real-time pacing, like the mic
        }
        let t0 = Date()
        let text = await session.finish()
        let failure = await session.failureDescription()
        print("[\(model)] TRANSCRIPT (\(Int(Date().timeIntervalSince(t0) * 1000)) ms after finish): \(text ?? "<nil>")  interims=\(interims.count) failure=\(failure ?? "none")")
        return (text, interims.count, failure)
    }

    func testLiveTranscription() async throws {
        let pcm = try speechPCM("Hello world, this is a test of the transcription system. One point three seven percent is a mistake.", name: "short")
        let (text, interims, failure) = try await transcribe(pcm, model: "gpt-live-transcribe")
        XCTAssertNil(failure)
        let t = try XCTUnwrap(text).lowercased()
        XCTAssertTrue(t.contains("hello"), "unexpected transcript: \(t)")
        XCTAssertTrue(t.contains("mistake"), "trailing words lost: \(t)")
        XCTAssertGreaterThan(interims, 0, "no streaming deltas were delivered")
    }

    func testFileModelOverRealtime() async throws {
        let pcm = try speechPCM("Hello world, this is a test of the transcription system. One point three seven percent is a mistake.", name: "short")
        let (text, _, failure) = try await transcribe(pcm, model: "gpt-transcribe")
        XCTAssertNil(failure)
        let t = try XCTUnwrap(text).lowercased()
        XCTAssertTrue(t.contains("hello") && t.contains("mistake"), "unexpected transcript: \(t)")
    }

    /// The app path: gpt-transcribe for the paste, live preview alongside.
    func testHybridTranscriber() async throws {
        guard let apiKey = loadAPIKey() else { throw XCTSkip("no OpenAI API key available") }
        let pcm = try speechPCM("Hello world, this is a test of the transcription system. One point three seven percent is a mistake.", name: "short")
        let interims = InterimBox()
        let config = OpenAITranscriptionSession.Config(apiKey: apiKey, model: "gpt-transcribe", languages: ["en", "ru"],
                                                       keywords: [], finishTimeoutS: 20)
        let t = DictationTranscriber(config: config, onInterim: { interims.append($0) })
        Task { await t.connect() }
        var offset = 0
        while offset < pcm.count {
            let end = min(offset + 4800, pcm.count)
            t.enqueue(pcm.subdata(in: offset..<end), level: 0.5)
            offset = end
            try await Task.sleep(for: .milliseconds(100))
        }
        let t0 = Date()
        let text = await t.finish()
        print("[hybrid] TRANSCRIPT (\(Int(Date().timeIntervalSince(t0) * 1000)) ms): \(text ?? "<nil>") interims=\(interims.count)")
        let failure = await t.failureDescription()
        XCTAssertNil(failure)
        let lower = try XCTUnwrap(text).lowercased()
        XCTAssertTrue(lower.contains("hello") && lower.contains("mistake"), lower)
        XCTAssertGreaterThan(interims.count, 0, "live preview delivered nothing while speaking")
    }

    func testKeywordsAreSpelled() async throws {
        let pcm = try speechPCM("We store the bookings in Altegio and the website content in Strapi.", name: "keywords")
        let (text, _, failure) = try await transcribe(pcm, model: "gpt-live-transcribe", keywords: ["Altegio", "Strapi"])
        XCTAssertNil(failure)
        let t = try XCTUnwrap(text)
        XCTAssertTrue(t.contains("Altegio"), "keyword not applied: \(t)")
        XCTAssertFalse(t.lowercased().contains("dictation typed"), "prompt echoed: \(t)")
    }

    /// One turn as long as the controller ever lets a session run (it
    /// rotates at the first pause after 45 s). A single 165 s turn, streamed
    /// faster than real time, came back cut off around the 80 s mark — which
    /// is why rotation stays.
    func testLongSingleTurn() async throws {
        let sentence = "The quick brown fox jumps over the lazy dog while the band plays on."
        let text = (1...8).map { "Sentence number \($0). \(sentence)" }.joined(separator: " ")
            + " And this is the very last sentence."
        let pcm = try speechPCM(text, name: "long50")
        print("long audio: \(Double(pcm.count) / AudioCapture.wireBytesPerSecond) s")
        let (out, _, failure) = try await transcribe(pcm, model: "gpt-live-transcribe")
        XCTAssertNil(failure)
        let t = try XCTUnwrap(out).lowercased()
        XCTAssertTrue(t.contains("very last sentence"), "long dictation truncated: …\(t.suffix(200))")
    }
}

/// Thread-safe interim collector (the callback is @Sendable).
private final class InterimBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return items.count }
}
