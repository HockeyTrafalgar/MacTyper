import Foundation

/// One ElevenLabs Scribe realtime session per dictation (or per rotated part
/// of a long one).
///
/// Wire protocol (JSON over WebSocket):
///  1. connect `wss://api.elevenlabs.io/v1/speech-to-text/realtime` with
///     `xi-api-key: <key>`; everything is configured in the query string
///     (`model_id`, `audio_format=pcm_24000`, `commit_strategy=manual`,
///     `language_code`, `secondary_languages`, `multilang_mode`,
///     `no_verbatim`, repeated `keyterms`).
///  2. server → `session_started`; audio buffered until then is flushed.
///  3. client → `{message_type: input_audio_chunk, audio_base_64, commit:
///     false, sample_rate}` per chunk.
///  4. on finish: a short silence pad sent with `commit: true` — push-to-talk
///     brackets the speech itself, so no server VAD.
///  5. server → `partial_transcript {text}` (the uncommitted segment so far)
///     while audio streams, then `committed_transcript {text}`. Errors come
///     as `error`, `auth_error`, `quota_exceeded`, … each with an `error`
///     string.
///
/// Audio fed before `session_started` is buffered and flushed on it, so the
/// handshake overlaps with the first words.
actor ElevenLabsTranscriptionSession {
    struct Config {
        var apiKey: String
        var model: String
        /// ISO-639-1 codes ("en", "ru"); empty = auto-detect.
        var languages: [String]
        var keywords: [String]
        var finishTimeoutS: Double
        /// Drop fillers ("uh", "um") and false starts — right for dictation.
        var noVerbatim: Bool = true
    }

    static let defaultModel = "scribe_v3_live"
    /// Models offered in Settings, best first. scribe_v3_live is ElevenLabs'
    /// most accurate realtime model; on real mixed Russian/English
    /// dictations it returned the final ~0.3–0.6 s after release.
    static let models = ["scribe_v3_live", "scribe_v2_realtime"]

    static let endpoint = URL(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!

    private let config: Config
    private let onInterim: @Sendable (String) -> Void
    /// Fired once when the server stops responding while speech is streaming.
    private let onStalled: @Sendable () -> Void

    // Stall detection: speech is flowing but no transcript event has
    // arrived for a while.
    private static let quietLevel = 0.06
    private static let stallAfter = Duration.seconds(12)
    private static let speechForStallS = 3.0
    private var speechSinceEventS = 0.0
    private(set) var stalled = false

    // Audio arrives through an ordered stream, not one Task per chunk:
    // unstructured Tasks into an actor carry no FIFO guarantee, and
    // shuffled chunks are garbled speech the model silently drops.
    private nonisolated let audioIn: AsyncStream<(Data, Double)>.Continuation
    private let audioOut: AsyncStream<(Data, Double)>
    private var audioPump: Task<Void, Never>?
    private var chunksSent = 0
    private var bytesSent = 0
    private var chunksBuffered = 0
    private var chunksRejected = 0
    private let recorder: SessionRecorder?

    private var task: URLSessionWebSocketTask?
    private var receiveLoop: Task<Void, Never>?
    private var setupDone = false
    private var pendingAudio: [Data] = []
    private var closing = false
    private var pendingClose = false
    private var commitSent = false
    private var finalReceived = false
    private var aborted = false
    private var failed = false
    private(set) var errorText: String?
    private var readerFinished = false
    private var lastEventAt = ContinuousClock.now
    private let startedAt = ContinuousClock.now

    // Transcript state: committed segments in order, plus the live partial
    // of the segment still being spoken.
    private var committed: [String] = []
    private var partial = ""

    init(config: Config,
         onInterim: @escaping @Sendable (String) -> Void,
         onStalled: @escaping @Sendable () -> Void = {},
         recorder: SessionRecorder? = nil) {
        self.config = config
        (audioOut, audioIn) = AsyncStream.makeStream(of: (Data, Double).self)
        self.recorder = recorder
        self.onInterim = onInterim
        self.onStalled = onStalled
    }

    // MARK: - Config helpers (pure, unit-tested)

    /// BCP-47 hints ("en-US", "fil-PH") → unique ISO-639-1 codes ("en", "tl").
    static func isoLanguages(fromHints hints: [String]) -> [String] {
        var out: [String] = []
        for hint in hints {
            var code = hint.split(separator: "-").first.map(String.init)?.lowercased() ?? ""
            if code == "fil" { code = "tl" }
            guard code.count == 2, !out.contains(code) else { continue }
            out.append(code)
        }
        return out
    }

    /// Realtime keyterm rules: no `< > { } [ ] \` or line breaks, ≤ 50
    /// characters and ≤ 5 words each, ≤ 100 terms and ≤ 1000 characters in
    /// all. One bad term would fail the whole connection, so clean instead.
    static func sanitizedKeyterms(_ terms: [String]) -> [String] {
        let banned: Set<Unicode.Scalar> = ["<", ">", "{", "}", "[", "]", "\\", "\r", "\n"]
        var out: [String] = []
        var total = 0
        for term in terms {
            // Filter scalars, not Characters: "\r\n" is one Character in Swift.
            let cleaned = String(String.UnicodeScalarView(term.unicodeScalars.filter { !banned.contains($0) }))
                .trimmingCharacters(in: .whitespaces)
            guard !cleaned.isEmpty, cleaned.count <= 50,
                  cleaned.split(separator: " ").count <= 5,
                  !out.contains(cleaned) else { continue }
            guard out.count < 100, total + cleaned.count <= 1000 else { break }
            out.append(cleaned)
            total += cleaned.count
        }
        return out
    }

    static func url(for config: Config) -> URL {
        var items = [
            URLQueryItem(name: "model_id", value: config.model),
            URLQueryItem(name: "audio_format", value: "pcm_\(Int(AudioCapture.wireSampleRate))"),
            URLQueryItem(name: "commit_strategy", value: "manual"),
        ]
        if config.noVerbatim { items.append(URLQueryItem(name: "no_verbatim", value: "true")) }
        if let first = config.languages.first {
            items.append(URLQueryItem(name: "language_code", value: first))
            for other in config.languages.dropFirst() {
                items.append(URLQueryItem(name: "secondary_languages", value: other))
            }
            // Speakers who mix languages mid-sentence: keep each word in its
            // own language's script instead of "normalizing" it. Only the
            // v3 models accept it; v2 refuses the whole session.
            if config.languages.count > 1, config.model.hasPrefix("scribe_v3") {
                items.append(URLQueryItem(name: "multilang_mode", value: "true"))
            }
        }
        for term in sanitizedKeyterms(config.keywords) {
            items.append(URLQueryItem(name: "keyterms", value: term))
        }
        var c = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        c.queryItems = items
        // URLComponents leaves "+" alone, which servers read as a space.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }

    // MARK: - Lifecycle

    func connect() {
        startAudioPump()
        var request = URLRequest(url: Self.url(for: config))
        request.setValue(config.apiKey, forHTTPHeaderField: "xi-api-key")
        let ws = URLSession(configuration: .default).webSocketTask(with: request)
        ws.maximumMessageSize = 8 * 1024 * 1024
        task = ws
        ws.resume()
        receiveLoop = Task { await self.runReceiveLoop() }
    }

    private func sendJSON(_ obj: [String: Any]) {
        guard let task, !failed else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        task.send(.string(String(decoding: data, as: UTF8.self))) { [weak self] error in
            if let error {
                Log.transcription.error("ws send failed: \(error.localizedDescription, privacy: .public)")
                Task { await self?.markFailed(error.localizedDescription) }
            }
        }
    }

    private func markFailed(_ reason: String) {
        failed = true
        if errorText == nil { errorText = reason }
        readerFinished = true
    }

    /// Set after a failed session: human-readable reason for the HUD.
    func failureDescription() -> String? {
        failed ? errorText : nil
    }

    // MARK: - Client API

    /// Thread-safe, order-preserving audio entry point (call from any
    /// thread, in capture order). `finish()` drains everything enqueued
    /// before it.
    nonisolated func enqueue(_ pcm: Data, level: Double) {
        audioIn.yield((pcm, level))
    }

    private func startAudioPump() {
        guard audioPump == nil else { return }
        let stream = audioOut
        audioPump = Task { [weak self] in
            for await (pcm, level) in stream {
                await self?.feed(pcm, level: level)
            }
        }
    }

    /// Queue 24 kHz mono 16-bit LE PCM for streaming.
    func feed(_ pcm: Data, level: Double = 1.0) {
        guard !pcm.isEmpty else { return }
        guard !closing, !failed else { chunksRejected += 1; return }
        chunksSent += 1
        bytesSent += pcm.count
        recorder?.audio(pcm)
        if setupDone {
            sendAudioChunk(pcm)
            checkStall(level: level, chunkS: Double(pcm.count) / AudioCapture.wireBytesPerSecond)
        } else {
            chunksBuffered += 1
            pendingAudio.append(pcm)
        }
    }

    private func checkStall(level: Double, chunkS: Double) {
        if level >= Self.quietLevel { speechSinceEventS += chunkS }
        guard !stalled,
              speechSinceEventS >= Self.speechForStallS,
              ContinuousClock.now - lastEventAt >= Self.stallAfter else { return }
        stalled = true
        Log.transcription.warning("transcription stalled: \(self.speechSinceEventS, format: .fixed(precision: 1)) s of speech with no transcript")
        onStalled()
    }

    private func sendAudioChunk(_ pcm: Data, commit: Bool = false) {
        sendJSON([
            "message_type": "input_audio_chunk",
            "audio_base_64": pcm.base64EncodedString(),
            "commit": commit,
            "sample_rate": Int(AudioCapture.wireSampleRate),
        ])
    }

    /// Signal end-of-speech and wait for the final transcript. Returns the
    /// text, or nil when the session failed / heard nothing. Bounded by the
    /// finish timeout; on timeout the latest partial is used.
    func finish() async -> String? {
        guard !aborted else { return nil }
        audioIn.finish()
        startAudioPump()  // connect() may not have run yet
        await audioPump?.value
        closing = true
        let seconds = Double(bytesSent) / AudioCapture.wireBytesPerSecond
        Log.transcription.notice("session audio: \(seconds, format: .fixed(precision: 2)) s in \(self.chunksSent) chunk(s) (\(self.chunksBuffered) buffered during handshake), \(self.chunksRejected) rejected")
        recorder?.event("release", ["audioS": seconds, "chunksSent": chunksSent, "buffered": chunksBuffered, "rejected": chunksRejected])

        if bytesSent == 0 {
            teardown()
            recorder?.save()
            return nil
        }
        if setupDone {
            sendClose()
        } else {
            // Handshake still in flight: the session_started handler sends
            // the buffered audio and then the commit, keeping wire order.
            pendingClose = true
        }

        let deadline = ContinuousClock.now + .seconds(config.finishTimeoutS)
        while !readerFinished && !finalReceived && !aborted {
            if ContinuousClock.now >= deadline {
                Log.transcription.warning("finish: no committed transcript within \(self.config.finishTimeoutS, format: .fixed(precision: 1))s — using partial text")
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        if aborted { return nil }
        let merged = mergedText()
        let text: String? = merged.isEmpty ? nil : merged
        recorder?.event("result", ["text": text ?? "", "failed": failed, "error": errorText ?? ""])
        teardown()
        recorder?.save()
        return text
    }

    /// A short trailing silence (words spoken right at an abrupt end are
    /// otherwise easy to clip) carrying the commit, which triggers the final.
    private func sendClose() {
        commitSent = true
        sendAudioChunk(Data(count: Int(AudioCapture.wireBytesPerSecond * 0.3)), commit: true)
    }

    /// Cancelled session (Esc): stop streaming, discard everything.
    func abort() {
        aborted = true
        closing = true
        audioIn.finish()
        audioPump?.cancel()
        teardown()
    }

    private func teardown() {
        receiveLoop?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
    }

    // MARK: - Transcript

    private func mergedText() -> String {
        // No final (timeout/failure): the partial is the best we have.
        let parts = finalReceived ? committed : committed + [partial]
        return parts
            .map { VocabularyEcho.strip($0.trimmingCharacters(in: .whitespacesAndNewlines), vocabulary: config.keywords) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private var preview: String {
        (committed + [partial])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: - Receive loop

    private func runReceiveLoop() async {
        guard let task else { return }
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                switch message {
                case .string(let text): handleServerMessage(Data(text.utf8))
                case .data(let data): handleServerMessage(data)
                @unknown default: break
                }
                if readerFinished { return }
            } catch {
                if !aborted && !finalReceived {
                    // Rejections (bad key) surface as an HTTP upgrade
                    // failure or a close code + reason.
                    var reason = error.localizedDescription
                    if let task = self.task {
                        if let http = task.response as? HTTPURLResponse, http.statusCode >= 400 {
                            reason = "HTTP \(http.statusCode)"
                        } else if task.closeCode != .invalid {
                            let detail = task.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                            reason = "server closed (\(task.closeCode.rawValue)) \(detail)"
                        }
                    }
                    Log.transcription.error("ws receive failed: \(reason, privacy: .public)")
                    recorder?.event("error", ["reason": reason])
                    failed = true
                    if errorText == nil { errorText = reason }
                }
                readerFinished = true
                return
            }
        }
    }

    private func handleServerMessage(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["message_type"] as? String else { return }
        if type != "partial_transcript" {
            recorder?.server(obj)  // partials are many; the final is enough
        }
        switch type {
        case "session_started":
            guard !setupDone else { return }
            setupDone = true
            lastEventAt = ContinuousClock.now
            let elapsed = ContinuousClock.now - startedAt
            Log.transcription.info("connected in \(Int(elapsed / .milliseconds(1))) ms; flushing \(self.pendingAudio.count) buffered chunk(s)")
            let buffered = pendingAudio
            pendingAudio.removeAll()
            for chunk in buffered { sendAudioChunk(chunk) }
            if pendingClose { sendClose() }

        case "partial_transcript":
            partial = (obj["text"] as? String) ?? ""
            lastEventAt = ContinuousClock.now
            speechSinceEventS = 0
            onInterim(preview)

        case "committed_transcript":
            let text = (obj["text"] as? String) ?? ""
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { committed.append(text) }
            partial = ""
            lastEventAt = ContinuousClock.now
            speechSinceEventS = 0
            onInterim(preview)
            if commitSent {
                finalReceived = true
                readerFinished = true
            }

        case "warning":
            Log.transcription.warning("server warning: \(String(describing: obj["warning"] ?? ""), privacy: .public)")

        case "insufficient_audio_activity":
            // Nothing intelligible was said: an empty result, not a failure.
            if commitSent {
                finalReceived = true
                readerFinished = true
            }

        default:
            // Every error type (`error`, `auth_error`, `quota_exceeded`,
            // `rate_limited`, `commit_throttled`, `input_error`, …) carries
            // an `error` string.
            guard let msg = obj["error"] as? String else { return }
            Log.transcription.error("server \(type, privacy: .public): \(msg, privacy: .public)")
            if errorText == nil { errorText = "\(type): \(msg)" }
            // Before setup the session is unusable (bad key/config); after
            // the commit nothing more will arrive.
            if !setupDone || closing {
                failed = true
                readerFinished = true
            }
        }
    }
}
