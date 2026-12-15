import Foundation

/// One OpenAI Realtime transcription session per dictation (or per rotated
/// part of a long one).
///
/// Wire protocol (JSON events over WebSocket):
///  1. connect `wss://api.openai.com/v1/realtime?intent=transcription`
///     with `Authorization: Bearer <key>` — no `model` query param (that
///     would open a conversation session instead).
///  2. server → `session.created`; client → `session.update` with
///     `session.audio.input.{format: audio/pcm @ 24 kHz, transcription:
///     {model, languages, keywords, prompt}, turn_detection: null}` —
///     server VAD off: push-to-talk brackets the speech itself.
///  3. server → `session.updated`; audio buffered until then is flushed.
///  4. client → `input_audio_buffer.append {audio: <b64 PCM16>}` per chunk.
///  5. on finish: a short silence pad, then `input_audio_buffer.commit`.
///  6. server → `conversation.item.input_audio_transcription.delta`
///     (`item_id`, `delta`) while audio streams, then `.completed`
///     (`item_id`, `transcript`) or `.failed`, plus `error` events.
///
/// Audio fed before `session.updated` is buffered and flushed on the ack, so
/// the handshake overlaps with the first words.
actor OpenAITranscriptionSession {
    struct Config {
        var apiKey: String
        var model: String
        /// ISO-639-1 codes ("en", "ru"); empty = auto-detect.
        var languages: [String]
        var keywords: [String]
        var finishTimeoutS: Double
        var prompt: String? = OpenAITranscriptionSession.prompt
        /// "near_field" | "far_field" | nil (off).
        var noiseReduction: String? = nil
        /// Latency/accuracy trade-off ("minimal"…"xhigh"); only some models accept it.
        var delay: String? = nil
    }

    /// Model for the live overlay preview (streams deltas while speaking).
    static let previewModel = "gpt-live-transcribe"
    static let defaultModel = "gpt-transcribe"
    /// Models offered in Settings for the pasted text, best first. Replaying
    /// real mixed Russian/English dictations, `gpt-transcribe` was clearly
    /// more accurate (terms like "тритмент-план", names, punctuation) at
    /// ~0.3–0.8 s more latency after release; `gpt-live-transcribe` alone
    /// is the fastest option.
    static let models = ["gpt-transcribe", "gpt-live-transcribe"]

    /// Short context for the model. Kept generic: anything specific here is
    /// a phrase the model may hallucinate back on silence.
    static let prompt = "Dictation typed into a text field. Transcribe exactly what is said, with natural punctuation and capitalization."

    /// The prompt for the given ISO-639-1 languages. With more than one, say
    /// the speaker mixes them — without this the model "normalizes" English
    /// terms inside Russian speech into look-alike Russian words.
    static func prompt(forLanguages languages: [String]) -> String {
        guard languages.count > 1 else { return prompt }
        let en = Locale(identifier: "en")
        let names = languages.map { en.localizedString(forLanguageCode: $0) ?? $0 }
        let list = names.count == 2 ? "\(names[0]) and \(names[1])"
            : names.dropLast().joined(separator: ", ") + " and " + names.last!
        return "Dictation by a multilingual speaker who mixes \(list) within the same sentence, "
            + "often using English business and technical terms. Write each word in its own language's script, "
            + "exactly as spoken; never translate. Use natural punctuation."
    }

    private let config: Config
    private let onInterim: @Sendable (String) -> Void
    /// Fired once when the server stops responding while speech is streaming.
    private let onStalled: @Sendable () -> Void

    // Stall detection: speech is flowing but no transcript delta has
    // arrived for a while. Only meaningful for models that stream deltas
    // during speech.
    private static let quietLevel = 0.06
    private static let stallAfter = Duration.seconds(12)
    private static let speechForStallS = 3.0
    private var speechSinceEventS = 0.0
    private(set) var stalled = false
    private var streamsDeltas: Bool { config.model.contains("live") }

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
    private var committed = false
    private var aborted = false
    private var failed = false
    private(set) var errorText: String?
    private var readerFinished = false
    private var lastDeltaAt = ContinuousClock.now
    private let startedAt = ContinuousClock.now

    // Transcript state, keyed by conversation item. One commit per session
    // normally means one item, but nothing here assumes it.
    private var itemOrder: [String] = []
    private var deltas: [String: String] = [:]
    private var completed: [String: String] = [:]
    private var itemFailed: Set<String> = []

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

    /// The API rejects the whole session update over one bad keyword:
    /// no `<`, `>`, CR or LF allowed.
    static func sanitizedKeywords(_ terms: [String]) -> [String] {
        var out: [String] = []
        for term in terms {
            // Filter scalars, not Characters: "\r\n" is one Character in Swift.
            let banned: Set<Unicode.Scalar> = ["<", ">", "\r", "\n"]
            let cleaned = String(String.UnicodeScalarView(term.unicodeScalars.filter { !banned.contains($0) }))
                .trimmingCharacters(in: .whitespaces)
            if !cleaned.isEmpty, !out.contains(cleaned) { out.append(cleaned) }
        }
        return out
    }

    static func sessionUpdate(for config: Config) -> [String: Any] {
        var transcription: [String: Any] = ["model": config.model]
        if let prompt = config.prompt, !prompt.isEmpty { transcription["prompt"] = prompt }
        if let delay = config.delay { transcription["delay"] = delay }
        if !config.languages.isEmpty { transcription["languages"] = config.languages }
        let keywords = sanitizedKeywords(config.keywords)
        if !keywords.isEmpty { transcription["keywords"] = keywords }
        var input: [String: Any] = [
            "format": ["type": "audio/pcm", "rate": Int(AudioCapture.wireSampleRate)],
            "transcription": transcription,
            // Push-to-talk: we know when speech ends.
            "turn_detection": NSNull(),
        ]
        if let nr = config.noiseReduction { input["noise_reduction"] = ["type": nr] }
        return [
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": ["input": input],
            ] as [String: Any],
        ]
    }

    // MARK: - Lifecycle

    func connect() {
        startAudioPump()
        var request = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!)
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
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
        guard streamsDeltas else { return }
        if level >= Self.quietLevel { speechSinceEventS += chunkS }
        guard !stalled,
              speechSinceEventS >= Self.speechForStallS,
              ContinuousClock.now - lastDeltaAt >= Self.stallAfter else { return }
        stalled = true
        Log.transcription.warning("transcription stalled: \(self.speechSinceEventS, format: .fixed(precision: 1)) s of speech with no transcript")
        onStalled()
    }

    private func sendAudioChunk(_ pcm: Data) {
        sendJSON(["type": "input_audio_buffer.append", "audio": pcm.base64EncodedString()])
    }

    /// Signal end-of-speech and wait for the final transcript. Returns the
    /// text, or nil when the session failed / heard nothing. Bounded by the
    /// finish timeout; on timeout the streamed deltas are used.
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
            // Handshake still in flight: the session.updated handler sends
            // the buffered audio and then the commit, keeping wire order.
            pendingClose = true
        }

        let deadline = ContinuousClock.now + .seconds(config.finishTimeoutS)
        while !readerFinished && !transcriptComplete && !aborted {
            if ContinuousClock.now >= deadline {
                Log.transcription.warning("finish: no completed transcript within \(self.config.finishTimeoutS, format: .fixed(precision: 1))s — using streamed text")
                break
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        if aborted { return nil }
        let merged = mergedText()
        let text: String? = merged.isEmpty ? nil : merged
        recorder?.event("result", ["text": text ?? "", "failed": failed, "error": errorText ?? ""])
        teardown()
        recorder?.save()
        return text
    }

    /// Committed, and every item the server told us about is done.
    private var transcriptComplete: Bool {
        committed && !itemOrder.isEmpty
            && itemOrder.allSatisfy { completed[$0] != nil || itemFailed.contains($0) }
    }

    /// A short trailing silence (words spoken right at an abrupt end are
    /// otherwise easy to clip), then commit — which triggers the final.
    private func sendClose() {
        sendAudioChunk(Data(count: Int(AudioCapture.wireBytesPerSecond * 0.3)))
        sendJSON(["type": "input_audio_buffer.commit"])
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
        let parts = itemOrder.map { id -> String in
            let text = completed[id] ?? deltas[id] ?? ""
            return VocabularyEcho.strip(text.trimmingCharacters(in: .whitespacesAndNewlines),
                                        vocabulary: config.keywords)
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    private var preview: String {
        itemOrder.map { completed[$0] ?? deltas[$0] ?? "" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func noteItem(_ id: String) {
        if !itemOrder.contains(id) { itemOrder.append(id) }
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
                if !aborted && !transcriptComplete {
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
              let type = obj["type"] as? String else { return }
        if type != "conversation.item.input_audio_transcription.delta" {
            recorder?.server(obj)  // deltas are many and tiny; the final is enough
        }
        switch type {
        case "session.created":
            sendJSON(Self.sessionUpdate(for: config))

        case "session.updated":
            guard !setupDone else { return }
            setupDone = true
            lastDeltaAt = ContinuousClock.now
            let elapsed = ContinuousClock.now - startedAt
            Log.transcription.info("connected in \(Int(elapsed / .milliseconds(1))) ms; flushing \(self.pendingAudio.count) buffered chunk(s)")
            let buffered = pendingAudio
            pendingAudio.removeAll()
            for chunk in buffered { sendAudioChunk(chunk) }
            if pendingClose { sendClose() }

        case "input_audio_buffer.committed":
            committed = true
            if let id = obj["item_id"] as? String { noteItem(id) }

        case "conversation.item.input_audio_transcription.delta":
            guard let id = obj["item_id"] as? String, let delta = obj["delta"] as? String else { return }
            noteItem(id)
            deltas[id, default: ""] += delta
            lastDeltaAt = ContinuousClock.now
            speechSinceEventS = 0
            onInterim(preview)

        case "conversation.item.input_audio_transcription.completed":
            guard let id = obj["item_id"] as? String else { return }
            noteItem(id)
            completed[id] = (obj["transcript"] as? String) ?? ""
            lastDeltaAt = ContinuousClock.now
            onInterim(preview)
            if closing && transcriptComplete { readerFinished = true }

        case "conversation.item.input_audio_transcription.failed":
            let msg = ((obj["error"] as? [String: Any])?["message"] as? String) ?? "transcription failed"
            Log.transcription.error("item transcription failed: \(msg, privacy: .public)")
            if let id = obj["item_id"] as? String { noteItem(id); itemFailed.insert(id) }
            if errorText == nil { errorText = msg }
            if closing && transcriptComplete {
                if completed.isEmpty && deltas.isEmpty { failed = true }
                readerFinished = true
            }

        case "error":
            let err = obj["error"] as? [String: Any]
            let msg = (err?["message"] as? String) ?? "unknown error"
            let code = (err?["code"] as? String) ?? ""
            Log.transcription.error("server error \(code, privacy: .public): \(msg, privacy: .public)")
            if errorText == nil { errorText = msg }
            // Before setup, the session is unusable (bad config/key). After
            // commit, the commit itself was refused (e.g. buffer too short) —
            // nothing more will arrive.
            if !setupDone || closing {
                failed = true
                readerFinished = true
            }

        default:
            break
        }
    }
}
