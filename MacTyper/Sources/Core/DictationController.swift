import Foundation
import AppKit

/// Central dictation state machine. All triggers (hotkeys, mouse, menu)
/// call into this on the main actor, which gives the same ordering
/// guarantee the Python version got from running handlers inline on the
/// listener thread: a press's start always lands before its release's stop.
///
/// Semantics (ported from `on_press`/`on_release`):
///  - Right-⌘ / F18 / mouse long-press: hold-to-talk (release → stop).
///  - F19: toggle; F19 while F18 held → latch (F18 release no longer
///    stops; only another F19 tap does).
///  - Esc while recording: cancel — nothing is pasted.
///  - A hold-to-talk press released in under `minHoldS` is discarded as
///    an accidental tap: nothing is transcribed or pasted.
@MainActor
final class DictationController {
    enum Trigger { case rightCmd, f18, f19, mouse, menu }

    /// Triggers whose press duration IS the dictation (release stops it),
    /// as opposed to the toggles where a short tap is the whole gesture.
    private static func isHoldToTalk(_ trigger: Trigger) -> Bool {
        switch trigger {
        case .rightCmd, .f18, .mouse: return true
        case .f19, .menu: return false
        }
    }

    private enum State { case idle, recording, finishing }

    /// Mutable state owned by one dictation (press→paste). A new press can
    /// start a fresh run while the previous one is still finishing in the
    /// background; identity (`run === self.run`) tells late callbacks and
    /// the finish task whether they belong to the current dictation.
    @MainActor private final class Run {
        var completedParts: [String] = []   // filled by index as rotated sessions finish
        var partTasks: [Task<Void, Never>] = []
        var stalled = false
        var stopRequestedAt: Date?
        let dictationID = SessionRecorder.newDictationID()
        var sessionsStarted = 0
    }

    private var state: State = .idle
    private var latched = false
    private var cancelled = false
    private var session: ElevenLabsTranscriptionSession?
    private var run = Run()
    /// After a release, keep routing audio to the finishing session for
    /// `releaseTailS`: the last ~100–250 ms of speech is still in flight
    /// when the trigger fires, and clipping it cuts the final word — a
    /// truncated sentence the model then tends to drop entirely.
    private var releaseTail: (session: ElevenLabsTranscriptionSession, until: Date)?
    private static let releaseTailS: TimeInterval = 0.35

    // Long-dictation session rotation. One committed turn can come back
    // truncated when it grows too long (a 165 s turn was cut at ~80 s), so after
    // ~45 s we hand off to a fresh session at the next ≥0.6 s pause. The
    // old session finishes in the background into its reserved slot; the
    // final paste joins all slots plus the last session's text in order.
    private static let rotateAfterS: TimeInterval = 45
    private static let rotateQuietLevel = 0.06
    /// Measured in AUDIO time: chunk length depends on the device's rate
    /// and I/O buffer (~43 ms on the built-in mic at 96 kHz), so a chunk
    /// count silently shrank this to ~0.2 s — an ordinary gap between
    /// words — and long dictations were split mid-sentence.
    private static let rotateQuietS: TimeInterval = 0.6
    private var sessionStartedAt = Date()
    private var quietS: TimeInterval = 0

    /// Hold-to-talk presses shorter than this are treated as accidental
    /// taps and thrown away: no transcription, no paste. Toggle triggers
    /// (F19, menu) are deliberate taps, so they are never discarded.
    private static let minHoldS: TimeInterval = 1.0
    private var recordingStartedAt = Date()

    let audio: AudioCapture
    let paste: PasteService
    let overlay: OverlayController
    var onStateChange: ((Bool) -> Void)?  // recording indicator for the status item

    private var settings: AppSettings { AppSettings.shared }

