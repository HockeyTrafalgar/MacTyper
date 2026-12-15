import XCTest
@testable import MacTyper

@MainActor
final class MediaPauserTests: XCTestCase {
    private var playing: Set<pid_t> = []
    private var presses = 0
    private var enabled = true

    private func makePauser() -> MediaPauser {
        let p = MediaPauser()
        p.outputProcesses = { [unowned self] in self.playing }
        p.sendPlayPause = { [unowned self] in self.presses += 1; return true }
        p.isEnabled = { [unowned self] in self.enabled }
        p.verifyDelay = 0.05
        p.resumeDelay = 0.05
        return p
    }

    private func settle(_ s: TimeInterval = 0.15) {
        let e = expectation(description: "settle")
        DispatchQueue.main.asyncAfter(deadline: .now() + s) { e.fulfill() }
        wait(for: [e], timeout: 2)
    }

    func testPausesAndResumesWhenSomethingPlays() {
        playing = [42]
        let p = makePauser()
        p.dictationStarted()
        XCTAssertEqual(presses, 1)
        settle()
        XCTAssertTrue(p.pausedByUs)
        p.dictationEnded()
        XCTAssertEqual(presses, 1, "resume waits for the release tail")
        settle()
        XCTAssertEqual(presses, 2)
        XCTAssertFalse(p.pausedByUs)
    }

    func testDoesNothingWhenSilent() {
        let p = makePauser()
        p.dictationStarted()
        p.dictationEnded()
        settle()
        XCTAssertEqual(presses, 0, "the key would start playback, not pause it")
    }

    func testDoesNothingWhenDisabled() {
        playing = [42]
        enabled = false
        let p = makePauser()
        p.dictationStarted()
        p.dictationEnded()
        settle()
        XCTAssertEqual(presses, 0)
    }

    func testUndoesWhenKeyStartedAnotherPlayer() {
        playing = [7]  // e.g. a call app; the now-playing app is paused
        let p = makePauser()
        p.dictationStarted()
        playing = [7, 99]  // the key started the paused player
        settle()
        XCTAssertEqual(presses, 2, "pressed again to undo")
        XCTAssertFalse(p.pausedByUs)
        p.dictationEnded()
        settle()
        XCTAssertEqual(presses, 2, "nothing to resume")
    }

    func testBackToBackDictationsKeepMediaPaused() {
        playing = [42]
        let p = makePauser()
        p.dictationStarted()
        playing = []  // paused
        p.dictationEnded()
        p.dictationStarted()  // before the resume fires
        settle()
        XCTAssertEqual(presses, 1)
        XCTAssertTrue(p.pausedByUs)
        p.dictationEnded()
        settle()
        XCTAssertEqual(presses, 2)
    }

    func testResumeOnQuit() {
        playing = [42]
        let p = makePauser()
        p.dictationStarted()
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

        let p = MediaPauser()
        p.isEnabled = { true }
        p.dictationStarted()
        wait(1.0)
        XCTAssertEqual(lastState(), "state: paused")
        XCTAssertTrue(p.pausedByUs)
        p.dictationEnded()
        wait(1.0)
        XCTAssertEqual(lastState(), "state: playing")
    }
}
