import Foundation
import AVFoundation
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - 추천 답변 한 줄

struct SmartReply: Codable, Hashable {
    var text: String        // 상대 언어 (예: 일본어)
    var meaning: String     // 내 언어 뜻 (예: 한국어)
    var reading: String     // 발음 (한글 표기)
}

// MARK: - 마이크 녹음 (음성인식과 같은 마이크 소리를 m4a 로 저장)

final class TalkRecorder {
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var url: URL?
    private var failed = false

    func begin(url: URL) {
        lock.withLock {
            self.url = url
            file = nil
            failed = false
        }
    }

    /// 오디오 스레드에서 호출됨
    func write(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard let url, !failed else { return }
            if file == nil {
                let f = buffer.format
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: f.sampleRate,
                    AVNumberOfChannelsKey: f.channelCount,
                    AVEncoderBitRateKey: 64_000
                ]
                do {
                    file = try AVAudioFile(forWriting: url, settings: settings,
                                           commonFormat: f.commonFormat, interleaved: f.isInterleaved)
                } catch {
                    failed = true
                    return
                }
            }
            try? file?.write(from: buffer)
        }
    }

    /// 녹음을 끝내고 파일이 만들어졌으면 true
    @discardableResult
    func finish() -> Bool {
        lock.withLock {
            let ok = file != nil
            file = nil      // 닫힘
            url = nil
            return ok
        }
    }
}

// MARK: - 일본어 발음을 한글로 (AI 없이, 아이폰 내장 읽기 기능 사용)

enum JapaneseReading {

