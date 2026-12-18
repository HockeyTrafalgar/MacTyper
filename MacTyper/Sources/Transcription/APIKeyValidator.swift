import Foundation

/// ElevenLabs API key check: opens a realtime transcription session with the
/// selected model and waits for `session_started`. This tests exactly what
/// dictation needs — a key restricted to speech-to-text passes, a wrong key
/// or one without STT access fails with the server's own explanation. No
/// audio is sent, so nothing is billed.
enum APIKeyValidator {
    static func validate(_ key: String, model: String) async -> (ok: Bool, message: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "Key is empty") }
        let config = ElevenLabsTranscriptionSession.Config(apiKey: trimmed, model: model, languages: [],
                                                           keywords: [], finishTimeoutS: 1)
        var request = URLRequest(url: ElevenLabsTranscriptionSession.url(for: config))
        request.setValue(trimmed, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 10
        let ws = URLSession(configuration: .default).webSocketTask(with: request)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }
        do {
            let message = try await ws.receive()
            let data: Data
            switch message {
            case .string(let s): data = Data(s.utf8)
            case .data(let d): data = d
            @unknown default: return (false, "Unexpected reply")
            }
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if obj?["message_type"] as? String == "session_started" { return (true, "Key is valid") }
            let detail = (obj?["error"] as? String) ?? (obj?["message_type"] as? String) ?? "unexpected reply"
            return (false, String(detail.prefix(140)))
        } catch {
            if let http = ws.response as? HTTPURLResponse, http.statusCode >= 400 {
                return (false, http.statusCode == 401 || http.statusCode == 403
                        ? "Invalid API key (HTTP \(http.statusCode))" : "HTTP \(http.statusCode)")
            }
            if ws.closeCode != .invalid {
                let detail = ws.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                return (false, String("Rejected: \(detail)".prefix(140)))
            }
            return (false, "Network error: \(error.localizedDescription)")
        }
    }
}
