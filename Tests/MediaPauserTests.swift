import XCTest
@testable import MacTyper

private final class FakeVolume: VolumeControl, @unchecked Sendable {
    let uid: String
    var level: Float
    var lowest: Float
    init(_ level: Float, uid: String = "fake") { self.level = level; lowest = level; self.uid = uid }
    func get() async -> Float? { level }
    func set(_ l: Float) async { setNow(l) }
    func setNow(_ l: Float) { level = l; lowest = min(lowest, l) }
}

private final class FakeMusic: MusicControlling, @unchecked Sendable {
    var current: MusicState = .notRunning
    let vol = FakeVolume(0.8, uid: MusicApp.volumeUID)
    var calls: [String] = []
    /// Music's own volume at each pause/play.
    var levelAtCall: [Float] = []
    var volume: VolumeControl { vol }
    func state() async -> MusicState { current }
    func pause() async -> Bool { record("pause"); current = .notPlaying; return true }
    func play() async -> Bool { record("play"); current = .playing; return true }
    func playNow() { record("playNow"); current = .playing }
    private func record(_ c: String) { calls.append(c); levelAtCall.append(vol.level) }
}

@MainActor
final class MediaPauserTests: XCTestCase {
    private var playing: Set<pid_t> = []
    private var presses = 0
    /// Output volume at the moment of each Play/Pause press.
    private var levelAtPress: [Float] = []
    private var onPress: ((Int) -> Void)?
    private var enabled = true
    private var vol: FakeVolume? = FakeVolume(0.6)
    private let music = FakeMusic()

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "mediaFadeRestoreVolume")
        UserDefaults.standard.removeObject(forKey: "mediaFadeRestoreDeviceUID")
    }

    private func makePauser(fadeIn: TimeInterval = 0.05) -> MediaPauser {
        let p = MediaPauser()
        p.outputProcesses = { [unowned self] in self.playing }
        p.sendPlayPause = { [unowned self] in
            self.presses += 1
            self.levelAtPress.append(self.vol?.level ?? -1)
            self.onPress?(self.presses)
            return true
        }
        p.isEnabled = { [unowned self] in self.enabled }
        p.volume = { [unowned self] in self.vol }
        p.music = music
        p.musicPauseSettle = 0.02
        p.verifyDelay = 0.05
        p.resumeDelay = 0.05
        p.fadeOutDuration = 0.05
        p.fadeInDuration = fadeIn
        p.playStartDelay = 0.01
        return p
    }

    private func settle(_ s: TimeInterval = 0.3) {
        let e = expectation(description: "settle")
        DispatchQueue.main.asyncAfter(deadline: .now() + s) { e.fulfill() }
        wait(for: [e], timeout: s + 2)
    }

    func testFadesOutPausesFadesInResumes() {
        playing = [42]
        let p = makePauser()
        p.dictationStarted()
        XCTAssertEqual(presses, 0, "the key waits for the fade-out")
        settle()
        XCTAssertEqual(presses, 1)
        XCTAssertEqual(levelAtPress, [0], "paused only once silent")
        XCTAssertEqual(vol?.level, 0.6, "volume back for the rest of the Mac while paused")
        XCTAssertTrue(p.pausedByUs)
        XCTAssertNil(UserDefaults.standard.object(forKey: "mediaFadeRestoreVolume"))

        p.dictationEnded()
        XCTAssertEqual(presses, 1, "resume waits for the release tail")
        settle()
        XCTAssertEqual(presses, 2)
        XCTAssertEqual(levelAtPress, [0, 0], "music restarts silent, then fades in")
        XCTAssertEqual(vol?.level, 0.6)
        XCTAssertFalse(p.pausedByUs)
    }

    // MARK: Apple Music route

    func testMusicPlayingIsPausedAndResumedDirectlyWithItsOwnVolume() {
        playing = [42]
        music.current = .playing
        vol = nil  // e.g. an audio interface without software volume
        let p = makePauser()
        p.dictationStarted()
        settle()
        XCTAssertEqual(music.calls, ["pause"])
        XCTAssertEqual(music.levelAtCall, [0], "Music faded out before the pause")
        XCTAssertEqual(music.vol.level, 0.8, "Music's volume restored while paused")
        XCTAssertEqual(presses, 0, "no media key")
        XCTAssertTrue(p.pausedByUs)
        p.dictationEnded()
        settle()
        XCTAssertEqual(music.calls, ["pause", "play"])
        XCTAssertEqual(music.levelAtCall, [0, 0], "restarts silent, then fades in")
        XCTAssertEqual(music.vol.level, 0.8)
        XCTAssertEqual(presses, 0)
        XCTAssertEqual(vol?.lowest ?? 0.6, 0.6, "device volume untouched")
    }

    func testMusicPausedNeverPressesTheKey() {
        // Something else holds output open, Music is paused: the key would
        // most likely start Music — so nothing happens, before or after.
        playing = [7]
        music.current = .notPlaying
        let p = makePauser()
        p.dictationStarted()
        settle()
        p.dictationEnded()
        settle()
        XCTAssertEqual(presses, 0)
        XCTAssertEqual(music.calls, [])
        XCTAssertEqual(music.current, .notPlaying)
        XCTAssertEqual(vol?.lowest, 0.6)
    }

    func testMusicNotAllowedFallsBackToMediaKey() {
        playing = [42]
        music.current = .unavailable
        let p = makePauser()
        p.dictationStarted()
        settle()
        p.dictationEnded()
        settle()
        XCTAssertEqual(presses, 2)
        XCTAssertEqual(music.calls, [])
    }

    func testNewDictationDuringMusicFadeInFadesBackOut() {
        playing = [42]
        music.current = .playing
        let p = makePauser(fadeIn: 1.0)
        p.dictationStarted()
        settle()
        p.dictationEnded()
        settle(0.4)
        let partial = music.vol.level
        XCTAssertGreaterThan(partial, 0)
        XCTAssertLessThan(partial, 0.8)
        p.dictationStarted()
        settle()
        XCTAssertEqual(music.calls, ["pause", "play", "pause"])
        XCTAssertEqual(music.vol.level, 0.8, "restores the user's level, not the partial one")
        XCTAssertTrue(p.pausedByUs)
    }

    func testQuitWhileMusicPausedResumesItAndRestoresVolume() {
        playing = [42]
        music.current = .playing
        let p = makePauser()
        p.dictationStarted()
        settle()
        p.resumeNowIfPaused()
        XCTAssertEqual(music.calls, ["pause", "playNow"])
        XCTAssertEqual(music.vol.level, 0.8)
    }

    // MARK: Media key route

    func testNoFadeWhenVolumeNotControllable() {
        playing = [42]
        vol = nil
        let p = makePauser()
        p.dictationStarted()
        settle()
        p.dictationEnded()
        settle()
        XCTAssertEqual(presses, 2)
    }

    func testDoesNothingWhenSilent() {
        let p = makePauser()
        p.dictationStarted()
        p.dictationEnded()
        settle()
        XCTAssertEqual(presses, 0, "the key would start playback, not pause it")
        XCTAssertEqual(vol?.lowest, 0.6, "volume untouched")
    }

    func testDoesNothingWhenDisabled() {
        playing = [42]
        enabled = false
        let p = makePauser()
        p.dictationStarted()
        p.dictationEnded()
        settle()
        XCTAssertEqual(presses, 0)
        XCTAssertEqual(vol?.lowest, 0.6)
    }

    func testUndoesWhenKeyStartedAnotherPlayer() {
        playing = [7]  // e.g. a call app; the now-playing app is paused
        onPress = { [unowned self] n in if n == 1 { self.playing = [7, 99] } }
        let p = makePauser()
        p.dictationStarted()
        settle()
        XCTAssertEqual(presses, 2, "pressed again to undo")
        XCTAssertEqual(levelAtPress, [0, 0], "undone before the volume comes back")
        XCTAssertEqual(vol?.level, 0.6)
        XCTAssertFalse(p.pausedByUs)
        p.dictationEnded()
        settle()
        XCTAssertEqual(presses, 2, "nothing to resume")
    }

    func testBackToBackDictationsKeepMediaPaused() {
        playing = [42]
        let p = makePauser()
        p.dictationStarted()
        settle()
        p.dictationEnded()
        p.dictationStarted()  // before the resume fires
        settle()
        XCTAssertEqual(presses, 1)
        XCTAssertTrue(p.pausedByUs)
        p.dictationEnded()
        settle()
        XCTAssertEqual(presses, 2)
        XCTAssertEqual(vol?.level, 0.6)
    }

    func testEndDuringFadeOutStillResumes() {
        playing = [42]
        let p = makePauser()
        p.dictationStarted()
        p.dictationEnded()  // a quick tap
        settle(0.5)
        XCTAssertEqual(presses, 2)
        XCTAssertEqual(vol?.level, 0.6)
        XCTAssertFalse(p.pausedByUs)
    }

    func testNewDictationDuringFadeInFadesBackOut() {
        playing = [42]
        let p = makePauser(fadeIn: 1.0)
        p.dictationStarted()
        settle()
        p.dictationEnded()
        settle(0.4)  // resumed, partway through the fade-in
        XCTAssertEqual(presses, 2)
        let partial = vol?.level ?? 0
        XCTAssertGreaterThan(partial, 0)
        XCTAssertLessThan(partial, 0.6)
        p.dictationStarted()
        settle()
        XCTAssertEqual(presses, 3)
        XCTAssertEqual(levelAtPress.last, 0)
        XCTAssertEqual(vol?.level, 0.6, "restores the user's level, not the partial one")
        XCTAssertTrue(p.pausedByUs)
    }

    func testDisabledDuringFadeInRestoresVolume() {
        playing = [42]
        let p = makePauser(fadeIn: 1.0)
        p.dictationStarted()
        settle()
        p.dictationEnded()
        settle(0.4)
        enabled = false
        p.dictationStarted()
        settle(0.05)
        XCTAssertEqual(vol?.level, 0.6, "fade-in cut short, level restored at once")
        settle(1.2)
        XCTAssertEqual(vol?.level, 0.6)
        XCTAssertEqual(presses, 2)
    }

    func testQuitMidFadeRestoresVolumeWithoutPressing() {
        playing = [42]
        let p = makePauser()
        p.fadeOutDuration = 1.0
        p.dictationStarted()
        settle(0.2)
        XCTAssertLessThan(vol?.level ?? 1, 0.6)
        p.resumeNowIfPaused()
        XCTAssertEqual(vol?.level, 0.6)
        XCTAssertEqual(presses, 0, "music was never paused")
        settle(1.2)
        XCTAssertEqual(vol?.level, 0.6)
        XCTAssertEqual(presses, 0)
    }

    func testQuitWhilePausedResumes() {
        playing = [42]
        let p = makePauser()
        p.dictationStarted()
        settle()
        p.resumeNowIfPaused()
        XCTAssertEqual(presses, 2)
        settle()
        XCTAssertEqual(presses, 2)
    }
}

