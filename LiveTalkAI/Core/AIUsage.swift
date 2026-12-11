import Foundation

/// AI 번역 사용량 (이번 달 / 오늘) 기록과 하루 한도
enum AIUsage {
    private static let d = UserDefaults.standard

    private static var monthKey: String { "aiusage.month." + stamp("yyyy-MM") }
    private static var dayKey: String { "aiusage.day." + stamp("yyyy-MM-dd") }

    private static func stamp(_ format: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f.string(from: Date())
    }

    static func record(chars: Int) {
        d.set(d.integer(forKey: monthKey + ".sentences") + 1, forKey: monthKey + ".sentences")
        d.set(d.integer(forKey: monthKey + ".chars") + chars, forKey: monthKey + ".chars")
        d.set(d.integer(forKey: dayKey + ".chars") + chars, forKey: dayKey + ".chars")
        NotificationCenter.default.post(name: .aiUsageChanged, object: nil)
    }

    static var monthSentences: Int { d.integer(forKey: monthKey + ".sentences") }
    static var monthChars: Int { d.integer(forKey: monthKey + ".chars") }
    static var todayChars: Int { d.integer(forKey: dayKey + ".chars") }

    /// 하루 한도 (0 = 제한 없음) 안이면 true
    static func allowed(dailyLimit: Int) -> Bool {
        dailyLimit <= 0 || todayChars < dailyLimit
    }

    static func reset() {
        d.removeObject(forKey: monthKey + ".sentences")
        d.removeObject(forKey: monthKey + ".chars")
        d.removeObject(forKey: dayKey + ".chars")
        NotificationCenter.default.post(name: .aiUsageChanged, object: nil)
    }
}

extension Notification.Name {
    static let aiUsageChanged = Notification.Name("aiUsageChanged")
}

extension KeychainStore {
    static func hasKey(_ engine: Engine) -> Bool {
        !(get(engine.keychainKey)?.trimmed.isEmpty ?? true)
    }
}

/// 둘 중 먼저 끝나는 쪽만 결과로 쓰기 위한 잠금
final class ResumeGate {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.withLock {
            if done { return false }
            done = true
            return true
        }
    }
}
