import SwiftUI
import Translation

@main
struct LiveTalkAIApp: App {
    @StateObject private var settings = AppSettings.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(settings)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var settings: AppSettings
    @ObservedObject private var forward = AppleTranslator.forward
    @ObservedObject private var reverse = AppleTranslator.reverse

    var body: some View {
        TabView {
            InterpreterView()
                .tabItem { Label("통역", systemImage: "waveform") }
            ChatView()
                .tabItem { Label("AI 대화", systemImage: "bubble.left.and.bubble.right") }
            SettingsView()
                .tabItem { Label("설정", systemImage: "gearshape") }
        }
        // 애플 내장 번역 세션 (상대 언어 → 내 언어, 내 언어 → 상대 언어)
        .translationTask(forward.configuration) { session in
            await AppleTranslator.forward.run(session: session)
        }
        .translationTask(reverse.configuration) { session in
            await AppleTranslator.reverse.run(session: session)
        }
        .onAppear { settings.syncAppleTranslators() }
    }
}