/// Real CoreAudio detection + real Play/Pause key, from the app's own
/// process (the test host). Needs a now-playing player whose state is
/// logged to a file — set MEDIA_E2E_PLAYER_LOG (pass it to xcodebuild as
/// TEST_RUNNER_MEDIA_E2E_PLAYER_LOG). Skipped otherwise.
@MainActor
final class MediaPauserLiveTests: XCTestCase {
    func testPausesAndResumesRealPlayer() throws {
        guard let logPath = ProcessInfo.processInfo.environment["MEDIA_E2E_PLAYER_LOG"] else {
            throw XCTSkip("set MEDIA_E2E_PLAYER_LOG to run")
        }
        func lastState() -> String {
            (try? String(contentsOfFile: logPath, encoding: .utf8))?
                .split(separator: "\n").last.map(String.init) ?? ""
        }
        func wait(_ s: TimeInterval) {
            let e = expectation(description: "wait")
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { e.fulfill() }
            self.wait(for: [e], timeout: s + 2)
        }
        XCTAssertEqual(lastState(), "state: playing")
        XCTAssertFalse(OutputProcesses.current().isEmpty, "player's output must be visible")

        let device = OutputVolume.defaultDevice()
        let original = device?.current()
        var lowest: Float = 1
        let sampler = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
            if let v = device?.current() { lowest = min(lowest, v) }
        }
        defer { sampler.invalidate() }

