import Foundation

/// 본 앱 ↔ Morago 키보드가 같이 쓰는 설정.
/// 1) App Group (유료 계정 등 되는 경우)  2) 안 되면 '키보드에 설정 보내기'(클립보드)로 받은 값을 키보드 안에 저장
enum SharedStore {
    static let group = "group.com.inkas001.livetalkai"
    static var d: UserDefaults? { UserDefaults(suiteName: group) }
    private static let local = UserDefaults.standard
    static var available: Bool {
        guard let d = d else { return false }
        d.set(true, forKey: "ping"); return d.bool(forKey: "ping")
    }

    private static func get(_ k: String) -> String? {
        if let v = local.string(forKey: "kb.\(k)"), !v.isEmpty { return v }   // 키보드가 받아 둔 값
        return d?.string(forKey: k)
    }
    private static func put(_ v: String, _ k: String) { d?.set(v, forKey: k) }

    static var theirLangID: String { get { get("theirLang") ?? "en" } set { put(newValue, "theirLang") } }
    static var myLangID: String { get { get("myLang") ?? "ko" } set { put(newValue, "myLang") } }
    /// apple / gemini / openai / claude / deepseek
    static var engine: String { get { get("engine") ?? "apple" } set { put(newValue, "engine") } }
    static var model: String { get { get("model") ?? "" } set { put(newValue, "model") } }
    /// 앱에서 받은 모델은 그 엔진에서만 씀 (키보드에서 다른 엔진을 고르면 기본 모델)
    static func model(for e: String) -> String {
        let me = get("modelEngine") ?? get("engine") ?? ""
        return me == e ? model : ""
    }
    /// 키보드에서 엔진을 직접 고름
    static func pickEngine(_ e: String) { local.set(e, forKey: "kb.engine") }
    /// friend / polite / work
    static var tone: String { get { get("tone") ?? "friend" } set { put(newValue, "tone"); local.set(newValue, forKey: "kb.tone") } }
    static func key(_ engine: String) -> String { get("key.\(engine)") ?? "" }
    static func setKey(_ v: String, for engine: String) { put(v, "key.\(engine)") }

    // MARK: 클립보드로 설정 넘기기 (App Group이 안 될 때)
    static let prefix = "MORAGO-KB:"

    /// 본 앱: 지금 설정을 글 하나로
    static func exportString() -> String {
        var j: [String: String] = ["theirLang": theirLangID, "myLang": myLangID, "engine": engine, "model": model, "modelEngine": engine, "tone": tone]
        for e in ["gemini", "openai", "claude", "deepseek"] { j["key.\(e)"] = key(e) }
        let data = (try? JSONSerialization.data(withJSONObject: j)) ?? Data()
        return prefix + data.base64EncodedString()
    }

    /// 키보드: 받은 글이면 키보드 안에 저장하고 true
    @discardableResult
    static func importString(_ s: String) -> Bool {
        guard s.hasPrefix(prefix), let data = Data(base64Encoded: String(s.dropFirst(prefix.count))),
              let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] else { return false }
        for (k, v) in j { local.set(v, forKey: "kb.\(k)") }
        return true
    }
    static var imported: Bool { local.string(forKey: "kb.engine") != nil }
}
