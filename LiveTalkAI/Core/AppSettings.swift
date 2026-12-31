import Foundation
import AVFoundation

/// 앱 설정 (UserDefaults에 저장). API 키는 KeychainStore에 따로 저장.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    @Published var theirLangID: String { didSet { d.set(theirLangID, forKey: "theirLang"); syncAppleTranslators(); syncShared() } }
    @Published var myLangID: String { didSet { d.set(myLangID, forKey: "myLang"); syncAppleTranslators(); syncShared() } }

    @Published var translateEngine: Engine { didSet { d.set(translateEngine.rawValue, forKey: "translateEngine") } }
    @Published var chatEngine: Engine { didSet { d.set(chatEngine.rawValue, forKey: "chatEngine") } }
    @Published var chatApp: ChatApp { didSet { d.set(chatApp.rawValue, forKey: "chatApp") } }
    /// AI로 최종 번역 다듬기 (유료 API 키 필요)
    @Published var aiRefine: Bool { didSet { d.set(aiRefine, forKey: "aiRefine"); syncShared() } }
    @Published var refineEngine: Engine { didSet { d.set(refineEngine.rawValue, forKey: "refineEngine"); syncShared() } }
    /// 하루 AI 번역 한도 (글자 수, 0 = 제한 없음)
    @Published var aiDailyLimit: Int { didSet { d.set(aiDailyLimit, forKey: "aiDailyLimit") } }
    /// 영어 긴 문장을 안전한 지점에서 빨리 나누기
    @Published var smartSplit: Bool { didSet { d.set(smartSplit, forKey: "smartSplit") } }
    /// 상대 언어 자동 감지 (Gemini 키가 있을 때)
    @Published var autoDetectLang: Bool { didSet { d.set(autoDetectLang, forKey: "autoDetectLang") } }
    /// 대화 번역 언어
    @Published var convTheirLangID: String { didSet { d.set(convTheirLangID, forKey: "convTheirLang"); syncConvTranslators() } }
    @Published var convMyLangID: String { didSet { d.set(convMyLangID, forKey: "convMyLang"); syncConvTranslators() } }
    @Published var smartTheirLangID: String { didSet { d.set(smartTheirLangID, forKey: "smartTheirLang"); syncSmartTranslator() } }
    @Published var smartMyLangID: String { didSet { d.set(smartMyLangID, forKey: "smartMyLang"); syncSmartTranslator() } }
    @Published var micMode: MicMode { didSet { d.set(micMode.rawValue, forKey: "micMode") } }

    @Published var speakTranslation: Bool { didSet { d.set(speakTranslation, forKey: "speakTranslation") } }
    @Published var speakMine: Bool { didSet { d.set(speakMine, forKey: "speakMine") } }
    @Published var mineToSpeaker: Bool { didSet { d.set(mineToSpeaker, forKey: "mineToSpeaker") } }
    @Published var showCardForMine: Bool { didSet { d.set(showCardForMine, forKey: "showCardForMine") } }
    @Published var speechRate: Float { didSet { d.set(speechRate, forKey: "speechRate") } }
    @Published var speechPitch: Float { didSet { d.set(speechPitch, forKey: "speechPitch") } }
    @Published var onDeviceSpeech: Bool { didSet { d.set(onDeviceSpeech, forKey: "onDeviceSpeech") } }
    @Published var pauseWhileSpeaking: Bool { didSet { d.set(pauseWhileSpeaking, forKey: "pauseWhileSpeaking") } }
    @Published var silenceSeconds: Double { didSet { d.set(silenceSeconds, forKey: "silenceSeconds") } }
    @Published var livePartial: Bool { didSet { d.set(livePartial, forKey: "livePartial") } }
    @Published var useNewRecognizer: Bool { didSet { d.set(useNewRecognizer, forKey: "useNewRecognizer") } }
    /// 사진 번역 언어 ("auto" 는 자동 감지)
    @Published var photoSourceLangID: String { didSet { d.set(photoSourceLangID, forKey: "photoSourceLang"); syncPhotoTranslator() } }
    @Published var photoTargetLangID: String { didSet { d.set(photoTargetLangID, forKey: "photoTargetLang"); syncPhotoTranslator() } }

    @Published var speakChatReply: Bool { didSet { d.set(speakChatReply, forKey: "speakChatReply") } }
    @Published var autoSendVoice: Bool { didSet { d.set(autoSendVoice, forKey: "autoSendVoice") } }
    @Published var chatSystemPrompt: String { didSet { d.set(chatSystemPrompt, forKey: "chatSystemPrompt") } }

    static let defaultSystemPrompt = "당신은 여행과 일상 대화를 돕는 친절한 AI 비서입니다. 특별한 요청이 없으면 한국어로 짧고 분명하게 답하세요. 사진이 있으면 사진 내용을 먼저 설명하세요."

    private init() {
        let d = UserDefaults.standard
        d.register(defaults: [
            "theirLang": "en",
            "myLang": "ko",
            "translateEngine": Engine.apple.rawValue,
            "chatEngine": Engine.gemini.rawValue,
            "chatApp": ChatApp.claude.rawValue,
            "micMode": MicMode.auto.rawValue,
            "speakTranslation": true,
            "speakMine": true,
            "mineToSpeaker": true,
            "showCardForMine": true,
            "speechRate": AVSpeechUtteranceDefaultSpeechRate,
            "speechPitch": 1.0,
            "onDeviceSpeech": false,
            "pauseWhileSpeaking": false,
            "silenceSeconds": 0.9,
            "livePartial": true,
            "useNewRecognizer": true,
            "photoSourceLang": "auto",
            "photoTargetLang": "ko",
            "speakChatReply": true,
            "autoSendVoice": true,
            "chatSystemPrompt": AppSettings.defaultSystemPrompt,
        ])
        var chat = Engine(rawValue: d.string(forKey: "chatEngine") ?? "") ?? .gemini
        if chat == .apple { chat = .gemini }

        theirLangID = d.string(forKey: "theirLang") ?? "en"
        myLangID = d.string(forKey: "myLang") ?? "ko"
        translateEngine = Engine(rawValue: d.string(forKey: "translateEngine") ?? "") ?? .apple
        chatEngine = chat
        chatApp = ChatApp(rawValue: d.string(forKey: "chatApp") ?? "") ?? .claude
        // 예전 '번역 엔진' 설정에서 옮겨 옴
        let oldEngine = Engine(rawValue: d.string(forKey: "translateEngine") ?? "") ?? .apple
        aiRefine = (d.object(forKey: "aiRefine") as? Bool) ?? (oldEngine != .apple)
        let savedRefine = Engine(rawValue: d.string(forKey: "refineEngine") ?? "")
        refineEngine = savedRefine ?? (oldEngine != .apple ? oldEngine : .gemini)
        aiDailyLimit = 0   // 하루 사용 한도 없앰
        smartSplit = d.bool(forKey: "smartSplit")
        autoDetectLang = (d.object(forKey: "autoDetectLang") as? Bool) ?? true
        convTheirLangID = d.string(forKey: "convTheirLang") ?? "ja"
        convMyLangID = d.string(forKey: "convMyLang") ?? "ko"
        smartTheirLangID = d.string(forKey: "smartTheirLang") ?? "ja"
        smartMyLangID = d.string(forKey: "smartMyLang") ?? "ko"
        micMode = MicMode(rawValue: d.string(forKey: "micMode") ?? "") ?? .auto
        speakTranslation = d.bool(forKey: "speakTranslation")
        speakMine = d.bool(forKey: "speakMine")
        mineToSpeaker = d.bool(forKey: "mineToSpeaker")
        showCardForMine = d.bool(forKey: "showCardForMine")
        // 읽는 속도·높이 설정은 없앰 → 기본값 고정
        speechRate = AVSpeechUtteranceDefaultSpeechRate
        speechPitch = 1.0
        onDeviceSpeech = d.bool(forKey: "onDeviceSpeech")
        pauseWhileSpeaking = d.bool(forKey: "pauseWhileSpeaking")
        silenceSeconds = d.double(forKey: "silenceSeconds")
        livePartial = d.bool(forKey: "livePartial")
        useNewRecognizer = d.bool(forKey: "useNewRecognizer")
        photoSourceLangID = d.string(forKey: "photoSourceLang") ?? "auto"
        photoTargetLangID = d.string(forKey: "photoTargetLang") ?? "ko"
        speakChatReply = d.bool(forKey: "speakChatReply")
        autoSendVoice = d.bool(forKey: "autoSendVoice")
        chatSystemPrompt = d.string(forKey: "chatSystemPrompt") ?? AppSettings.defaultSystemPrompt
        syncShared()
    }

    /// Morago 키보드와 같이 쓰는 설정 (언어·AI·키)
    func syncShared() {
        SharedStore.theirLangID = theirLangID
        SharedStore.myLangID = myLangID
        let e: Engine = aiRefine ? refineEngine : .apple
        SharedStore.engine = e.rawValue
        SharedStore.model = e == .apple ? "" : translateModel(for: e)
        for en in Engine.aiEngines { SharedStore.setKey(KeychainStore.get(en.keychainKey) ?? "", for: en.rawValue) }
    }

    var theirLang: Lang { Lang.find(theirLangID) }
    var myLang: Lang { Lang.find(myLangID) }

    func swapLanguages() {
        let t = theirLangID
        theirLangID = myLangID
        myLangID = t
    }

    func syncAppleTranslators() {
        AppleTranslator.forward.setLanguages(source: theirLang.translationCode, target: myLang.translationCode)
        AppleTranslator.reverse.setLanguages(source: myLang.translationCode, target: theirLang.translationCode)
    }

    var convTheirLang: Lang { Lang.find(convTheirLangID) }
    var convMyLang: Lang { Lang.find(convMyLangID) }

    func syncConvTranslators() {
        AppleTranslator.convForward.setLanguages(source: convTheirLang.translationCode, target: convMyLang.translationCode)
        AppleTranslator.convReverse.setLanguages(source: convMyLang.translationCode, target: convTheirLang.translationCode)
    }

    var smartTheirLang: Lang { Lang.find(smartTheirLangID) }
    var smartMyLang: Lang { Lang.find(smartMyLangID) }

    /// Smart Talk: 들은 말(왼쪽 언어) → 번역(오른쪽 언어). 추천 답변의 뜻 풀이도 같은 방향
    func syncSmartTranslator() {
        AppleTranslator.smart.setLanguages(source: smartTheirLang.translationCode, target: smartMyLang.translationCode)
        AppleTranslator.smartReverse.setLanguages(source: smartMyLang.translationCode, target: smartTheirLang.translationCode)
    }

    var photoSourceLang: Lang? { photoSourceLangID == "auto" ? nil : Lang.find(photoSourceLangID) }
    /// 자동 감지로 알아낸 사진 속 언어 (화면 표시용, 저장 안 함)
    @Published var photoDetectedLangID: String?
    var photoDetectedLang: Lang? { photoDetectedLangID.map { Lang.find($0) } }
    var photoTargetLang: Lang { Lang.find(photoTargetLangID) }

    func syncPhotoTranslator() {
        // 언어를 직접 골랐으면 그 언어로 준비 (언어팩 안내는 한 번만).
        // 자동 감지일 때는 언어팩이 이미 있을 때만 미리 준비하고, 안내는 띄우지 않음.
        let target = photoTargetLang.translationCode
        let chosen = photoSourceLang?.translationCode
        let current = AppleTranslator.photo.configuration?.source?.minimalIdentifier
        let source = chosen ?? current ?? "en"
        Task { await AppleTranslator.photo.ensurePhotoLanguages(source: source, target: target, mayAsk: chosen != nil) }
    }

    // MARK: 모델 이름

    func chatModel(for e: Engine) -> String {
        let v = d.string(forKey: "model.chat.\(e.rawValue)")?.trimmed ?? ""
        return v.isEmpty ? e.defaultChatModel : v
    }

    func setChatModel(_ v: String, for e: Engine) {
        d.set(v, forKey: "model.chat.\(e.rawValue)")
        objectWillChange.send()
    }

    func translateModel(for e: Engine) -> String {
        let v = d.string(forKey: "model.translate.\(e.rawValue)")?.trimmed ?? ""
        return v.isEmpty ? e.defaultTranslateModel : v
    }

    func setTranslateModel(_ v: String, for e: Engine) {
        d.set(v, forKey: "model.translate.\(e.rawValue)")
        objectWillChange.send()
    }

    func resetModels() {
        for e in Engine.aiEngines {
            d.removeObject(forKey: "model.chat.\(e.rawValue)")
            d.removeObject(forKey: "model.translate.\(e.rawValue)")
        }
        objectWillChange.send()
    }
}
