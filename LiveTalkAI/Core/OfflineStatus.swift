import Foundation
import Translation

/// 오프라인(기기 안) 동작에 필요한 파일이 준비됐는지 확인
enum OfflineStatus {
    enum State { case installed, needsDownload, unsupported, unknown }

    /// 애플 번역 언어팩 (상대 언어 → 내 언어)
    static func translation(from: Lang, to: Lang) async -> State {
        if from.id == to.id { return .installed }
        let status = await LanguageAvailability().status(
            from: Locale.Language(identifier: from.translationCode),
            to: Locale.Language(identifier: to.translationCode))
        switch status {
        case .installed: return .installed
        case .supported: return .needsDownload
        case .unsupported: return .unsupported
        @unknown default: return .unknown
        }
    }

    /// 새 음성인식 모델 (상대 언어)
    static func speech(_ lang: Lang) async -> State {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            switch await AnalyzerStreamer.isModelInstalled(lang.speechLocale) {
            case .some(true): return .installed
            case .some(false): return .needsDownload
            case .none: return .unsupported
            }
        }
        #endif
        return .unknown
    }

    static func downloadSpeech(_ lang: Lang) async throws {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            try await AnalyzerStreamer.downloadModel(lang.speechLocale)
        }
        #endif
    }
}
