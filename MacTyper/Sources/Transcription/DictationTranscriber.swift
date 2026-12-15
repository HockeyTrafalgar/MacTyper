import Foundation

/// One dictation's transcription: the session whose text gets pasted, plus —
/// when that model can't stream while you speak (gpt-transcribe only starts
/// after the commit) — a parallel gpt-live-transcribe session fed the same
/// audio, used only for the live overlay preview and as a fallback if the
/// primary fails. Same surface as a single session, so the controller
/// doesn't care which mode is active.
actor DictationTranscriber {
    private let primary: OpenAITranscriptionSession
    private let preview: OpenAITranscriptionSession?

    init(config: OpenAITranscriptionSession.Config,
         onInterim: @escaping @Sendable (String) -> Void,
         onStalled: @escaping @Sendable () -> Void = {},
         recorder: SessionRecorder? = nil) {
        if config.model == OpenAITranscriptionSession.previewModel {
            primary = OpenAITranscriptionSession(config: config, onInterim: onInterim,
                                                 onStalled: onStalled, recorder: recorder)
            preview = nil
        } else {
            // The primary's deltas only arrive after release; the overlay is
            // showing "processing" by then, so they are not displayed.
            primary = OpenAITranscriptionSession(config: config, onInterim: { _ in },
                                                 onStalled: onStalled, recorder: recorder)
            var previewConfig = config
            previewConfig.model = OpenAITranscriptionSession.previewModel
            preview = OpenAITranscriptionSession(config: previewConfig, onInterim: onInterim)
        }
    }

    func connect() async {
        await primary.connect()
        await preview?.connect()
    }

    nonisolated func enqueue(_ pcm: Data, level: Double) {
        primary.enqueue(pcm, level: level)
        preview?.enqueue(pcm, level: level)
    }

    /// The primary's text; the preview's only when the primary produced
    /// nothing. The preview is dropped as soon as the primary is done.
    func finish() async -> String? {
        guard let preview else { return await primary.finish() }
        let previewTask = Task { await preview.finish() }
        if let text = await primary.finish() {
            previewTask.cancel()
            await preview.abort()
            return text
        }
        let fallback = await previewTask.value
        if fallback != nil {
            Log.transcription.warning("primary transcript empty/failed — using live preview text")
        }
        return fallback
    }

    func abort() async {
        await primary.abort()
        await preview?.abort()
    }

    func failureDescription() async -> String? {
        await primary.failureDescription()
    }

    var stalled: Bool {
        get async { await primary.stalled }
    }
}