    static func hangul(_ text: String) -> String {
        let ns = text as NSString
        let cf = text as CFString
        let tokenizer = CFStringTokenizerCreate(nil, cf, CFRange(location: 0, length: ns.length),
                                                kCFStringTokenizerUnitWord,
                                                Locale(identifier: "ja_JP") as CFLocale)
        var words: [String] = []
        var lastEnd = 0
        var type = CFStringTokenizerAdvanceToNextToken(tokenizer)
        while type.rawValue != 0 {
            let r = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let gap = r.location > lastEnd
                ? ns.substring(with: NSRange(location: lastEnd, length: r.location - lastEnd)) : ""
            let surface = ns.substring(with: NSRange(location: r.location, length: r.length))
            let latin = CFStringTokenizerCopyCurrentTokenAttribute(
                tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String
            let kana = hiragana(surface: surface, latin: latin)
            let reading = kanaToHangul(kana)
            if !reading.isEmpty {
                let isKanaOnly = surface.unicodeScalars.allSatisfy { (0x3040...0x309F).contains($0.value) }
                let attach = !words.isEmpty && gap.trimmed.isEmpty && !gap.contains(" ")
                    && isKanaOnly && surface.count <= 2
                if attach { words[words.count - 1] += reading } else { words.append(reading) }
            }
            lastEnd = r.location + r.length
            type = CFStringTokenizerAdvanceToNextToken(tokenizer)
        }
        return words.joined(separator: " ")
    }

    private static func hiragana(surface: String, latin: String?) -> String {
        if surface == "は" { return "わ" }      // 조사 は → 와
        if surface == "へ" { return "え" }      // 조사 へ → 에
        let hasKanji = surface.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) || $0.value == 0x3005
        }
        if hasKanji, let latin {
            return latin.applyingTransform(.latinToHiragana, reverse: false) ?? surface
        }
        // 가타카나 → 히라가나 (히라가나는 그대로)
        return surface.applyingTransform(.hiraganaToKatakana, reverse: true) ?? surface
    }

    private static let table: [String: String] = {
        var t: [String: String] = [
            "あ": "아", "い": "이", "う": "우", "え": "에", "お": "오",
            "か": "카", "き": "키", "く": "쿠", "け": "케", "こ": "코",
            "が": "가", "ぎ": "기", "ぐ": "구", "げ": "게", "ご": "고",
            "さ": "사", "し": "시", "す": "스", "せ": "세", "そ": "소",
            "ざ": "자", "じ": "지", "ず": "즈", "ぜ": "제", "ぞ": "조",
            "た": "타", "ち": "치", "つ": "츠", "て": "테", "と": "토",
            "だ": "다", "ぢ": "지", "づ": "즈", "で": "데", "ど": "도",
            "な": "나", "に": "니", "ぬ": "누", "ね": "네", "の": "노",
            "は": "하", "ひ": "히", "ふ": "후", "へ": "헤", "ほ": "호",
            "ば": "바", "び": "비", "ぶ": "부", "べ": "베", "ぼ": "보",
            "ぱ": "파", "ぴ": "피", "ぷ": "푸", "ぺ": "페", "ぽ": "포",
            "ま": "마", "み": "미", "む": "무", "め": "메", "も": "모",
            "や": "야", "ゆ": "유", "よ": "요",
            "ら": "라", "り": "리", "る": "루", "れ": "레", "ろ": "로",
            "わ": "와", "ゐ": "이", "ゑ": "에", "を": "오", "ゔ": "부",
            "ぁ": "아", "ぃ": "이", "ぅ": "우", "ぇ": "에", "ぉ": "오",
            "ゃ": "야", "ゅ": "유", "ょ": "요", "ゎ": "와",
            "、": " ", "。": ". ", "！": "! ", "？": "? ", "「": "", "」": "", "・": " ",
            "ふぁ": "화", "ふぃ": "휘", "ふぇ": "훼", "ふぉ": "훠",
            "てぃ": "티", "でぃ": "디", "とぅ": "투", "どぅ": "두",
            "うぃ": "위", "うぇ": "웨", "うぉ": "워", "しぇ": "셰", "じぇ": "제", "ちぇ": "체"
        ]
        let yoon: [(String, [String])] = [
            ("き", ["캬", "큐", "쿄"]), ("ぎ", ["갸", "규", "교"]),
            ("し", ["샤", "슈", "쇼"]), ("じ", ["자", "주", "조"]),
            ("ち", ["차", "추", "초"]), ("ぢ", ["자", "주", "조"]),
            ("に", ["냐", "뉴", "뇨"]), ("ひ", ["햐", "휴", "효"]),
            ("び", ["뱌", "뷰", "뵤"]), ("ぴ", ["퍄", "퓨", "표"]),
            ("み", ["먀", "뮤", "묘"]), ("り", ["랴", "류", "료"])
        ]
        for (head, out) in yoon {
            t[head + "ゃ"] = out[0]
            t[head + "ゅ"] = out[1]
            t[head + "ょ"] = out[2]
        }
        return t
    }()

    private static func kanaToHangul(_ kana: String) -> String {
        let chars = Array(kana)
        var out = ""
        var i = 0
        while i < chars.count {
            if i + 1 < chars.count, let two = table[String(chars[i]) + String(chars[i + 1])] {
                out += two
                i += 2
                continue
            }
            let c = String(chars[i])
            switch c {
            case "っ":
                addFinal(&out, 19, fallback: "")          // 받침 ㅅ
            case "ん":
                addFinal(&out, 4, fallback: "응")         // 받침 ㄴ
            case "ー", "～":
                out += longVowel(after: out)
            case "う" where [8, 12].contains(lastVowel(out) ?? -1):
                out += "오"                                // そう → 소오
            default:
                if let h = table[c] {
                    out += h
                } else if c.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }) {
                    out += c
                }
            }
            i += 1
        }
        return out.trimmed
    }

    private static func syllableParts(_ ch: Character) -> (l: Int, v: Int, t: Int)? {
        guard let s = ch.unicodeScalars.first?.value, (0xAC00...0xD7A3).contains(s) else { return nil }
        let i = Int(s - 0xAC00)
        return (i / 588, (i % 588) / 28, i % 28)
    }

    private static func compose(_ l: Int, _ v: Int, _ t: Int) -> String {
        String(UnicodeScalar(UInt32(0xAC00 + l * 588 + v * 28 + t))!)
    }

    private static func lastVowel(_ out: String) -> Int? {
        guard let last = out.last, let p = syllableParts(last), p.t == 0 else { return nil }
        return p.v
    }

    private static func addFinal(_ out: inout String, _ t: Int, fallback: String) {
        if let last = out.last, let p = syllableParts(last), p.t == 0 {
            out.removeLast()
            out += compose(p.l, p.v, t)
        } else {
            out += fallback
        }
    }

    private static func longVowel(after out: String) -> String {
        guard let last = out.last, let p = syllableParts(last) else { return "" }
        // ㅑ→ㅏ, ㅛ→ㅗ, ㅠ→ㅜ 처럼 단모음으로
        let simple: [Int: Int] = [2: 0, 12: 8, 17: 13, 9: 0, 14: 4, 16: 20, 15: 5]
        return compose(11, simple[p.v] ?? p.v, 0)
    }
}

