import Foundation
import SwiftUI
import Translation

// MARK: - 애플 내장 번역 (Translation 프레임워크, 무료·오프라인)

enum AppleTranslatorError: LocalizedError {
    case notReady
    var errorDescription: String? {
        "애플 번역이 준비되지 않았습니다. 상대 언어와 내 언어가 같은지 확인하세요."
    }
}

/// SwiftUI의 .translationTask 가 넘겨주는 세션으로 번역 요청을 처리
final class AppleTranslator: ObservableObject {
    static let forward = AppleTranslator()   // 상대 언어 → 내 언어
    static let reverse = AppleTranslator()   // 내 언어 → 상대 언어
    static let photo = AppleTranslator()     // 사진 번역 (원문 자동 감지 가능)
    static let convForward = AppleTranslator()   // 대화 번역: 상대 언어 → 내 언어
    static let convReverse = AppleTranslator()   // 대화 번역: 내 언어 → 상대 언어
    static let smart = AppleTranslator()         // Smart Talk: 들은 언어 → 오른쪽 언어
    static let smartReverse = AppleTranslator()  // Smart Talk: 오른쪽 언어 → 들은 언어 (추천 답변 뜻 풀이)

    @Published var configuration: TranslationSession.Configuration?

    private struct Job {
        let text: String
        let cont: CheckedContinuation<String, Error>
    }

    private let lock = NSLock()
    private var jobs: [Job] = []
    private var signal: AsyncStream<Void>.Continuation?
    private var ready = false
    private var sessionPrepared = true

    func setLanguages(source: String, target: String) {
        let src = Locale.Language(identifier: source)
        let tgt = Locale.Language(identifier: target)
        if let c = configuration, c.source == src, c.target == tgt { return }
        lock.withLock { ready = (source != target) }
        configuration = (source == target) ? nil : TranslationSession.Configuration(source: src, target: tgt)
    }

    /// 사진 번역용: source 가 nil 이면 원문 언어 자동 감지
    func setPhotoLanguages(source: String?, target: String) {
        let src = source.map { Locale.Language(identifier: $0) }
        let tgt = Locale.Language(identifier: target)
        if let c = configuration, c.source == src, c.target == tgt { return }
        let same = (source == target)
        lock.withLock { ready = !same }
        configuration = same ? nil : TranslationSession.Configuration(source: src, target: tgt)
    }

    /// 번역 세션을 다시 시작 → 언어팩이 없으면 아이폰이 다운로드 창을 띄움
    func requestDownload() {
        var c = configuration
        c?.invalidate()
        configuration = c
    }

    /// 사진 번역: 언어팩 안내는 언어 쌍마다 한 번만 띄움 (앱을 켜 있는 동안)
    private static var askedPairs = Set<String>()
    private static let askLock = NSLock()

    /// 사진 번역: 언어팩이 준비됐으면 세션을 그 언어로 바꾸고 true.
    /// 언어팩이 없으면 처음 한 번만 다운로드 안내를 띄우고, 그 뒤로는 안내 없이 false.
    @discardableResult
    func ensurePhotoLanguages(source: String, target: String, mayAsk: Bool = true) async -> Bool {
        if source == target { return false }
        let status = await LanguageAvailability().status(
            from: Locale.Language(identifier: source),
            to: Locale.Language(identifier: target))
        switch status {
        case .installed:
            // 예전에 안내를 취소했던 세션이면, 언어팩을 받은 뒤 새 세션으로 다시 시작
            let stale: Bool = lock.withLock { !sessionPrepared }
            if stale {
                await MainActor.run {
                    let src = Locale.Language(identifier: source), tgt = Locale.Language(identifier: target)
                    if let c = configuration, c.source == src, c.target == tgt { requestDownload() }
                }
            }
        case .supported:
            let key = "\(source)>\(target)"
            let first: Bool = Self.askLock.withLock {
                guard mayAsk, !Self.askedPairs.contains(key) else { return false }
                Self.askedPairs.insert(key)
                return true
            }
            guard first else { return false }
        default:
            return false
        }
        let changed: Bool = await MainActor.run {
            let before = configuration
            setPhotoLanguages(source: source, target: target)
            return before?.source != configuration?.source || before?.target != configuration?.target
        }
        if changed { try? await Task.sleep(nanoseconds: 700_000_000) }
        return true
    }

    func translate(_ text: String) async throws -> String {
        let isReady = lock.withLock { ready }
        guard isReady else { throw AppleTranslatorError.notReady }
        return try await withCheckedThrowingContinuation { cont in
            let s: AsyncStream<Void>.Continuation? = lock.withLock {
                jobs.append(Job(text: text, cont: cont))
                return signal
            }
            s?.yield()
        }
    }

    private func nextJob() -> Job? {
        lock.withLock { jobs.isEmpty ? nil : jobs.removeFirst() }
    }

