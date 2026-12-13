import Foundation
import NaturalLanguage

/// 글자의 언어를 기기 안에서 알아내기 (애플 번역의 '언어 선택' 창이 뜨지 않게)
enum LanguageDetect {
    static func letterCount(_ text: String) -> Int {
        text.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
    }

    static func detect(_ text: String, minConfidence: Double = 0.5) -> Lang? {
        guard letterCount(text) >= 3 else { return nil }
        let r = NLLanguageRecognizer()
        r.processString(text)
        guard let best = r.languageHypotheses(withMaximum: 3).max(by: { $0.value < $1.value }),
              best.value >= minConfidence else { return nil }
        return map(best.key)
    }

    static func map(_ l: NLLanguage) -> Lang? {
        let raw = l.rawValue
        if let m = Lang.all.first(where: { $0.translationCode == raw }) { return m }
        let base = raw.split(separator: "-").first.map(String.init) ?? raw
        return Lang.all.first(where: { $0.translationCode == base || $0.id == base })
            ?? Lang.all.first(where: { $0.translationCode.hasPrefix(base + "-") })
    }
}
