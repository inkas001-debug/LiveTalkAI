import Foundation

// MARK: - 언어

struct Lang: Identifiable, Hashable {
    let id: String
    let name: String          // 화면 표시 이름
    let englishName: String   // AI 프롬프트용
    let speechLocale: String  // 음성인식
    let translationCode: String // 애플 번역
    let ttsCode: String       // 음성 출력

    /// 기본 목록 + 앱 실행 시 애플 번역이 지원하는 언어를 자동으로 추가 (LanguageCatalog)
    static var all: [Lang] = base

    static let base: [Lang] = [
        Lang(id: "ko", name: "한국어", englishName: "Korean", speechLocale: "ko-KR", translationCode: "ko", ttsCode: "ko-KR"),
        Lang(id: "en", name: "영어", englishName: "English", speechLocale: "en-US", translationCode: "en", ttsCode: "en-US"),
        Lang(id: "ja", name: "일본어", englishName: "Japanese", speechLocale: "ja-JP", translationCode: "ja", ttsCode: "ja-JP"),
        Lang(id: "zh", name: "중국어(간체)", englishName: "Simplified Chinese", speechLocale: "zh-CN", translationCode: "zh-Hans", ttsCode: "zh-CN"),
        Lang(id: "es", name: "스페인어", englishName: "Spanish", speechLocale: "es-ES", translationCode: "es", ttsCode: "es-ES"),
        Lang(id: "fr", name: "프랑스어", englishName: "French", speechLocale: "fr-FR", translationCode: "fr", ttsCode: "fr-FR"),
        Lang(id: "de", name: "독일어", englishName: "German", speechLocale: "de-DE", translationCode: "de", ttsCode: "de-DE"),
        Lang(id: "it", name: "이탈리아어", englishName: "Italian", speechLocale: "it-IT", translationCode: "it", ttsCode: "it-IT"),
        Lang(id: "pt", name: "포르투갈어(브라질)", englishName: "Brazilian Portuguese", speechLocale: "pt-BR", translationCode: "pt-BR", ttsCode: "pt-BR"),
        Lang(id: "ru", name: "러시아어", englishName: "Russian", speechLocale: "ru-RU", translationCode: "ru", ttsCode: "ru-RU"),
        Lang(id: "vi", name: "베트남어", englishName: "Vietnamese", speechLocale: "vi-VN", translationCode: "vi", ttsCode: "vi-VN"),
        Lang(id: "th", name: "태국어", englishName: "Thai", speechLocale: "th-TH", translationCode: "th", ttsCode: "th-TH"),
        Lang(id: "id", name: "인도네시아어", englishName: "Indonesian", speechLocale: "id-ID", translationCode: "id", ttsCode: "id-ID"),
        Lang(id: "ar", name: "아랍어", englishName: "Arabic", speechLocale: "ar-SA", translationCode: "ar", ttsCode: "ar-SA"),
        Lang(id: "zh-Hant", name: "중국어(번체)", englishName: "Traditional Chinese", speechLocale: "zh-TW", translationCode: "zh-Hant", ttsCode: "zh-TW"),
        Lang(id: "en-GB", name: "영어(영국)", englishName: "British English", speechLocale: "en-GB", translationCode: "en-GB", ttsCode: "en-GB"),
        Lang(id: "nl", name: "네덜란드어", englishName: "Dutch", speechLocale: "nl-NL", translationCode: "nl", ttsCode: "nl-NL"),
        Lang(id: "hi", name: "힌디어", englishName: "Hindi", speechLocale: "hi-IN", translationCode: "hi", ttsCode: "hi-IN"),
        Lang(id: "pl", name: "폴란드어", englishName: "Polish", speechLocale: "pl-PL", translationCode: "pl", ttsCode: "pl-PL"),
        Lang(id: "tr", name: "터키어", englishName: "Turkish", speechLocale: "tr-TR", translationCode: "tr", ttsCode: "tr-TR"),
        Lang(id: "uk", name: "우크라이나어", englishName: "Ukrainian", speechLocale: "uk-UA", translationCode: "uk", ttsCode: "uk-UA"),
    ]

    static func find(_ id: String) -> Lang {
        all.first { $0.id == id } ?? all[0]
    }
}

// MARK: - 번역 / AI 엔진

enum Engine: String, CaseIterable, Identifiable {
    case apple, openai, gemini, claude, deepseek

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apple: return "애플 내장 (무료·오프라인)"
        case .openai: return "OpenAI"
        case .gemini: return "Gemini"
        case .claude: return "Claude"
        case .deepseek: return "DeepSeek"
        }
    }

    var shortTitle: String {
        switch self {
        case .apple: return "애플"
        case .openai: return "OpenAI"
        case .gemini: return "Gemini"
        case .claude: return "Claude"
        case .deepseek: return "DeepSeek"
        }
    }

    static var aiEngines: [Engine] { [.openai, .gemini, .claude, .deepseek] }

    var keychainKey: String { "apikey.\(rawValue)" }

    var keyURL: URL? {
        switch self {
        case .apple: return nil
        case .openai: return URL(string: "https://platform.openai.com/api-keys")
        case .gemini: return URL(string: "https://aistudio.google.com/apikey")
        case .claude: return URL(string: "https://console.anthropic.com/settings/keys")
        case .deepseek: return URL(string: "https://platform.deepseek.com/api_keys")
        }
    }

    /// AI 대화용 기본 모델 (설정에서 바꿀 수 있음)
    var defaultChatModel: String {
        switch self {
        case .apple: return ""
        case .openai: return "chat-latest"
        case .gemini: return "gemini-3.8-flash"
        case .claude: return "claude-sonnet-5-5"
        case .deepseek: return "deepseek-flash"
        }
    }

    /// 번역용 기본 모델 (빠르고 저렴한 쪽)
    var defaultTranslateModel: String {
        switch self {
        case .apple: return ""
        case .openai: return "gpt-5-mini"
        case .gemini: return "gemini-3.5-flash-lite"
        case .claude: return "claude-haiku-5-5"
        case .deepseek: return "deepseek-flash"
        }
    }
}

// MARK: - 마이크 선택

enum MicMode: String, CaseIterable, Identifiable {
    case auto, iphone, bluetooth
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "자동 (AirPods면 AirPods 마이크)"
        case .iphone: return "항상 아이폰 마이크"
        case .bluetooth: return "항상 블루투스 이어폰 마이크"
        }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

// MARK: - AI 대화에 쓸 외부 앱 (구독 앱, API 요금 없음)

enum ChatApp: String, CaseIterable, Identifiable {
    case claude, chatgpt, gemini, deepseek

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: return "Claude"
        case .chatgpt: return "ChatGPT"
        case .gemini: return "Gemini"
        case .deepseek: return "DeepSeek"
        }
    }

    /// 앱을 직접 여는 주소 후보 (앱마다 다름, 차례로 시도)
    var appSchemes: [String] {
        switch self {
        case .claude: return ["claude://"]
        case .chatgpt: return ["chatgpt://", "com.openai.chat://"]
        case .gemini: return ["googlegemini://", "gemini://"]
        case .deepseek: return ["deepseek://", "com.deepseek.chat://"]
        }
    }

    /// 앱이 있으면 앱으로 열리고, 없으면 웹으로 열리는 주소
    var url: URL {
        switch self {
        case .claude: return URL(string: "https://claude.ai/new")!
        case .chatgpt: return URL(string: "https://chatgpt.com/")!
        case .gemini: return URL(string: "https://gemini.google.com/app")!
        case .deepseek: return URL(string: "https://chat.deepseek.com/")!
        }
    }
}
