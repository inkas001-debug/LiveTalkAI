import Foundation
import Translation

/// 애플 번역이 지원하는 언어를 모두 불러와 언어 목록에 추가 (iOS 버전마다 늘어남)
enum LanguageCatalog {
    static func load() async {
        let supported = await LanguageAvailability().supportedLanguages
        let ko = Locale(identifier: "ko")
        let en = Locale(identifier: "en")
        var known = Set(Lang.all.map { Locale.Language(identifier: $0.translationCode).maximalIdentifier })
        var extras: [Lang] = []
        for lang in supported {
            let maximal = lang.maximalIdentifier
            guard !known.contains(maximal) else { continue }
            known.insert(maximal)
            let code = lang.minimalIdentifier
            let base = lang.languageCode?.identifier ?? code
            let region = lang.region?.identifier
            let locale = region.map { "\(base)-\($0)" } ?? base
            let name = ko.localizedString(forIdentifier: maximal) ?? ko.localizedString(forIdentifier: code) ?? code
            let english = en.localizedString(forIdentifier: maximal) ?? code
            extras.append(Lang(id: code, name: name, englishName: english,
                               speechLocale: locale, translationCode: code, ttsCode: locale))
        }
        guard !extras.isEmpty else { return }
        extras.sort { $0.name < $1.name }
        await MainActor.run {
            Lang.all = Lang.base + extras
            AppSettings.shared.objectWillChange.send()
        }
    }
}
