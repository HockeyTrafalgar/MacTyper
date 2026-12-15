import XCTest
import SwiftUI
@testable import MacTyper

@MainActor
final class DictationHistoryTests: XCTestCase {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("mactyper-history-\(UUID().uuidString)")
            .appendingPathComponent("history.json")
    }

    func testRecordsNewestFirstAndSkipsBlank() {
        let h = DictationHistory.forTesting(fileURL: tempURL())
        h.record("first")
        h.record("   ")
        h.record("second ")
        XCTAssertEqual(h.entries.map(\.text), ["second", "first"])
    }

    func testCapsAtLimit() {
        let h = DictationHistory.forTesting(fileURL: tempURL())
        for i in 0..<(DictationHistory.limit + 20) { h.record("item \(i)") }
        XCTAssertEqual(h.entries.count, DictationHistory.limit)
        XCTAssertEqual(h.entries.first?.text, "item \(DictationHistory.limit + 19)")
    }

    func testPersistsAcrossInstances() {
        let url = tempURL()
        let a = DictationHistory.forTesting(fileURL: url)
        a.record("hello")
        a.record("world")
        let b = DictationHistory.forTesting(fileURL: url)
        XCTAssertEqual(b.entries.map(\.text), ["world", "hello"])
        b.remove(b.entries[0])
        XCTAssertEqual(DictationHistory.forTesting(fileURL: url).entries.map(\.text), ["hello"])
        b.clear()
        XCTAssertTrue(DictationHistory.forTesting(fileURL: url).entries.isEmpty)
    }
}

/// Renders the History window contents to a PNG for layout inspection.
final class HistoryRenderTests: XCTestCase {
    @MainActor
    func testRenderHistoryToPNG() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactyper-history-render-\(UUID().uuidString)/history.json")
        let history = DictationHistory.forTesting(fileURL: url)
        history.record("Quick reminder: standup moved to 10:30.")
        history.record("Add a dictation history item to the dropdown menu of the app so I can recover text that did not get pasted into the right place. This one is intentionally long to exercise the show more control and see how wrapping behaves in the row layout.")
        history.record("Please send the updated invoice to the client before Friday and cc the finance team.")

        let host = NSHostingView(rootView: HistoryView(history: history))
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 420)
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            return XCTFail("no bitmap rep")
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            return XCTFail("no png")
        }
        let out = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mactyper-history.png")
        try png.write(to: out)
        print("HISTORY_PNG: \(out.path)")
    }
}
