import SwiftUI
import Translation

@main
struct LiveTalkAIApp: App {
    @StateObject private var settings = AppSettings.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(settings)
                .preferredColorScheme(.light)   // 아이폰이 다크 모드여도 항상 밝은 화면
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var settings: AppSettings
    @ObservedObject private var forward = AppleTranslator.forward
    @ObservedObject private var reverse = AppleTranslator.reverse

    var body: some View {
        HomeView()
        // 애플 내장 번역 세션 (상대 언어 → 내 언어, 내 언어 → 상대 언어)
        .translationTask(forward.configuration) { session in
            await AppleTranslator.forward.run(session: session)
        }
        .translationTask(reverse.configuration) { session in
            await AppleTranslator.reverse.run(session: session)
        }
        .onAppear { settings.syncAppleTranslators() }
        .task { await LanguageCatalog.load() }
    }
}
