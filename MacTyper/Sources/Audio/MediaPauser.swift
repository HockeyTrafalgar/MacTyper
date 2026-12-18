import AppKit
import AudioToolbox
import CoreAudio
import CoreGraphics

/// Pauses whatever media is playing while the user dictates, and resumes it
/// afterwards — fading out before the pause and back in after the resume.
/// Nothing is ever resumed unless this paused it.
///
/// Apple Music is driven directly (AppleScript): its real player state, its
/// own `pause`/`play`, and its own `sound volume` for the fades — exact, and
/// independent of the output device (an audio interface like a Focusrite
/// has no software volume to fade).
///
/// Other players get the system Play/Pause media key. MediaRemote no longer
/// works for third-party apps on macOS 15.4+, so the key is the only route,
/// and it is a TOGGLE: pressed while nothing plays it STARTS playback. So:
///  - the key is only pressed when another process has audio output running
///    (CoreAudio process objects);
///  - never while Music is open but paused — the key would most likely go
///    to Music and start it;
///  - if a process that was silent starts output right after the press, the
///    key started something: it is pressed again to undo, nothing resumes.
/// Fades on this route ramp the output DEVICE volume (when it has one).
///
/// While a volume is held below the user's level, that level is persisted,
/// so a crash mid-fade can't leave things silent (`restoreVolumeAfterCrash`).
@MainActor
final class MediaPauser {
    static let shared = MediaPauser()

    /// Processes (other than us) with active audio output.
    var outputProcesses: () -> Set<pid_t> = { OutputProcesses.current() }
    /// Press-and-release of the Play/Pause media key.
    var sendPlayPause: () -> Bool = { MediaKey.postPlayPause() }
    var isEnabled: () -> Bool = { AppSettings.shared.pauseMediaWhileDictating }
    /// Output volume of the current default device; nil = no fade possible.
    var volume: () -> VolumeControl? = { OutputVolume.defaultDevice() }
    var music: MusicControlling = MusicApp()

    /// Key route: how long after the press we look for a process that
    /// *started* output. The volume stays down until then, which also covers
    /// the player's own latency in actually stopping.
    var verifyDelay: TimeInterval = 0.6
    /// Music route: let `pause` land before Music's volume goes back up.
    var musicPauseSettle: TimeInterval = 0.15
    /// Resume waits past the controller's release tail (0.35 s) so the
    /// first notes of the music don't leak into the last word.
    var resumeDelay: TimeInterval = 0.5
    var fadeOutDuration: TimeInterval = 0.5
    var fadeInDuration: TimeInterval = 1.5
    /// Before ramping up, let the player actually start (silently).
    var playStartDelay: TimeInterval = 0.15

    private enum Phase { case idle, pausing, paused, resumeWaiting, resuming }
    private enum Route { case music, mediaKey }
    private var phase: Phase = .idle
    private var route: Route = .mediaKey
    private var task: Task<Void, Never>?
    /// Dictation ended while the pause sequence was still running.
    private var endRequested = false
    /// The pause sequence has paused the player.
    private var pausePressed = false
    /// The user's volume, while we hold it lower.
    private var fade: (control: VolumeControl, target: Float)?

    var pausedByUs: Bool { phase == .paused || phase == .resumeWaiting }

    private static let savedVolumeKey = "mediaFadeRestoreVolume"
    private static let savedDeviceKey = "mediaFadeRestoreDeviceUID"

    func dictationStarted() {
        switch phase {
        case .pausing:
            endRequested = false
            return
        case .paused:
            return
        case .resumeWaiting:
            // Back-to-back dictations: the music is still paused from the
            // previous one — keep it that way instead of a resume/pause blip.
            task?.cancel()
            phase = .paused
            Log.audio.info("media: next dictation started — keeping media paused")
            return
        case .resuming:
            // Music already restarted and is fading in: fade it back out
            // from where it is.
            task?.cancel()
            phase = .idle
        case .idle:
            break
        }
        let before = isEnabled() ? outputProcesses() : []
        guard !before.isEmpty else {
            Task { await restoreVolume() }  // an interrupted fade-in must not stay quiet
            if isEnabled() { Log.audio.debug("media: nothing playing — not pausing") }
            return
        }
        phase = .pausing
        endRequested = false
        pausePressed = false
        task = Task { [weak self] in await self?.pauseSequence(before: before) }
    }

    func dictationEnded() {
        switch phase {
        case .pausing: endRequested = true
        case .paused: startResume()
        case .idle, .resumeWaiting, .resuming: break
        }
    }

    /// Quitting mid-dictation must not leave the music paused or the volume
    /// down. No fades — the process is going away.
    func resumeNowIfPaused() {
        task?.cancel()
        task = nil
        let wasPaused = phase == .paused || phase == .resumeWaiting
            || (phase == .pausing && pausePressed)
        phase = .idle
        if let fade {
            fade.control.setNow(fade.target)
            self.fade = nil
            Self.clearSavedVolume()
        }
        guard wasPaused else { return }
        switch route {
        case .music: music.playNow()
        case .mediaKey: _ = sendPlayPause()
        }
    }

