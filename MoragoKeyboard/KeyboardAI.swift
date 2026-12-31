import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// 키보드에서 쓰는 AI: 설정에서 고른 AI 키가 있으면 그 AI, 없으면 아이폰의 애플 AI(기기 안, 무료)
enum KeyboardAI {
    struct Option { let text: String; let style: String; let meaning: String }

    enum Fail: LocalizedError {
        case msg(String)
        var errorDescription: String? { if case .msg(let m) = self { return m }; return nil }
    }

    static var engineName: String {
        let e = SharedStore.engine
        if e != "apple" && !SharedStore.key(e).isEmpty { return ["gemini": "Gemini", "openai": "ChatGPT", "claude": "Claude", "deepseek": "DeepSeek"][e] ?? e }
        return "애플 AI"
    }

    /// 키보드에서 고를 수 있는 엔진 (키가 있는 것 + 애플 AI)
    static var choices: [(id: String, name: String)] {
        var out: [(String, String)] = []
        for (e, n) in [("deepseek", "DeepSeek"), ("gemini", "Gemini"), ("openai", "ChatGPT"), ("claude", "Claude")] where !SharedStore.key(e).isEmpty {
            out.append((e, n))
        }
        if appleAvailable { out.append(("apple", "애플 AI")) }
        return out
    }

    static func toneText() -> String {
        switch SharedStore.tone { case "polite": return "polite"; case "work": return "professional"; default: return "casual and friendly" }
    }

    /// 한국어(또는 아무 말) → 현지 사람이 채팅에서 쓰는 말 3가지
    static func localOptions(_ korean: String, target: KLang, mine: KLang) async throws -> [Option] {
        let system = "You help a \(mine.english) speaker chat in \(target.english). Rewrite the message the way local people really text in \(target.english)-speaking countries today: everyday chat wording, natural endings, emoji only if locals would use them. Tone: \(toneText()). Never add meaning."
        let prompt = "Message: \(korean)\n\nGive exactly 3 different versions in \(target.english), most natural first. Reply with exactly 3 lines and nothing else. Each line: the message itself, then |||, then a short style label in \(mine.english), then |||, then its meaning in \(mine.english). No tags, no numbering, no quotes."
        let out = try await ask(system: system, prompt: prompt)
        return parse(out)
    }

    /// 상대 메시지 → 내 말 번역 + 답장 3가지 (상대 언어)
    static func incoming(_ text: String, target: KLang, mine: KLang) async throws -> (String, [Option]) {
        let system = "You help a \(mine.english) speaker understand and answer chat messages in \(target.english). Tone of replies: \(toneText())."
        let prompt = "Message received: \(text)\n\nLine 1: TRANSLATION ||| (natural \(mine.english) translation)\nThen exactly 3 lines of short natural replies written in \(target.english) the way locals text. Each line: the reply itself, then |||, then a short style label in \(mine.english), then |||, then its meaning in \(mine.english). No tags, no numbering, no quotes.\nReply with these 4 lines only."
        let out = try await ask(system: system, prompt: prompt)
        var tr = ""
        var rest: [String] = []
        for l in out.split(separator: "\n").map({ String($0).trimmingCharacters(in: .whitespaces) }) where !l.isEmpty {
            if l.uppercased().hasPrefix("TRANSLATION") { tr = l.components(separatedBy: "|||").dropFirst().joined().trimmingCharacters(in: .whitespaces) }
            else { rest.append(l) }
        }
        return (tr, parse(rest.joined(separator: "\n")))
    }

