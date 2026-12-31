import Foundation

/// 소리를 직접 들을 수 있는 엔진 고르기 + 받아쓰기 (Gemini · OpenAI · DeepSeek)
/// Claude는 소리를 받지 않으므로, Claude를 고른 경우 키가 있는 다른 엔진으로 들음
enum AudioTranscriber {
    static let audioEngines: [Engine] = [.gemini, .openai, .deepseek]

    /// 설정 엔진이 소리를 들을 수 있으면 그것, 아니면 키가 있는 순서대로 (없으면 nil → 애플)
    static var engine: Engine? {
        let s = AppSettings.shared
        if s.aiRefine, audioEngines.contains(s.refineEngine), KeychainStore.hasKey(s.refineEngine) { return s.refineEngine }
        if audioEngines.contains(s.refineEngine), KeychainStore.hasKey(s.refineEngine) { return s.refineEngine }
        return audioEngines.first { KeychainStore.hasKey($0) }
    }

    static var engineName: String { engine?.shortTitle ?? "애플" }

    /// OpenAI / DeepSeek: 16 kHz WAV → 받아쓴 글
    static func transcribe(_ wav: Data, with e: Engine) async throws -> String {
        guard let key = KeychainStore.get(e.keychainKey)?.trimmed, !key.isEmpty else { return "" }
        switch e {
        case .deepseek:
            return try await multipart("https://api.deepseek.com/v1/tools/asr", key: key, wav: wav, fields: [:])
        case .openai:
            if let t = try? await multipart("https://api.openai.com/v1/audio/transcriptions", key: key, wav: wav,
                                            fields: ["model": "gpt-4o-mini-transcribe"]), !t.isEmpty { return t }
            return try await multipart("https://api.openai.com/v1/audio/transcriptions", key: key, wav: wav,
                                       fields: ["model": "whisper-1"])
        default:
            return ""
        }
    }

    private static func multipart(_ url: String, key: String, wav: Data, fields: [String: String]) async throws -> String {
        let boundary = "morago-\(UUID().uuidString)"
        var body = Data()
        func add(_ s: String) { body.append(s.data(using: .utf8)!) }
        for (k, v) in fields {
            add("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n")
        }
        add("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
        body.append(wav)
        add("\r\n--\(boundary)--\r\n")
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(code) else {
            let m = ((json["error"] as? [String: Any])?["message"] as? String) ?? (json["message"] as? String) ?? ""
            throw AIError.http(code, m)
        }
        return ((json["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
