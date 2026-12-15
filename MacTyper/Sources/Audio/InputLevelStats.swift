import Foundation

/// Per-dictation input level summary for the diagnostics log: speech level,
/// noise floor, peak, and clipped samples of the 24 kHz Int16 wire audio.
/// Measurement only — the transcription model normalizes level itself
/// (quiet and normal-level speech transcribe identically), so the audio is
/// never altered here. Clipping is what actually hurts, and with the input
/// volume forced to maximum this is how it would show up. Pure, unit-tested.
struct InputLevelStats {
    private static let speechOverFloor = 3.0
    private static let minSpeechRMS = 0.002

    private(set) var chunks = 0
    private(set) var speechChunks = 0
    private(set) var speechRMSSum = 0.0
    private(set) var noiseFloor: Double?
    private(set) var peak = 0.0
    private(set) var clipped = 0

    var speechRMS: Double { speechChunks > 0 ? speechRMSSum / Double(speechChunks) : 0 }

    /// Feed one chunk of little-endian Int16 mono PCM.
    mutating func add(_ pcm: Data) {
        let count = pcm.count / 2
        guard count > 0 else { return }
        var sumSq = 0.0
        pcm.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                let v = Double(Int16(littleEndian: s[i])) / 32768.0
                sumSq += v * v
                let a = abs(v)
                if a > peak { peak = a }
                if a >= 0.999 { clipped += 1 }
            }
        }
        let rms = (sumSq / Double(count)).squareRoot()
        chunks += 1
        // Exact digital silence (a device warming up) isn't a room.
        guard rms > 0 else { return }
        // Noise floor: follows quiet chunks down at once, creeps up ~1 %
        // per chunk so continuous speech can't drag it upward.
        let floor = noiseFloor.map { rms < $0 ? rms : $0 * 1.01 } ?? rms
        noiseFloor = floor
        if rms >= Self.minSpeechRMS, rms >= floor * Self.speechOverFloor {
            speechChunks += 1
            speechRMSSum += rms
        }
    }

    static func dBFS(_ x: Double) -> Double { x > 0 ? 20 * log10(x) : -120 }

    var summary: String {
        let f = { (x: Double) in String(format: "%.1f", Self.dBFS(x)) }
        return "speech \(f(speechRMS)) dBFS (\(speechChunks)/\(chunks) chunks), floor \(f(noiseFloor ?? 0)) dBFS, peak \(f(peak)) dBFS, clipped \(clipped)"
    }
}
