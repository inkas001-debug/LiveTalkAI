import Foundation

/// 본 앱 ↔ Morago 키보드가 같이 쓰는 설정 (App Group).
/// App Group이 안 되는 서명(무료 Apple ID 등)이면 키보드는 기본값(영어 · 애플 AI)으로 동작.
enum SharedStore {
    static let group = "group.com.inkas001.livetalkai"
    static var d: UserDefaults? { UserDefaults(suiteName: group) }
    static var available: Bool {
        guard let d = d else { return false }
        d.set(true, forKey: "ping"); return d.bool(forKey: "ping")
    }

    static var theirLangID: String { get { d?.string(forKey: "theirLang") ?? "en" } set { d?.set(newValue, forKey: "theirLang") } }
    static var myLangID: String { get { d?.string(forKey: "myLang") ?? "ko" } set { d?.set(newValue, forKey: "myLang") } }
    /// apple / gemini / openai / claude / deepseek
    static var engine: String { get { d?.string(forKey: "engine") ?? "apple" } set { d?.set(newValue, forKey: "engine") } }
    static var model: String { get { d?.string(forKey: "model") ?? "" } set { d?.set(newValue, forKey: "model") } }
    /// friend / polite / work
    static var tone: String { get { d?.string(forKey: "tone") ?? "friend" } set { d?.set(newValue, forKey: "tone") } }
    static func key(_ engine: String) -> String { d?.string(forKey: "key.\(engine)") ?? "" }
    static func setKey(_ v: String, for engine: String) { d?.set(v, forKey: "key.\(engine)") }
}
