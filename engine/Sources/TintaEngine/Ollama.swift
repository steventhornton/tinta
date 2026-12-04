import Foundation

/// Ollama on this Mac. Tinta connects only to the loopback address, so the transcript does not leave the Mac.
enum Ollama {
    /// The default address of Ollama. A loopback IP address, not "localhost", so App Transport Security allows plain HTTP.
    static let base = URL(string: "http://127.0.0.1:11434")!

    static let notRunning = "Ollama is not running on this Mac. Open Ollama, and then try again."

    /// The models that Ollama has, sorted by name. `nil` when Ollama does not answer.
    static func models() async -> [String]? {
        guard let value = try? await request("api/tags", body: nil, timeout: 3) else { return nil }
        let models = value["models"] as? [[String: Any]] ?? []
        return models.compactMap { $0["name"] as? String }.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    static func status(model: String) async -> [String: Any] {
        guard let models = await models() else { return ["available": false, "reason": notRunning] }
        if model.isEmpty {
            return ["available": false, "reason": "Select an Ollama model in Settings, Summaries."]
        }
        guard models.contains(model) else {
            return ["available": false, "reason": "Ollama does not have the model \(model). Select another model in Settings, Summaries."]
        }
        return ["available": true, "model": "\(model) (Ollama)"]
    }

    /// The context length of a model, in tokens. `nil` when Ollama does not say.
    static func contextLength(model: String) async -> Int? {
        guard let value = try? await request("api/show", body: ["model": model], timeout: 10),
            let info = value["model_info"] as? [String: Any]
        else { return nil }
        return info.first { $0.key.hasSuffix(".context_length") }.flatMap { ($0.value as? NSNumber)?.intValue }
    }

    /// Sends a chat request and returns the text of the answer. `format` is a JSON schema for the answer.
    static func chat(model: String, system: String, prompt: String, format: [String: Any]?, contextTokens: Int) async throws -> String {
        var body: [String: Any] = [
            "model": model,
            "stream": false,
            // A model that thinks first takes much longer, and a summary does not need it. Other models ignore it.
            "think": false,
            "messages": [["role": "system", "content": system], ["role": "user", "content": prompt]],
            "options": ["temperature": 0.2, "num_ctx": contextTokens],
        ]
        if let format { body["format"] = format }
        // A large model can take minutes to load and to read a long transcript.
        let value = try await request("api/chat", body: body, timeout: 15 * 60)
        guard let message = value["message"] as? [String: Any], let content = message["content"] as? String else {
            throw EngineError("Ollama returned an answer without text.")
        }
        return content
    }

    private static func request(_ path: String, body: [String: Any]?, timeout: TimeInterval) async throws -> [String: Any] {
        var request = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: timeout)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw EngineError("Ollama did not answer in time. Try again, or select a smaller model.")
        } catch let error as URLError {
            if [.cannotConnectToHost, .cannotFindHost, .networkConnectionLost].contains(error.code) {
                throw EngineError(notRunning)
            }
            throw EngineError("Tinta cannot connect to Ollama: \(error.localizedDescription)")
        }
        let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if let error = value?["error"] as? String {
            throw EngineError("Ollama: \(error)")
        }
        guard status == 200, let value else {
            throw EngineError("Ollama answered with HTTP status \(status).")
        }
        return value
    }
}

/// A model that Ollama serves. Its context is much larger than that of the Apple on-device model,
/// so most meetings fit in one request.
struct OllamaModel: SummaryModel {
    let name: String
    /// The context of each request, in tokens. A larger context needs more memory.
    let contextTokens: Int

    /// The largest context that Tinta asks for. 32,768 tokens hold about an hour and a half of speech.
    static let maxContextTokens = 32_768
    /// The tokens that stay free for the instructions and the answer.
    static let reservedTokens = 4_096

    /// About 3 characters make one token in the languages that Tinta transcribes, so 2 characters for each token leave a margin.
    var partCharacters: Int { (contextTokens - Self.reservedTokens - Summarizer.userNotesCharacters / 2) * 2 }
    var finalCharacters: Int { partCharacters }

    static func load(name: String) async -> OllamaModel {
        let length = await Ollama.contextLength(model: name) ?? maxContextTokens
        return OllamaModel(name: name, contextTokens: max(8_192, min(length, maxContextTokens)))
    }

    func notes(instructions: String, prompt: String) async throws -> String {
        try await Ollama.chat(model: name, system: instructions, prompt: prompt, format: nil, contextTokens: contextTokens)
    }

    func summary(instructions: String, prompt: String) async throws -> SummaryParts {
        let text = try await Ollama.chat(
            model: name, system: instructions, prompt: prompt + SummaryParts.jsonInstructions, format: SummaryParts.jsonSchema,
            contextTokens: contextTokens)
        return try SummaryParts(jsonText: text)
    }
}
