import XCTest
@testable import MacTyper

/// Pure config helpers of the ElevenLabs session.
final class ElevenLabsTranscriptionConfigTests: XCTestCase {
    func testISOLanguagesFromHints() {
        XCTAssertEqual(ElevenLabsTranscriptionSession.isoLanguages(fromHints: ["en-US", "en-GB", "ru-RU"]), ["en", "ru"])
        XCTAssertEqual(ElevenLabsTranscriptionSession.isoLanguages(fromHints: ["fil-PH"]), ["tl"])
        XCTAssertEqual(ElevenLabsTranscriptionSession.isoLanguages(fromHints: []), [])
    }

    func testKeytermsSanitized() {
        XCTAssertEqual(ElevenLabsTranscriptionSession.sanitizedKeyterms(
            ["<Altegio>", "Strapi\n", " ", "Strapi", "{BPMN}", "a b c d e f", String(repeating: "x", count: 51)]),
            ["Altegio", "Strapi", "BPMN"])
    }

    func testKeytermsCapped() {
        let many = (1...150).map { "term\($0)" }
        XCTAssertEqual(ElevenLabsTranscriptionSession.sanitizedKeyterms(many).count, 100)
        let long = (1...40).map { "t\($0)" + String(repeating: "y", count: 40) }  // ~43 chars each
        let kept = ElevenLabsTranscriptionSession.sanitizedKeyterms(long)
        XCTAssertLessThanOrEqual(kept.reduce(0) { $0 + $1.count }, 1000)
        XCTAssertEqual(kept.count, 23)
    }

    private func query(_ url: URL) -> [(String, String)] {
        (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") }
    }

    func testURLMixedLanguages() {
        let config = ElevenLabsTranscriptionSession.Config(apiKey: "k", model: "scribe_v3_live", languages: ["en", "ru"],
                                                           keywords: ["Supabase", "C++"], finishTimeoutS: 5)
        let url = ElevenLabsTranscriptionSession.url(for: config)
        XCTAssertEqual(url.host, "api.elevenlabs.io")
        XCTAssertEqual(url.path, "/v1/speech-to-text/realtime")
        let q = query(url)
        func values(_ name: String) -> [String] { q.filter { $0.0 == name }.map(\.1) }
        XCTAssertEqual(values("model_id"), ["scribe_v3_live"])
        XCTAssertEqual(values("audio_format"), ["pcm_24000"])
        XCTAssertEqual(values("commit_strategy"), ["manual"])
        XCTAssertEqual(values("language_code"), ["en"])
        XCTAssertEqual(values("secondary_languages"), ["ru"])
        XCTAssertEqual(values("multilang_mode"), ["true"])
        XCTAssertEqual(values("no_verbatim"), ["true"])
        XCTAssertEqual(values("keyterms"), ["Supabase", "C++"])
        XCTAssertTrue(url.absoluteString.contains("C%2B%2B"), url.absoluteString)
    }

    func testURLNoMultilangForV2() {
        let config = ElevenLabsTranscriptionSession.Config(apiKey: "k", model: "scribe_v2_realtime", languages: ["en", "ru"],
                                                           keywords: [], finishTimeoutS: 5)
        let names = query(ElevenLabsTranscriptionSession.url(for: config)).map(\.0)
        XCTAssertFalse(names.contains("multilang_mode"))
        XCTAssertTrue(names.contains("secondary_languages"))
    }

    func testURLAutoDetect() {
        let config = ElevenLabsTranscriptionSession.Config(apiKey: "k", model: "scribe_v2_realtime", languages: [],
                                                           keywords: [], finishTimeoutS: 5)
        let names = query(ElevenLabsTranscriptionSession.url(for: config)).map(\.0)
        XCTAssertFalse(names.contains("language_code"))
        XCTAssertFalse(names.contains("multilang_mode"))
        XCTAssertFalse(names.contains("keyterms"))
    }
}

/// Live-API integration tests: feed synthesized speech through the real
/// ElevenLabsTranscriptionSession. Needs an ElevenLabs API key — the
/// ELEVENLABS_API_KEY env var (TEST_RUNNER_ELEVENLABS_API_KEY via
/// xcodebuild), else the key saved in MacTyper Settings (Keychain) — and
/// network access; skipped when no key is available.
final class ElevenLabsLiveIntegrationTests: XCTestCase {
    static func loadAPIKey() -> String? {
        if let k = ProcessInfo.processInfo.environment["ELEVENLABS_API_KEY"], !k.isEmpty { return k }
        return Keychain.loadAPIKey()
    }

    /// 24 kHz mono Int16 PCM of spoken text, synthesized with `say`.
    static func speechPCM(_ text: String, name: String, voice: String? = nil) throws -> Data {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("mactyper-\(name)-24k.wav")
        if !FileManager.default.fileExists(atPath: wav.path) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            p.arguments = (voice.map { ["-v", $0] } ?? []) + ["-o", wav.path, "--data-format=LEI16@24000", text]
            try p.run()
            p.waitUntilExit()
        }
        return try pcmPayload(Data(contentsOf: wav))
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

