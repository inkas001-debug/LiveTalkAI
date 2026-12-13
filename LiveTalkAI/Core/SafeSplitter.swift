import Foundation

/// 영어 긴 문장을 뜻이 끊기지 않는 곳에서만 나누기
/// - 쉼표/세미콜론 뒤, 또는 and/but/so 앞(쉼표가 있거나 바로 뒤에 주어가 올 때)
/// - 앞 조각 8단어 이상, 뒤에 3단어 이상 남아 있을 때만
/// - not, if, that 등의 바로 뒤에서는 나누지 않음
enum SafeSplitter {
    static let conjunctions: Set<String> = ["and", "but", "so", "because", "while", "although", "though", "whereas", "yet"]
    static let subjects: Set<String> = ["i", "you", "he", "she", "it", "we", "they", "this", "that", "there",
                                        "the", "a", "an", "my", "his", "her", "their", "our", "its",
                                        "these", "those", "people", "what", "when", "if"]
    static let noSplitAfter: Set<String> = ["not", "if", "that", "than", "of", "to", "the", "a", "an",
                                            "very", "no", "never", "and", "but", "or", "so"]
    static let minWords = 8
    static let minAfter = 3

    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
    }

    private static func clean(_ w: String) -> String {
        w.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }

    /// 나눌 위치(앞 조각의 단어 수)를 돌려줌. 없으면 nil
    static func splitIndex(_ words: [String]) -> Int? {
        guard words.count >= minWords + minAfter else { return nil }
        for i in minWords...(words.count - minAfter) {
            let prev = words[i - 1]
            if noSplitAfter.contains(clean(prev)) { continue }
            let current = clean(words[i])
            let next = i + 1 < words.count ? clean(words[i + 1]) : ""
            let sentenceEnd = prev.hasSuffix(".") || prev.hasSuffix("?") || prev.hasSuffix("!")
            let comma = prev.hasSuffix(",") || prev.hasSuffix(";") || prev.hasSuffix(":")
            if sentenceEnd { return i }
            if conjunctions.contains(current) && (comma || subjects.contains(next)) { return i }
            if comma && !conjunctions.contains(current) && i >= 10 { return i }
        }
        return nil
    }
}