    /// At launch: a crash while a volume was lowered left it there.
    static func restoreVolumeAfterCrash() {
        let d = UserDefaults.standard
        guard d.object(forKey: savedVolumeKey) != nil else { return }
        let level = d.float(forKey: savedVolumeKey)
        let uid = d.string(forKey: savedDeviceKey)
        clearSavedVolume()
        let control: VolumeControl? = uid == MusicApp.volumeUID
            ? MusicApp().volume : OutputVolume.defaultDevice()
        guard let control, control.uid == uid else { return }
        control.setNow(level)
        Log.audio.notice("media: restored volume \(level) (\(uid ?? "?", privacy: .public)) left lowered by a previous run")
    }

    // MARK: - Sequences

    private func pauseSequence(before: Set<pid_t>) async {
        let control: VolumeControl?
        switch await music.state() {
        case .playing:
            route = .music
            control = music.volume
        case .notPlaying:
            Log.audio.info("media: Music is open but not playing — leaving the media key alone")
            await restoreVolume()
            phase = .idle
            return
        case .notRunning, .unavailable:
            route = .mediaKey
            control = volume()
        }
        guard !Task.isCancelled else { return }

        // Coming from an interrupted fade-in of the same player, the real
        // level is the one already saved; otherwise it is the current one.
        if let held = fade, held.control.uid != control?.uid { await restoreVolume() }
        if fade == nil, let control, let level = await control.get(), level > 0 {
            holdVolume(control, target: level)
        }
        if let fade {
            await ramp(fade.control, to: 0, over: fadeOutDuration)
        }
        guard !Task.isCancelled else { return }

        switch route {
        case .music:
            guard await music.pause() else {
                Log.audio.warning("media: Music did not accept pause")
                await restoreVolume()
                phase = .idle
                return
            }
            pausePressed = true
            Log.audio.info("media: paused Music")
            try? await Task.sleep(for: .seconds(musicPauseSettle))
            guard !Task.isCancelled else { return }
        case .mediaKey:
            guard sendPlayPause() else {
                Log.audio.warning("media: could not post Play/Pause (no Accessibility access)")
                await restoreVolume()
                phase = .idle
                return
            }
            pausePressed = true
            Log.audio.info("media: paused via media key (\(before.count) process(es) were playing)")
            try? await Task.sleep(for: .seconds(verifyDelay))
            guard !Task.isCancelled else { return }
            let started = outputProcesses().subtracting(before)
            if !started.isEmpty {
                // The key woke up a paused player rather than pausing the one
                // that was playing (e.g. a call app was the only thing outputting).
                _ = sendPlayPause()
                Log.audio.notice("media: Play/Pause started playback instead of pausing — undone")
                await restoreVolume()
                phase = .idle
                return
            }
        }
        await restoreVolume()
        phase = .paused
        if endRequested {
            endRequested = false
            startResume()
        }
    }

    private func startResume() {
        phase = .resumeWaiting
        task = Task { [weak self] in await self?.resumeSequence() }
    }

    private func resumeSequence() async {
        try? await Task.sleep(for: .seconds(resumeDelay))
        guard !Task.isCancelled else { return }
        phase = .resuming
        let control = route == .music ? music.volume : volume()
        if let control, let level = await control.get(), level > 0 {
            holdVolume(control, target: level)
            await control.set(0)
        }
        switch route {
        case .music: _ = await music.play()
        case .mediaKey: _ = sendPlayPause()
        }
        Log.audio.info("media: resumed")
        if let fade {
            try? await Task.sleep(for: .seconds(playStartDelay))
            guard !Task.isCancelled else { return }
            await ramp(fade.control, to: fade.target, over: fadeInDuration)
            guard !Task.isCancelled else { return }
            await restoreVolume()
        }
        phase = .idle
    }

    // MARK: - Volume

    private func holdVolume(_ control: VolumeControl, target: Float) {
        fade = (control, target)
        UserDefaults.standard.set(target, forKey: Self.savedVolumeKey)
        UserDefaults.standard.set(control.uid, forKey: Self.savedDeviceKey)
    }

    private func restoreVolume() async {
        guard let fade else { return }
        self.fade = nil
        Self.clearSavedVolume()
        await fade.control.set(fade.target)
    }

    private static func clearSavedVolume() {
        UserDefaults.standard.removeObject(forKey: savedVolumeKey)
        UserDefaults.standard.removeObject(forKey: savedDeviceKey)
    }

    /// Linear ramp, ~40 steps/s. Stops early when cancelled.
    private func ramp(_ control: VolumeControl, to end: Float, over duration: TimeInterval) async {
        let start = await control.get() ?? end
        let steps = max(1, Int(duration * 40))
        for i in 1...steps {
            try? await Task.sleep(for: .seconds(duration / Double(steps)))
            if Task.isCancelled { return }
            await control.set(start + (end - start) * Float(i) / Float(steps))
        }
    }
}

protocol VolumeControl: Sendable {
    var uid: String { get }
    func get() async -> Float?
    func set(_ level: Float) async
    /// Blocking set, for quit/launch where there is no time for async work.
    func setNow(_ level: Float)
}

