import AppKit
import CoreAudio
import CoreGraphics

/// Pauses whatever media is playing while the user dictates, and resumes it
/// afterwards.
///
/// Why the media key: on macOS 15.4+ the MediaRemote now-playing API
/// (`MRMediaRemoteGetNowPlayingApplicationIsPlaying`, `MRMediaRemoteSendCommand`)
/// silently does nothing for third-party apps — it reports "not playing" and
/// drops commands. The system Play/Pause media key still reaches the
/// now-playing app (Music, Spotify, a browser tab, …), but it is a TOGGLE:
/// pressed while nothing plays, it starts playback (or launches Music).
///
/// So the key is only sent when another process is actually running audio
/// output (CoreAudio process objects), and afterwards we check that we did
/// not start something instead: if a process that was silent began output
/// right after the key, the key started playback — it is pressed again to
/// undo and nothing is resumed later. Resume = one more press, only when we
/// paused something.
@MainActor
final class MediaPauser {
    static let shared = MediaPauser()

    /// Processes (other than us) with active audio output.
    var outputProcesses: () -> Set<pid_t> = { OutputProcesses.current() }
    /// Press-and-release of the Play/Pause media key.
    var sendPlayPause: () -> Bool = { MediaKey.postPlayPause() }
    var isEnabled: () -> Bool = { AppSettings.shared.pauseMediaWhileDictating }

    /// How long after the key we look for a process that *started* output.
    var verifyDelay: TimeInterval = 0.6
    /// Resume waits past the controller's release tail (0.35 s) so the
    /// first notes of the music don't leak into the last word.
    var resumeDelay: TimeInterval = 0.5

    private(set) var pausedByUs = false
    private var verifyWork: DispatchWorkItem?
    private var resumeWork: DispatchWorkItem?

    func dictationStarted() {
        // Back-to-back dictations: the music is still paused from the
        // previous one — keep it that way instead of a resume/pause blip.
        if let resumeWork {
            resumeWork.cancel()
            self.resumeWork = nil
            Log.audio.info("media: next dictation started — keeping media paused")
            return
        }
        guard !pausedByUs, isEnabled() else { return }
        let before = outputProcesses()
        guard !before.isEmpty else {
            Log.audio.debug("media: nothing playing — not pausing")
            return
        }
        guard sendPlayPause() else {
            Log.audio.warning("media: could not post Play/Pause (no Accessibility access)")
            return
        }
        pausedByUs = true
        Log.audio.info("media: paused (\(before.count) process(es) were playing)")

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.verifyPause(before: before) }
        }
        verifyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + verifyDelay, execute: work)
    }

    func dictationEnded() {
        guard pausedByUs, resumeWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.resume() }
        }
        resumeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + resumeDelay, execute: work)
    }

    /// Quitting mid-dictation must not leave the user's music paused.
    func resumeNowIfPaused() {
        resumeWork?.cancel()
        resume()
    }

    private func verifyPause(before: Set<pid_t>) {
        verifyWork = nil
        guard pausedByUs else { return }
        let started = outputProcesses().subtracting(before)
        guard !started.isEmpty else { return }
        // The key woke up a paused player rather than pausing the one that
        // was playing (e.g. a call app was the only thing outputting).
        _ = sendPlayPause()
        pausedByUs = false
        Log.audio.notice("media: Play/Pause started playback instead of pausing — undone")
    }

    private func resume() {
        resumeWork = nil
        verifyWork?.cancel()
        verifyWork = nil
        guard pausedByUs else { return }
        pausedByUs = false
        _ = sendPlayPause()
        Log.audio.info("media: resumed")
    }
}

/// CoreAudio's per-process view (macOS 14+): which client processes have
/// output IO running right now.
enum OutputProcesses {
    static func current() -> Set<pid_t> {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }

        let me = ProcessInfo.processInfo.processIdentifier
        var result = Set<pid_t>()
        for id in ids {
            guard uint32(id, kAudioProcessPropertyIsRunningOutput) != 0 else { continue }
            let pid = pid_t(bitPattern: uint32(id, kAudioProcessPropertyPID))
            if pid > 0, pid != me { result.insert(pid) }
        }
        return result
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr else { return 0 }
        return value
    }
}

/// Synthesizes the keyboard's Play/Pause media key (an NX system-defined
/// event). Needs the same post-event (Accessibility) access as the paste.
enum MediaKey {
    private static let playKeyType = 16  // NX_KEYTYPE_PLAY

    static func postPlayPause() -> Bool {
        guard CGPreflightPostEventAccess() else { return false }
        return post(down: true) && post(down: false)
    }

    private static func post(down: Bool) -> Bool {
        let state = down ? 0xA : 0xB
        guard let event = NSEvent.otherEvent(
            with: .systemDefined,
            location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            subtype: 8,  // NX_SUBTYPE_AUX_CONTROL_BUTTONS
            data1: (playKeyType << 16) | (state << 8),
            data2: -1),
              let cg = event.cgEvent else { return false }
        cg.post(tap: .cghidEventTap)
        return true
    }
}
