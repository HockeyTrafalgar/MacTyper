import Foundation

/// Cheap OpenAI API key check: fetches the selected transcription model's
/// metadata over REST. A wrong key (or a key without access to the model)
/// fails fast with the server's own explanation.
enum APIKeyValidator {
    static func validate(_ key: String, model: String) async -> (ok: Bool, message: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, "Key is empty") }
        let encoded = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/models/\(encoded)")!)
        request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 { return (true, "Key is valid") }
            // Error payload: {"error": {"message": "...", ...}}
            var detail = "HTTP \(status)"
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? [String: Any],
               let msg = err["message"] as? String {
                detail = String(msg.prefix(140))
            }
            return (false, detail)
        } catch {
            return (false, "Network error: \(error.localizedDescription)")
        }
    }
}