enum MusicState: Sendable { case notRunning, playing, notPlaying, unavailable }

protocol MusicControlling: Sendable {
    func state() async -> MusicState
    func pause() async -> Bool
    func play() async -> Bool
    func playNow()
    var volume: VolumeControl { get }
}

/// Apple Music via AppleScript. Never launches Music: every call first
/// checks that it is running. Needs Automation permission (macOS asks once:
/// "MacTyper wants to control Music"); until granted, `state()` is
/// `.unavailable` and the media-key route is used.
struct MusicApp: MusicControlling {
    static let bundleID = "com.apple.Music"
    static let volumeUID = "app:com.apple.Music"

    var volume: VolumeControl { MusicVolume() }

    func state() async -> MusicState {
        guard Self.isRunning else { return .notRunning }
        let reply = await AppleScript.run(Self.script("return (player state is playing)"))
        guard let playing = reply.bool else { return .unavailable }
        return playing ? .playing : .notPlaying
    }

    func pause() async -> Bool {
        guard Self.isRunning else { return false }
        return await AppleScript.run(Self.script("pause")).ok
    }

    func play() async -> Bool {
        guard Self.isRunning else { return false }
        return await AppleScript.run(Self.script("play")).ok
    }

    func playNow() {
        guard Self.isRunning else { return }
        _ = AppleScript.runNow(Self.script("play"))
    }

    static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// A hung Music must not stall us: every event gives up after 2 s.
    static func script(_ body: String) -> String {
        """
        with timeout of 2 seconds
        tell application id "\(bundleID)"
        \(body)
        end tell
        end timeout
        """
    }
}

/// Music's own `sound volume` (0…100), as 0…1.
struct MusicVolume: VolumeControl {
    var uid: String { MusicApp.volumeUID }

    func get() async -> Float? {
        guard MusicApp.isRunning else { return nil }
        return await AppleScript.run(MusicApp.script("return sound volume")).int.map { Float($0) / 100 }
    }

    func set(_ level: Float) async {
        guard MusicApp.isRunning else { return }
        _ = await AppleScript.run(MusicApp.script(Self.setScript(level)))
    }

    func setNow(_ level: Float) {
        guard MusicApp.isRunning else { return }
        _ = AppleScript.runNow(MusicApp.script(Self.setScript(level)))
    }

    private static func setScript(_ level: Float) -> String {
        "set sound volume to \(Int((min(max(level, 0), 1) * 100).rounded()))"
    }
}

/// Runs AppleScript on one serial background queue: Apple Events block
/// until the target app answers, which must never be the main thread.
enum AppleScript {
    struct Reply: Sendable {
        var ok = false
        var bool: Bool?
        var int: Int?
    }

    private static let queue = DispatchQueue(label: "com.timurvalishev.mactyper.applescript")

    static func run(_ source: String) async -> Reply {
        await withCheckedContinuation { cont in
            queue.async { cont.resume(returning: execute(source)) }
        }
    }

    static func runNow(_ source: String) -> Reply {
        queue.sync { execute(source) }
    }

    private static func execute(_ source: String) -> Reply {
        var error: NSDictionary?
        guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error), error == nil else {
            let code = error?[NSAppleScript.errorNumber] as? Int ?? 0
            // -1743: the user hasn't allowed MacTyper to control Music.
            Log.audio.warning("media: AppleScript error \(code)")
            return Reply()
        }
        var reply = Reply(ok: true)
        switch result.descriptorType {
        case typeTrue: reply.bool = true
        case typeFalse: reply.bool = false
        case typeBoolean: reply.bool = result.booleanValue
        case typeSInt32, typeSInt16, typeSInt64, typeIEEE64BitFloatingPoint, typeIEEE32BitFloatingPoint:
            reply.int = Int(result.int32Value)
        default: break
        }
        return reply
    }
}

/// Scalar (0…1) output volume of one device, via the same "virtual main
/// volume" the menu-bar slider uses.
struct OutputVolume: VolumeControl {
    let device: AudioObjectID
    let uid: String

    /// The default output device, if its volume can be set and it isn't muted.
    static func defaultDevice() -> OutputVolume? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device) == noErr,
              device != 0 else { return nil }

        var volAddr = volumeAddress
        var settable: DarwinBoolean = false
        guard AudioObjectHasProperty(device, &volAddr),
              AudioObjectIsPropertySettable(device, &volAddr, &settable) == noErr,
              settable.boolValue else { return nil }

        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var muted: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(device, &muteAddr, 0, nil, &size, &muted) == noErr, muted != 0 { return nil }

        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let uidString = AudioObjectGetPropertyData(device, &uidAddr, 0, nil, &size, &uid) == noErr
            ? (uid?.takeRetainedValue() as String? ?? "") : ""
        return OutputVolume(device: device, uid: uidString)
    }

    private static var volumeAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
    }

    func get() async -> Float? { current() }
    func set(_ level: Float) async { setNow(level) }

    func current() -> Float? {
        var addr = Self.volumeAddress
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    func setNow(_ level: Float) {
        var addr = Self.volumeAddress
        var value = Float32(min(max(level, 0), 1))
        AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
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