    init(audio: AudioCapture, paste: PasteService, overlay: OverlayController) {
        self.audio = audio
        self.paste = paste
        self.overlay = overlay
        audio.onAudio = { [weak self] pcm, level in
            // Called on the audio queue. DispatchQueue.main is FIFO — a
            // `Task { @MainActor }` per chunk is not, and reordered chunks
            // are garbled speech that the model quietly leaves out.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.state == .recording {
                        self.overlay.setLevel(level)
                        self.session?.enqueue(pcm, level: level)
                        self.maybeRotateSession(level: level, chunkS: Double(pcm.count) / AudioCapture.wireBytesPerSecond)
                    } else if let tail = self.releaseTail, Date() < tail.until {
                        // Audio captured before the release, still in the
                        // pipeline (HAL buffer + queue hops) when it fired.
                        tail.session.enqueue(pcm, level: level)
                    }
                }
            }
        }
    }

    var isRecording: Bool { state == .recording }

    // MARK: - Trigger entry points

    func start(trigger: Trigger) {
        // A press while the previous dictation is still finishing must not
        // be swallowed — that would lock the user out until the (possibly
        // slow) finish resolves. Let the old run keep wrapping up in the
        // background and start a fresh one now.
        if state == .finishing {
            Log.app.info("start during finish — previous dictation continues in background")
            state = .idle
        }
        guard state == .idle else {
            Log.app.debug("start ignored (already recording)")
            return
        }
        let apiKey = settings.apiKey
        guard !apiKey.isEmpty else {
            Log.app.warning("start blocked: no ElevenLabs API key configured")
            overlay.showError("Set your ElevenLabs API key in MacTyper Settings")
            NotificationCenter.default.post(name: .macTyperNeedsAPIKey, object: nil)
            return
        }
        state = .recording
        latched = false
        cancelled = false
        Log.app.info("🎤 dictation start (\(String(describing: trigger)))")

        recordingStartedAt = Date()
        paste.sessionBegin()
        run = Run()
        let s = makeSession(apiKey: apiKey, run: run)
        session = s
        sessionStartedAt = Date()
        quietS = 0
        Task { await s.connect() }
        audio.beginSession()
        MediaPauser.shared.dictationStarted()
        overlay.show(status: "Listening…")
        onStateChange?(true)
    }

    private func makeSession(apiKey: String, run: Run) -> ElevenLabsTranscriptionSession {
        let config = ElevenLabsTranscriptionSession.Config(
            apiKey: apiKey,
            model: settings.transcriptionModel,
            languages: ElevenLabsTranscriptionSession.isoLanguages(fromHints: settings.languageHintList),
            keywords: settings.vocabularyList,
            finishTimeoutS: settings.finishTimeoutS)
        run.sessionsStarted += 1
        let recorder = settings.keepDiagnostics
            ? SessionRecorder(dictationID: run.dictationID, part: run.sessionsStarted) : nil
        return ElevenLabsTranscriptionSession(config: config, onInterim: { preview in
            Task { @MainActor in
                guard let self = DictationControllerShared.instance,
                      self.run === run else { return }
                self.overlayPreview(preview)
            }
        }, onStalled: {
            Task { @MainActor in
                guard let self = DictationControllerShared.instance,
                      self.run === run else { return }
                run.stalled = true
                guard self.state == .recording else { return }
                self.overlay.showError(
                    "⚠️ Transcription stalled — stop now; what was heard will be pasted",
                    autoHideAfter: 8)
            }
        }, recorder: recorder)
    }

    /// After ~45 s on one session, hand off to a fresh one at the first
    /// ≥0.6 s pause. The new session buffers audio through its handshake, so
    /// nothing is lost; the old one finishes in the background and drops its
    /// transcript into a reserved slot for the final join. Rotating at a
    /// real pause keeps the seam at a natural sentence boundary.
    private func maybeRotateSession(level: Double, chunkS: TimeInterval) {
        guard state == .recording else { return }
        quietS = level < Self.rotateQuietLevel ? quietS + chunkS : 0
        guard quietS >= Self.rotateQuietS,
              Date().timeIntervalSince(sessionStartedAt) >= Self.rotateAfterS,
              let old = session else { return }
        let apiKey = settings.apiKey
        guard !apiKey.isEmpty else { return }
        Log.app.notice("rotating to a fresh session at a pause (long dictation, part \(self.run.completedParts.count + 1) done)")

        let run = self.run
        let slot = run.completedParts.count
        run.completedParts.append("")
        run.partTasks.append(Task { [weak self] in
            let text = await old.finish()
            await MainActor.run {
                guard run.completedParts.indices.contains(slot) else { return }
                run.completedParts[slot] = text ?? ""
                if let self, self.run === run {
                    self.overlayPreview("")  // refresh with the finalized part
                }
            }
        })

        let fresh = makeSession(apiKey: apiKey, run: run)
        session = fresh
        sessionStartedAt = Date()
        quietS = 0
        Task { await fresh.connect() }
    }

    fileprivate func overlayPreview(_ text: String) {
        guard state == .recording || state == .finishing else { return }
        let full = (run.completedParts + [text])
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        overlay.setText(full)
    }

    func stop(trigger: Trigger) {
        guard state == .recording else { return }
        // Hold-to-talk releases don't stop a latched session.
        if latched && trigger != .f19 && trigger != .menu {
            Log.app.debug("release ignored (latched mode)")
            return
        }
        // A quick tap on a hold-to-talk trigger is almost always accidental
        // (and too short to hold speech anyway) — drop it silently.
        let held = Date().timeIntervalSince(recordingStartedAt)
        if Self.isHoldToTalk(trigger), held < Self.minHoldS {
            Log.app.info("press too short (\(Int(held * 1000)) ms) — ignoring as accidental")
            discard()
            return
        }
        state = .finishing
        latched = false
        run.stopRequestedAt = Date()
        overlay.setProcessing()
        onStateChange?(false)
        MediaPauser.shared.dictationEnded()
        Log.app.info("✅ dictation stop — finishing")

        guard let session else {
            audio.endSession()
            finishCleanup()
            return
        }
        self.session = nil
        releaseTail = (session, Date().addingTimeInterval(Self.releaseTailS))
        let run = self.run
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.releaseTailS))
            await MainActor.run {
                guard let self else { return }
                if self.releaseTail?.session === session { self.releaseTail = nil }
                // A new dictation may already own the microphone session.
                if self.state != .recording { self.audio.endSession() }
            }
            let text = await session.finish()
            let failure = await session.failureDescription()
            let stalled = await session.stalled
            // Rotated-out sessions finish in the background — wait for all
            // of their transcripts before assembling the paste.
            for task in run.partTasks { await task.value }
            await MainActor.run {
                guard let self else { return }
                let full = (run.completedParts + [text ?? ""])
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                self.deliver(full.isEmpty ? nil : full,
                             failure: failure,
                             stalled: stalled || run.stalled,
                             run: run)
            }
        }
    }

    func f19Tapped(whileF18Held f18Held: Bool) {
        switch state {
        case .recording:
            if f18Held && !latched {
                latched = true
                Log.app.info("F19 while F18 held → latched (permanent) mode")
            } else {
                stop(trigger: .f19)
            }
        case .idle:
            start(trigger: .f19)
        case .finishing:
            break
        }
    }

    func toggleFromMenu() {
        switch state {
        case .idle: start(trigger: .menu)
        case .recording: stop(trigger: .menu)
        case .finishing: break
        }
    }

    func cancel() {
        guard state == .recording else { return }
        Log.app.info("✖ dictation cancelled")
        discard()
    }

    /// Tear the current dictation down without transcribing or pasting:
    /// the audio stops, the session is aborted, the overlay goes away.
    private func discard() {
        cancelled = true
        state = .finishing
        latched = false
        audio.endSession()
        onStateChange?(false)
        MediaPauser.shared.dictationEnded()
        if let session {
            self.session = nil
            Task { await session.abort() }
        }
        for task in run.partTasks { task.cancel() }
        overlay.hide()
        finishCleanup()
    }

    // MARK: - Delivery

    private func deliver(_ text: String?, failure: String? = nil, stalled: Bool = false, run: Run) {
        // A finish superseded by a newer dictation still pastes its text,
        // but must not touch the overlay or the state machine — those
        // belong to the run the user is dictating now.
        let current = run === self.run && state == .finishing
        defer { if current { finishCleanup() } }
        guard !cancelled || !current else { return }
        guard let text, !text.isEmpty else {
            if let failure {
                Log.app.error("session failed: \(failure, privacy: .public)")
                if current {
                    overlay.showError("Transcription failed — \(Self.friendlyFailure(failure))", autoHideAfter: 4)
                }
            } else {
                Log.app.warning("no transcript — nothing to paste")
                if current {
                    overlay.showError("No speech recognized", autoHideAfter: 1.2)
                }
            }
            return
        }
        if let t0 = run.stopRequestedAt {
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            Log.app.info("transcript ready \(ms) ms after release (\(text.count) chars, current=\(current))")
        }
        if current { overlay.setText(text) }
        // Keep a copy before pasting: if the paste lands in the wrong app
        // (or is blocked), the History window is the way to get it back.
        DictationHistory.shared.record(text)
        // Trailing space so consecutive dictations don't run together.
        paste.paste(text + " ") { [weak self] outcome in
            guard let self else { return }
            // Don't hijack the overlay of a newer dictation in progress.
            let onScreen = self.state == .idle
            switch outcome {
            case .delivered:
                break
            case .notConsumed, .blocked:
                // The text is safe (clipboard + History) but did not land —
                // say so loudly instead of the user finding nothing there.
                if onScreen {
                    self.overlay.showError("⚠️ Paste didn't land — press ⌘V (also in History)", autoHideAfter: 6)
                }
            }
        }
        guard current else { return }
        // Whatever was heard is pasted either way; when the session stalled
        // or died mid-dictation, say so instead of silently delivering half.
        if stalled || failure != nil {
            Log.app.warning("partial transcript delivered (stalled=\(stalled), failure=\(failure ?? "none", privacy: .public))")
            overlay.showError("⚠️ Pasted what was heard — transcription stopped early", autoHideAfter: 5)
        } else {
            overlay.hide()
        }
    }

    private static func friendlyFailure(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("api key") || lower.contains("api_key") || lower.contains("unauthenticated")
            || lower.contains("permission") || lower.contains("403") || lower.contains("401")
            || lower.contains("incorrect api key") || lower.contains("invalid_api_key")
            || lower.contains("auth_error") || lower.contains("unauthorized") {
            return "check your ElevenLabs API key in Settings"
        }
        if lower.contains("offline") || lower.contains("not connected") || lower.contains("network") {
            return "no internet connection"
        }
        return String(raw.prefix(120))
    }

    private func finishCleanup() {
        state = .idle
        cancelled = false
        quietS = 0
        run = Run()
    }
}

/// Weak global hook so the session's @Sendable interim callback can reach
/// the main-actor controller without capturing it across concurrency
/// domains at init time.
enum DictationControllerShared {
    @MainActor static weak var instance: DictationController?
}

extension Notification.Name {
    static let macTyperNeedsAPIKey = Notification.Name("macTyperNeedsAPIKey")
}