    func run(session: TranslationSession) async {
        let (stream, cont) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock { signal = cont }
        // 처음 쓰는 언어면 다운로드 안내가 뜸 (취소하면 이 세션에서는 다시 묻지 않음)
        var prepared = true
        do { try await session.prepareTranslation() } catch { prepared = false }
        lock.withLock { sessionPrepared = prepared }
        cont.yield()
        for await _ in stream {
            while let job = nextJob() {
                if !prepared {
                    job.cont.resume(throwing: AppleTranslatorError.notReady)
                    continue
                }
                do {
                    let r = try await session.translate(job.text)
                    job.cont.resume(returning: r.targetText)
                } catch {
                    job.cont.resume(throwing: error)
                }
            }
        }
    }
}

// MARK: - 번역 진입점 (애플 또는 AI)

enum TranslationService {

    /// 지금 AI 번역을 쓸 수 있으면 그 엔진 (스위치 켜짐 + 키 있음 + 하루 한도 안)
    static var activeAIEngine: Engine? {
        let s = AppSettings.shared
        guard s.aiRefine, s.refineEngine != .apple,
              KeychainStore.hasKey(s.refineEngine),
              AIUsage.allowed(dailyLimit: s.aiDailyLimit) else { return nil }
        return s.refineEngine
    }

    /// 애플 내장 번역 (무료·오프라인)
    static func appleTranslate(_ text: String, forward: Bool) async throws -> String {
        let t = forward ? AppleTranslator.forward : AppleTranslator.reverse
        return try await t.translate(text)
    }

    /// AI 번역 (앞 문장들을 참고로 함께 보냄)
    static func aiTranslate(_ text: String, from: Lang?, to: Lang, context: [String], engine: Engine) async throws -> String {
        let s = AppSettings.shared
        let source = from?.englishName ?? "the source language (detect it automatically)"
        var system = """
        You are a professional simultaneous interpreter for live broadcasts and conversations. \
        Translate the user's message from \(source) into \(to.englishName). \
        Keep the speaker's tone natural, keep names and numbers accurate. \
        Output only the translation of the user's message, with no quotes, notes, romanization or explanations.
        """
        if !context.isEmpty {
            system += "\n\nPrevious sentences, for context only (do NOT translate or repeat them):\n"
            system += context.map { "- " + $0 }.joined(separator: "\n")
        }
        let result = try await AIClient.complete(
            engine: engine,
            model: s.translateModel(for: engine),
            system: system,
            turns: [AITurn(role: "user", text: text, images: [])],
            maxTokens: 1024
        ).trimmed
        AIUsage.record(chars: text.count)
        return result
    }

    /// task 가 seconds 안에 끝나면 결과, 아니면 nil (task 는 계속 진행됨)
    static func result(of task: Task<String, Error>, within seconds: Double) async -> String? {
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

    /// 사진 번역: 원문 언어(nil 이면 자동 감지) → 고른 언어
    static func translatePhoto(_ text: String, source: Lang?, target: Lang, allowAI: Bool = true, appleReady: Bool = true) async throws -> String {
        if let source, source.id == target.id { return text }
        if allowAI, let engine = activeAIEngine {
            do {
                return try await aiTranslate(text, from: source, to: target, context: [], engine: engine)
            } catch {
                // AI 실패 시 애플 번역으로
            }
        }
        // 애플 번역은 원문 언어를 꼭 지정 (자동 감지 창이 뜨지 않게)
        guard source != nil, appleReady else { throw AppleTranslatorError.notReady }
        return try await AppleTranslator.photo.translate(text)
    }

    /// 간단 번역 (AI 가능하면 AI, 아니면 애플)
    static func translate(_ text: String, from: Lang, to: Lang, forward: Bool, detectSource: Bool = false) async throws -> String {
        if from.id == to.id { return text }
        if let engine = activeAIEngine {
            if let r = try? await aiTranslate(text, from: detectSource ? nil : from, to: to, context: [], engine: engine) {
                return r
            }
        }
        return try await appleTranslate(text, forward: forward)
    }
}

// MARK: - 언어팩 내려받기 (알림창이 닫힌 뒤 새 세션으로 다운로드 창을 띄움)

@MainActor
final class PackDownloader: ObservableObject {
    static let shared = PackDownloader()
    @Published var configuration: TranslationSession.Configuration?

    func request(from: Lang, to: Lang) {
        configuration = nil
        // 알림창이 완전히 닫힌 뒤에 띄워야 아이폰 다운로드 창이 나타남
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            self.configuration = TranslationSession.Configuration(
                source: Locale.Language(identifier: from.translationCode),
                target: Locale.Language(identifier: to.translationCode))
        }
    }

    /// 다운로드가 끝나면 번역 세션들을 새로 시작
    func finished() {
        configuration = nil
        for t in [AppleTranslator.forward, .reverse, .convForward, .convReverse, .smart, .smartReverse, .photo]
        where t.configuration != nil {
            t.requestDownload()
        }
    }
}

private struct PackDownloaderModifier: ViewModifier {
    @ObservedObject private var downloader = PackDownloader.shared
    func body(content: Content) -> some View {
        content.translationTask(downloader.configuration) { session in
            try? await session.prepareTranslation()
            await MainActor.run { PackDownloader.shared.finished() }
        }
    }
}

extension View {
    /// 이 화면에서 언어팩 다운로드 창을 띄울 수 있게 함
    func packDownloader() -> some View { modifier(PackDownloaderModifier()) }
}