    /// Stream at real-time pace, like the microphone, then finish.
    static func transcribe(_ pcm: Data, config: ElevenLabsTranscriptionSession.Config,
                           interims: InterimBox? = nil) async -> (text: String?, ms: Int, failure: String?) {
        let session = ElevenLabsTranscriptionSession(config: config) { interims?.append($0) }
        // Like the app: audio starts flowing before the handshake is done.
        Task { await session.connect() }
        var offset = 0
        while offset < pcm.count {
            let end = min(offset + 4800, pcm.count)  // 0.1 s at 24 kHz
            session.enqueue(pcm.subdata(in: offset..<end), level: 0.5)
            offset = end
            try? await Task.sleep(for: .milliseconds(100))
        }
        let t0 = Date()
        let text = await session.finish()
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        return (text, ms, await session.failureDescription())
    }

    private func config(languages: [String] = ["en"], keywords: [String] = []) throws -> ElevenLabsTranscriptionSession.Config {
        guard let key = Self.loadAPIKey() else { throw XCTSkip("no ElevenLabs API key available") }
        return .init(apiKey: key, model: ElevenLabsTranscriptionSession.defaultModel, languages: languages,
                     keywords: keywords, finishTimeoutS: 20)
    }

    func testLiveTranscription() async throws {
        let pcm = try Self.speechPCM("Hello world, this is a test of the transcription system. One point three seven percent is a mistake.", name: "short")
        let interims = InterimBox()
        let r = await Self.transcribe(pcm, config: try config(languages: ["en", "ru"]), interims: interims)
        print("[live] TRANSCRIPT (\(r.ms) ms after finish): \(r.text ?? "<nil>") interims=\(interims.count)")
        XCTAssertNil(r.failure)
        let t = try XCTUnwrap(r.text).lowercased()
        XCTAssertTrue(t.contains("hello"), "unexpected transcript: \(t)")
        XCTAssertTrue(t.contains("mistake"), "trailing words lost: \(t)")
        XCTAssertGreaterThan(interims.count, 0, "no partial transcripts were delivered while speaking")
        XCTAssertLessThan(r.ms, 3000, "final took too long after release")
    }

    func testRussian() async throws {
        let pcm = try Self.speechPCM("Привет, это проверка распознавания русской речи.", name: "ru", voice: "Milena")
        let r = await Self.transcribe(pcm, config: try config(languages: ["en", "ru"]))
        print("[ru] TRANSCRIPT (\(r.ms) ms): \(r.text ?? "<nil>")")
        XCTAssertNil(r.failure)
        let t = try XCTUnwrap(r.text).lowercased()
        XCTAssertTrue(t.contains("привет") && t.contains("русской"), t)
    }

    func testKeywordsAreSpelled() async throws {
        let pcm = try Self.speechPCM("We store the bookings in Altegio and the website content in Strapi.", name: "keywords")
        let r = await Self.transcribe(pcm, config: try config(keywords: ["Altegio", "Strapi"]))
        print("[keyterms] TRANSCRIPT: \(r.text ?? "<nil>")")
        XCTAssertNil(r.failure)
        let t = try XCTUnwrap(r.text)
        XCTAssertTrue(t.contains("Altegio"), "keyterm not applied: \(t)")
    }

    /// A press with no speech yields nothing to paste, not an error.
    func testSilenceIsEmptyNotFailure() async throws {
        let r = await Self.transcribe(Data(count: 48000), config: try config())
        XCTAssertNil(r.failure)
        XCTAssertNil(r.text)
    }

    func testBadKeyFails() async throws {
        let pcm = try Self.speechPCM("Hello world.", name: "hello")
        var c = try config()
        c.apiKey = "sk_invalid"
        let r = await Self.transcribe(pcm, config: c)
        XCTAssertNil(r.text)
        XCTAssertNotNil(r.failure)
        let v = await APIKeyValidator.validate("sk_invalid", model: c.model)
        XCTAssertFalse(v.ok, v.message)
    }

    func testValidatorAcceptsGoodKey() async throws {
        let c = try config()
        let v = await APIKeyValidator.validate(c.apiKey, model: c.model)
        XCTAssertTrue(v.ok, v.message)
    }

    /// One turn as long as the controller lets a session run (it rotates at
    /// the first pause after 45 s).
    func testLongSingleTurn() async throws {
        let sentence = "The quick brown fox jumps over the lazy dog while the band plays on."
        let text = (1...8).map { "Sentence number \($0). \(sentence)" }.joined(separator: " ")
            + " And this is the very last sentence."
        let pcm = try Self.speechPCM(text, name: "long50")
        let r = await Self.transcribe(pcm, config: try config())
        XCTAssertNil(r.failure)
        let t = try XCTUnwrap(r.text).lowercased()
        XCTAssertTrue(t.contains("sentence number 1") || t.contains("sentence number one"), "start lost: \(t.prefix(200))")
        XCTAssertTrue(t.contains("very last sentence"), "long dictation truncated: …\(t.suffix(200))")
    }
}

/// Thread-safe interim collector (the callback is @Sendable).
final class InterimBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return items.count }
}
