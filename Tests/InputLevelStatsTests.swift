import XCTest
@testable import MacTyper

final class InputLevelStatsTests: XCTestCase {
    /// 100 ms of 16 kHz Int16 sine at `amplitude` (0..1), like one wire chunk.
    private func chunk(_ amplitude: Double) -> Data {
        var samples = (0..<1600).map { i in
            Int16(clamping: Int((amplitude * 32767 * sin(2 * .pi * 300 * Double(i) / 16000)).rounded())).littleEndian
        }
        return Data(bytes: &samples, count: samples.count * 2)
    }

    func testSpeechAndFloorSeparated() {
        var s = InputLevelStats()
        for _ in 0..<5 { s.add(chunk(0.001)) }
        for _ in 0..<20 { s.add(chunk(0.2)) }
        XCTAssertEqual(s.chunks, 25)
        XCTAssertEqual(s.speechChunks, 20)
        XCTAssertEqual(InputLevelStats.dBFS(s.speechRMS), 20 * log10(0.2 / 2.squareRoot()), accuracy: 0.2)
        XCTAssertLessThan(InputLevelStats.dBFS(s.noiseFloor ?? 1), -55)
        XCTAssertEqual(s.clipped, 0)
    }

    func testClippingCounted() {
        var s = InputLevelStats()
        s.add(chunk(1.2))  // overdriven → clamped samples
        XCTAssertGreaterThan(s.clipped, 0)
        XCTAssertEqual(InputLevelStats.dBFS(s.peak), 0, accuracy: 0.1)
    }

    func testSilenceIsNotSpeech() {
        var s = InputLevelStats()
        for _ in 0..<50 { s.add(chunk(0.0005)) }
        XCTAssertEqual(s.speechChunks, 0)
    }
}

extension InputLevelStatsTests {
    func testDigitalSilenceIgnoredForFloor() {
        var s = InputLevelStats()
        s.add(Data(count: 3200))
        for _ in 0..<5 { s.add(chunk(0.001)) }
        XCTAssertEqual(InputLevelStats.dBFS(s.noiseFloor ?? 0), 20 * log10(0.001 / 2.squareRoot()), accuracy: 0.5)
    }
}