// MARK: - 추천 답변 만들기 (AI 키가 있으면 그 AI, 없으면 아이폰 안의 애플 AI)

#if canImport(FoundationModels)
@available(iOS 26.0, *)
@Generable
struct OnDeviceReplies {
    @Guide(description: "Exactly four short, natural replies, each written only in the target language")
    var replies: [String]
}

@available(iOS 26.0, *)
@Generable
struct OnDeviceReadings {
    @Guide(description: "For each sentence, in the same order, how it sounds written only in Korean Hangul letters")
    var readings: [String]
}
#endif

enum ReplySuggester {
    enum Failure: LocalizedError {
        case message(String)
        var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
    }

    /// 아이폰 안의 애플 AI를 쓸 수 없으면 그 이유 (쓸 수 있으면 nil)
    static var onDeviceProblem: String? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let availability = SystemLanguageModel.default.availability
            if case .available = availability { return nil }
            if case .unavailable(let reason) = availability {
                switch reason {
                case .appleIntelligenceNotEnabled:
                    return "추천 답변을 보려면 아이폰 설정 → Apple Intelligence 및 Siri에서 Apple Intelligence를 켜 주세요."
                case .modelNotReady:
                    return "애플 AI 모델을 준비하는 중입니다. 잠시 뒤 다시 시도하세요."
                case .deviceNotEligible:
                    return "이 기기는 애플 AI를 지원하지 않습니다. AI 키를 넣으면 추천 답변을 볼 수 있습니다."
                @unknown default:
                    return "애플 AI를 지금 쓸 수 없습니다."
                }
            }
            return "애플 AI를 지금 쓸 수 없습니다."
        }
        #endif
        return "추천 답변은 iOS 26 이상에서 애플 AI로 만들 수 있습니다."
    }

    /// 추천 답변 언어: 들은 말이 한국어면 오른쪽 언어(예: 중국어)로, 아니면 들은 언어(예: 일본어)로
    static func replyLanguage(their: Lang, my: Lang) -> Lang {
        (their.id == "ko" && my.id != "ko") ? my : their
    }

    static func suggest(heard: String, context: [String], heardLang: Lang, rightLang: Lang) async throws -> [SmartReply] {
        let their = replyLanguage(their: heardLang, my: rightLang)              // 답변 언어
        let my = (their.id == heardLang.id) ? rightLang : heardLang              // 뜻 풀이 언어 (보통 한국어)
        let meaningTranslator = (their.id == heardLang.id) ? AppleTranslator.smart : AppleTranslator.smartReverse
        var replies: [SmartReply] = []
        var usedAI = false
        if let engine = TranslationService.activeAIEngine {
            let task = Task { try await aiSuggest(heard: heard, heardLang: heardLang, context: context, their: their, my: my, engine: engine) }
            if let r = await within(task, seconds: 15), !r.isEmpty { replies = r; usedAI = true }
        }
        if replies.isEmpty {
            if let problem = onDeviceProblem { throw Failure.message(problem) }
            let texts = try await onDeviceSuggest(heard: heard, heardLang: heardLang, context: context, their: their, my: my)
            replies = texts.map { SmartReply(text: $0, meaning: "", reading: "") }
        }
        // 뜻: 비어 있으면 애플 번역으로 / 발음(한글): 일본어는 아이폰 내장 읽기로 (더 정확)
        var result: [SmartReply] = []
        for var r in replies.prefix(4) {
            if r.meaning.trimmed.isEmpty {
                r.meaning = (try? await meaningTranslator.translate(r.text)) ?? ""
            }
            if their.id == "ja" { r.reading = JapaneseReading.hangul(r.text) }
            // AI를 쓰지 않을 때는 영어·일본어만 한글 발음
            if their.id == "ko" || (!usedAI && their.id != "ja" && their.id != "en") { r.reading = "" }
            result.append(r)
        }
        // 그 밖의 언어(영어 등): 한글 발음이 비어 있으면 아이폰 안의 애플 AI로
        if their.id != "ko", usedAI || their.id == "en", result.contains(where: { $0.reading.trimmed.isEmpty }), onDeviceProblem == nil,
           let readings = try? await onDeviceReadings(result.map { $0.text }, lang: their),
           readings.count == result.count {
            for i in result.indices where result[i].reading.trimmed.isEmpty {
                let hangulOnly = readings[i].unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) }
                if hangulOnly { result[i].reading = readings[i].trimmed }
            }
        }
        if result.isEmpty { throw Failure.message("추천 답변을 만들지 못했습니다.") }
        return result
    }

    private static func within(_ task: Task<[SmartReply], Error>, seconds: Double) async -> [SmartReply]? {
        await withCheckedContinuation { cont in
            let gate = ResumeGate()
            Task {
                let v = try? await task.value
                if gate.claim() { cont.resume(returning: v) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if gate.claim() { cont.resume(returning: nil) }
            }
        }
    }

    private static func aiSuggest(heard: String, heardLang: Lang, context: [String], their: Lang, my: Lang, engine: Engine) async throws -> [SmartReply] {
        var system = """
        You help a \(my.englishName) speaker reply in a face-to-face conversation held in \(their.englishName).
        The user's message is what was just said (in \(heardLang.englishName)). Suggest exactly 4 short, natural replies \
        (one sentence each) that the user could say back in \(their.englishName).
        Make them different: 1) agree or empathize, 2) keep the conversation going with a question or comment, \
        3) a positive or cheerful reply, 4) a polite, natural short answer. Match the other person's politeness level.
        Return ONLY a JSON array, no other text, in this form:
        [{"text": "reply in \(their.englishName)", "meaning": "its meaning in \(my.englishName)", \
        "reading": "how the reply sounds, written only in Korean Hangul letters (e.g. English 'I'm fine' -> '아임 파인')"}]
        """
        if !context.isEmpty {
            system += "\n\nEarlier lines of the conversation, for context only:\n" + context.map { "- " + $0 }.joined(separator: "\n")
        }
        let raw = try await AIClient.complete(
            engine: engine,
            model: AppSettings.shared.translateModel(for: engine),
            system: system,
            turns: [AITurn(role: "user", text: heard, images: [])],
            maxTokens: 800)
        AIUsage.record(chars: heard.count + 200)
        guard let start = raw.firstIndex(of: "["), let end = raw.lastIndex(of: "]"), start < end,
              let data = String(raw[start...end]).data(using: .utf8) else { return [] }
        struct Item: Decodable { var text: String; var meaning: String?; var reading: String? }
        let items = (try? JSONDecoder().decode([Item].self, from: data)) ?? []
        return items.filter { !$0.text.trimmed.isEmpty }.map {
            SmartReply(text: $0.text.trimmed, meaning: $0.meaning?.trimmed ?? "", reading: $0.reading?.trimmed ?? "")
        }
    }

    private static func onDeviceReadings(_ texts: [String], lang: Lang) async throws -> [String] {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let session = LanguageModelSession(instructions: """
                You write how \(lang.englishName) sentences sound, using only Korean Hangul letters, \
                the way a Korean learner would read them aloud. Example: "Nice to meet you" -> "나이스 투 밋 유". \
                Do not translate the meaning.
                """)
            let prompt = texts.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
            let response = try await session.respond(to: prompt, generating: OnDeviceReadings.self)
            return response.content.readings
        }
        #endif
        return []
    }

    private static func onDeviceSuggest(heard: String, heardLang: Lang, context: [String], their: Lang, my: Lang) async throws -> [String] {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let session = LanguageModelSession(instructions: """
                You suggest short replies for a face-to-face conversation in \(their.englishName). \
                Write every reply only in \(their.englishName), one short natural sentence each. \
                Give four different replies: agree or empathize, ask a follow-up question, \
                a cheerful positive reply, and a polite short answer. Match the speaker's politeness.
                """)
            var prompt = ""
            if !context.isEmpty { prompt += "Earlier lines:\n" + context.joined(separator: "\n") + "\n\n" }
            prompt += "Just said (in \(heardLang.englishName)): \(heard)\n\nSuggest four replies written only in \(their.englishName)."
            let response = try await session.respond(to: prompt, generating: OnDeviceReplies.self)
            let list = response.content.replies.map { $0.trimmed }.filter { !$0.isEmpty }
            if list.isEmpty { throw Failure.message("추천 답변을 만들지 못했습니다.") }
            return Array(list.prefix(4))
        }
        #endif
        throw Failure.message("추천 답변은 iOS 26 이상에서 애플 AI로 만들 수 있습니다.")
    }
}
