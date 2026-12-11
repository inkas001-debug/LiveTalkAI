import Foundation

struct AITurn {
    var role: String      // "user" 또는 "assistant"
    var text: String
    var images: [Data]    // JPEG
}

enum AIError: LocalizedError {
    case missingKey(String)
    case http(Int, String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .missingKey(let name): return "\(name) API 키가 없습니다. 설정 탭에서 입력하세요."
        case .http(let code, let msg): return "API 오류 (\(code)): \(msg)"
        case .badResponse: return "AI 응답을 해석할 수 없습니다."
        }
    }
}

/// OpenAI · Gemini · Claude · DeepSeek 공통 호출
enum AIClient {

    static func complete(engine: Engine, model: String, system: String, turns: [AITurn], maxTokens: Int = 2048) async throws -> String {
        guard let key = KeychainStore.get(engine.keychainKey)?.trimmed, !key.isEmpty else {
            throw AIError.missingKey(engine.shortTitle)
        }
        switch engine {
        case .openai:
            return try await openAICompatible(endpoint: "https://api.openai.com/v1/chat/completions",
                                              key: key, model: model, system: system, turns: turns)
        case .deepseek:
            return try await openAICompatible(endpoint: "https://api.deepseek.com/chat/completions",
                                              key: key, model: model, system: system, turns: turns)
        case .gemini:
            return try await gemini(key: key, model: model, system: system, turns: turns)
        case .claude:
            return try await claude(key: key, model: model, system: system, turns: turns, maxTokens: maxTokens)
        case .apple:
            throw AIError.badResponse
        }
    }

    // MARK: OpenAI / DeepSeek (Chat Completions 형식)

    private static func openAICompatible(endpoint: String, key: String, model: String, system: String, turns: [AITurn]) async throws -> String {
        var messages: [[String: Any]] = [["role": "system", "content": system]]
        for t in turns {
            if t.images.isEmpty {
                guard !t.text.isEmpty else { continue }
                messages.append(["role": t.role, "content": t.text])
            } else {
                var parts: [[String: Any]] = []
                if !t.text.isEmpty { parts.append(["type": "text", "text": t.text]) }
                for img in t.images {
                    parts.append([
                        "type": "image_url",
                        "image_url": ["url": "data:image/jpeg;base64,\(img.base64EncodedString())"],
                    ])
                }
                messages.append(["role": t.role, "content": parts])
            }
        }
        let body: [String: Any] = ["model": model, "messages": messages]
        let json = try await post(endpoint, headers: ["Authorization": "Bearer \(key)"], body: body)
        guard let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else { throw AIError.badResponse }
        return content
    }

    // MARK: Gemini

    private static func gemini(key: String, model: String, system: String, turns: [AITurn]) async throws -> String {
        var contents: [[String: Any]] = []
        for t in turns {
            var parts: [[String: Any]] = []
            for img in t.images {
                parts.append(["inline_data": ["mime_type": "image/jpeg", "data": img.base64EncodedString()]])
            }
            if !t.text.isEmpty { parts.append(["text": t.text]) }
            guard !parts.isEmpty else { continue }
            contents.append(["role": t.role == "assistant" ? "model" : "user", "parts": parts])
        }
        let body: [String: Any] = [
            "contents": contents,
            "systemInstruction": ["parts": [["text": system]]],
        ]
        let name = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        let url = "https://generativelanguage.googleapis.com/v1beta/models/\(name):generateContent"
        let json = try await post(url, headers: ["x-goog-api-key": key], body: body)
        guard let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else { throw AIError.badResponse }
        let text = parts.compactMap { part -> String? in
            if (part["thought"] as? Bool) == true { return nil }
            return part["text"] as? String
        }.joined()
        guard !text.isEmpty else { throw AIError.badResponse }
        return text
    }

    // MARK: Claude

    private static func claude(key: String, model: String, system: String, turns: [AITurn], maxTokens: Int) async throws -> String {
        var messages: [[String: Any]] = []
        for t in turns {
            var parts: [[String: Any]] = []
            for img in t.images {
                parts.append([
                    "type": "image",
                    "source": ["type": "base64", "media_type": "image/jpeg", "data": img.base64EncodedString()],
                ])
            }
            if !t.text.isEmpty { parts.append(["type": "text", "text": t.text]) }
            guard !parts.isEmpty else { continue }
            messages.append(["role": t.role, "content": parts])
        }
        let body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "system": system,
            "messages": messages,
        ]
        let json = try await post("https://api.anthropic.com/v1/messages",
                                  headers: ["x-api-key": key, "anthropic-version": "2023-06-01"],
                                  body: body)
        guard let content = json["content"] as? [[String: Any]] else { throw AIError.badResponse }
        let text = content.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }.joined()
        guard !text.isEmpty else { throw AIError.badResponse }
        return text
    }

    // MARK: HTTP

    private static func post(_ urlString: String, headers: [String: String], body: [String: Any]) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else { throw AIError.badResponse }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 90
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(code) else {
            var msg = String(data: data, encoding: .utf8) ?? ""
            if let err = json?["error"] as? [String: Any], let m = err["message"] as? String { msg = m }
            throw AIError.http(code, String(msg.prefix(300)))
        }
        guard let json else { throw AIError.badResponse }
        return json
    }
}
