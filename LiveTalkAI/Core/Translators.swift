import Foundation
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

    @Published var configuration: TranslationSession.Configuration?

    private struct Job {
        let text: String
        let cont: CheckedContinuation<String, Error>
    }

    private let lock = NSLock()
    private var jobs: [Job] = []
    private var signal: AsyncStream<Void>.Continuation?
    private var ready = false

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
        // 처음 쓰는 언어면 다운로드 안내가 뜸
        try? await session.prepareTranslation()
        cont.yield()
        for await _ in stream {
            while let job = nextJob() {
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
    /// 사진 번역: 원문 언어(nil 이면 자동 감지) → 고른 언어
    static func translatePhoto(_ text: String, source: Lang?, target: Lang) async throws -> String {
        if let source, source.id == target.id { return text }
        let s = AppSettings.shared
        let engine = s.translateEngine
        if engine == .apple {
            return try await AppleTranslator.photo.translate(text)
        }
        let src = source?.englishName ?? "the source language (detect it automatically)"
        let system = """
        You translate text found in photos (menus, signs, notices, documents). \
        Translate the user's text from \(src) into \(target.englishName). Keep line breaks, prices and numbers. \
        Output only the translation, with no notes or explanations.
        """
        return try await AIClient.complete(engine: engine, model: s.translateModel(for: engine), system: system,
                                           turns: [AITurn(role: "user", text: text, images: [])],
                                           maxTokens: 2048).trimmed
    }

    static func translate(_ text: String, from: Lang, to: Lang, forward: Bool, detectSource: Bool = false) async throws -> String {
        if from.id == to.id { return text }
        let s = AppSettings.shared
        let engine = s.translateEngine

        if engine == .apple {
            let t = forward ? AppleTranslator.forward : AppleTranslator.reverse
            return try await t.translate(text)
        }

        let source = detectSource ? "the source language (detect it automatically)" : from.englishName
        let system = """
        You are a professional simultaneous interpreter. Translate the user's message from \(source) into \(to.englishName). \
        Keep the speaker's tone natural and conversational. \
        Output only the translation, with no quotes, notes, romanization or explanations.
        """
        let result = try await AIClient.complete(
            engine: engine,
            model: s.translateModel(for: engine),
            system: system,
            turns: [AITurn(role: "user", text: text, images: [])],
            maxTokens: 1024
        )
        return result.trimmed
    }
}