    /// AI가 형식 안내 글자(<reply>, <text>, "Reply:" 등)를 그대로 붙여 보내는 경우가 있어 떼어 냄
    private static func clean(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<2 {
            t = t.replacingOccurrences(of: #"^\s*<\s*/?\s*(reply|text|translation|style|label|back-?translation|답장|번역)[^>]*>\s*"#,
                                       with: "", options: [.regularExpression, .caseInsensitive])
            t = t.replacingOccurrences(of: #"\s*<\s*/\s*(reply|text)\s*>\s*$"#, with: "", options: [.regularExpression, .caseInsensitive])
            t = t.replacingOccurrences(of: #"^\s*(reply|text|option|답장)\s*\d*\s*[:：]\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
        }
        if t.hasPrefix("<") && t.hasSuffix(">") { t = String(t.dropFirst().dropLast()) }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”' ").union(.whitespacesAndNewlines))
    }

    private static func parse(_ out: String) -> [Option] {
        out.split(separator: "\n").compactMap { line -> Option? in
            var l = String(line).trimmingCharacters(in: .whitespaces)
            l = l.replacingOccurrences(of: #"^(\d+[\.\)]|[-*•])\s*"#, with: "", options: .regularExpression)
            let p = l.components(separatedBy: "|||").map { clean($0) }
            guard let t = p.first, !t.isEmpty else { return nil }
            return Option(text: t, style: p.count > 1 ? p[1] : "", meaning: p.count > 2 ? p[2] : "")
        }.prefix(3).map { $0 }
    }

    static func ask(system: String, prompt: String) async throws -> String {
        let e = SharedStore.engine
        let key = SharedStore.key(e)
        if e != "apple" && !key.isEmpty {
            do { return try await remote(e, key: key, system: system, prompt: prompt) }
            catch { if !appleAvailable { throw error } }   // 실패하면 애플 AI로
        }
        return try await apple(system: system, prompt: prompt)
    }

    static var appleAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) { if case .available = SystemLanguageModel.default.availability { return true } }
        #endif
        return false
    }

    private static func apple(system: String, prompt: String) async throws -> String {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability else {
                throw Fail.msg("애플 AI(Apple Intelligence)를 쓸 수 없어요. 아이폰 설정에서 Apple Intelligence를 켜거나, Morago 앱 설정에서 AI 키를 넣어 주세요")
            }
            let s = LanguageModelSession(instructions: system)
            return try await s.respond(to: prompt).content
        }
        #endif
        throw Fail.msg("애플 AI는 iOS 26 이상에서 됩니다. Morago 앱 설정에서 AI 키를 넣어 주세요")
    }

    private static func remote(_ e: String, key: String, system: String, prompt: String) async throws -> String {
        let model = SharedStore.model(for: e)
        var req: URLRequest
        var body: [String: Any]
        switch e {
        case "gemini":
            let m = model.isEmpty ? "gemini-3.5-flash-lite" : model
            req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(m):generateContent")!)
            req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            body = ["systemInstruction": ["parts": [["text": system]]], "contents": [["role": "user", "parts": [["text": prompt]]]]]
        case "claude":
            req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
            req.setValue(key, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = ["model": model.isEmpty ? "claude-haiku-5-5" : model, "max_tokens": 800, "system": system, "messages": [["role": "user", "content": prompt]]]
        default:
            let url = e == "deepseek" ? "https://api.deepseek.com/chat/completions" : "https://api.openai.com/v1/chat/completions"
            req = URLRequest(url: URL(string: url)!)
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            body = ["model": model.isEmpty ? (e == "deepseek" ? "deepseek-flash" : "gpt-5-mini") : model,
                    "messages": [["role": "system", "content": system], ["role": "user", "content": prompt]]]
        }
        req.httpMethod = "POST"; req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(code) else {
            let m = ((json["error"] as? [String: Any])?["message"] as? String) ?? ""
            throw Fail.msg("AI 오류 \(code) \(m.prefix(80))")
        }
        switch e {
        case "gemini":
            let parts = (((json["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]]) ?? []
            return parts.compactMap { $0["text"] as? String }.joined()
        case "claude":
            return ((json["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined()
        default:
            return (((json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String) ?? ""
        }
    }
}

/// 키보드용 언어 목록 (본 앱의 목록과 같은 id)
struct KLang: Identifiable, Hashable {
    let id: String; let name: String; let english: String
    static let all: [KLang] = [
        KLang(id: "en", name: "영어", english: "English"), KLang(id: "ja", name: "일본어", english: "Japanese"),
        KLang(id: "zh", name: "중국어(간체)", english: "Simplified Chinese"), KLang(id: "zh-Hant", name: "중국어(번체)", english: "Traditional Chinese"),
        KLang(id: "es", name: "스페인어", english: "Spanish"), KLang(id: "fr", name: "프랑스어", english: "French"),
        KLang(id: "de", name: "독일어", english: "German"), KLang(id: "it", name: "이탈리아어", english: "Italian"),
        KLang(id: "pt", name: "포르투갈어", english: "Brazilian Portuguese"), KLang(id: "ru", name: "러시아어", english: "Russian"),
        KLang(id: "vi", name: "베트남어", english: "Vietnamese"), KLang(id: "th", name: "태국어", english: "Thai"),
        KLang(id: "id", name: "인도네시아어", english: "Indonesian"), KLang(id: "ar", name: "아랍어", english: "Arabic"),
        KLang(id: "ko", name: "한국어", english: "Korean"),
    ]
    static func find(_ id: String) -> KLang { all.first { $0.id == id } ?? all[0] }
}