        let p = MediaPauser()
        p.isEnabled = { true }
        p.dictationStarted()
        wait(1.6)
        XCTAssertEqual(lastState(), "state: paused")
        XCTAssertTrue(p.pausedByUs)
        if let original {
            XCTAssertLessThan(lowest, 0.01, "faded out")
            XCTAssertEqual(device?.current() ?? -1, original, accuracy: 0.001, "volume restored while paused")
        }
        lowest = 1
        p.dictationEnded()
        wait(2.6)
        XCTAssertEqual(lastState(), "state: playing")
        if let original {
            XCTAssertLessThan(lowest, 0.01, "faded in from silence")
            XCTAssertEqual(device?.current() ?? -1, original, accuracy: 0.001, "volume restored after fade-in")
        }
    }
}

/// Live Apple Music check: Music must be open and PLAYING, and MacTyper
/// allowed to control it. Set MEDIA_E2E_MUSIC=1 (TEST_RUNNER_MEDIA_E2E_MUSIC=1).
@MainActor
final class MediaPauserMusicLiveTests: XCTestCase {
    func testPausesFadesAndResumesRealMusic() async throws {
        guard ProcessInfo.processInfo.environment["MEDIA_E2E_MUSIC"] == "1" else {
            throw XCTSkip("set MEDIA_E2E_MUSIC=1 with Music playing to run")
        }
        let music = MusicApp()
        let state = await music.state()
        XCTAssertEqual(state, .playing, "Music must be playing and controllable")
        guard state == .playing else { return }
        let original = await music.volume.get() ?? -1

        var samples: [Float] = []
        let sampler = Task { @MainActor in
            while !Task.isCancelled {
                if let v = await music.volume.get() { samples.append(v) }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        defer { sampler.cancel() }

        let p = MediaPauser()
        p.isEnabled = { true }
        p.dictationStarted()
        try await Task.sleep(for: .seconds(1.5))
        let pausedState = await music.state()
        XCTAssertEqual(pausedState, .notPlaying)
        XCTAssertTrue(p.pausedByUs)
        XCTAssertLessThan(samples.min() ?? 1, 0.05, "faded out")
        let whilePaused = await music.volume.get() ?? -1
        XCTAssertEqual(whilePaused, original, accuracy: 0.011)

        samples = []
        p.dictationEnded()
        try await Task.sleep(for: .seconds(0.9))
        let resumedState = await music.state()
        XCTAssertEqual(resumedState, .playing)
        try await Task.sleep(for: .seconds(1.8))
        XCTAssertLessThan(samples.min() ?? 1, 0.1, "faded in from near silence")
        let after = await music.volume.get() ?? -1
        XCTAssertEqual(after, original, accuracy: 0.011)
    }
}
