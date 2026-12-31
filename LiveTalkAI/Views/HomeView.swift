import SwiftUI
import AVFoundation
import UIKit
import SafariServices

/// 메인 화면: 통역 / AI 대화 / 사진 번역 / 설정
struct HomeView: View {
    @EnvironmentObject var settings: AppSettings
    @StateObject private var interpreter = InterpreterViewModel()
    @StateObject private var conversation = ConversationViewModel()
    @StateObject private var smartTalk = SmartTalkViewModel()
    @StateObject private var chat = ChatViewModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var webURL: ExternalAIBar.IdentifiableURL?

    enum Route: Hashable {
        case interpreter, conversation, smartTalk, photo, settings, chat
    }

    /// 세로 폰은 2칸, 가로·태블릿은 화면 폭에 맞게 3~4칸
    private let columns = [GridItem(.adaptive(minimum: 160, maximum: 260), spacing: 14)]

    @State private var path: [Route] = []

    var body: some View {
        // 안드로이드 Morago처럼 첫 화면은 바로 동시통역 (대화·사진·설정은 동시통역 화면의 버튼으로)
        NavigationStack(path: $path) {
            InterpreterView(vm: interpreter, isRoot: true, open: { path.append($0) })
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .interpreter: InterpreterView(vm: interpreter)
                case .conversation: ConversationView(vm: conversation)
                case .smartTalk: SmartTalkView(vm: smartTalk)
                case .photo: PhotoTranslateView()
                case .settings: SettingsView()
                case .chat: ChatView(vm: chat)
                }
            }
        }
        .tint(Color.purple)
        .onChange(of: scenePhase) {
            if scenePhase == .background { releaseAudio() }
        }
    }

    /// 예전 홈 화면 (지금은 쓰지 않음)
    private var oldHome: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    LazyVGrid(columns: columns, spacing: 14) {
                        card(.interpreter, title: "동시통역", icon: "waveform",
                             detail: "들리는 말을 실시간 자막과 번역으로", color: Color.purple)
                        card(.conversation, title: "대화 번역", icon: "bubble.left.and.text.bubble.right.fill",
                             detail: "마주 보고 번갈아 말하며 번역", color: Color.teal)
                        card(.smartTalk, title: "Smart Talk", icon: "sparkles.rectangle.stack.fill",
                             detail: "듣고 번역 + 대답할 말 추천", color: Color.pink)
                        chatAppCard
                        card(.photo, title: "사진 번역", icon: "camera.viewfinder",
                             detail: "메뉴판·표지판을 찍어서 번역", color: Color.orange)
                        card(.settings, title: "설정", icon: "gearshape.fill",
                             detail: "언어, 번역 엔진, API 키", color: Color.gray)
                    }
                    languageSummary
                }
                .padding(20)
            }
            .background(Color(.systemGroupedBackground))
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .interpreter: InterpreterView(vm: interpreter)
                case .conversation: ConversationView(vm: conversation)
                case .smartTalk: SmartTalkView(vm: smartTalk)
                case .photo: PhotoTranslateView()
                case .settings: SettingsView()
                case .chat: ChatView(vm: chat)
                }
            }
        }
        .tint(Color.purple)
        // 앱을 닫거나 홈 화면으로 나가면 마이크·읽기 모두 끔
        .onChange(of: scenePhase) {
            if scenePhase == .background || scenePhase == .inactive {
                if scenePhase == .background { releaseAudio() }
            }
        }
        .sheet(item: $webURL) { item in
            SafariView(url: item.url).ignoresSafeArea()
        }
    }

    /// 마이크·스피커를 모두 놓아서 다른 앱(Gemini 음성 모드 등)이 바로 쓸 수 있게 함
    private func releaseAudio() {
        // 🎧 내부 소리 통역 중이면 유튜브로 가도 계속 들어야 함 (여기서 끄는 바람에 PiP가 사라졌음)
        if interpreter.isRunning && interpreter.internalMode { return }
        // 음성 메시지 듣기 중이면 채팅 앱으로 가도 계속 들어야 함
        if VoiceMessage.shared.running { return }
        interpreter.stop()
        conversation.cancelListening()
        smartTalk.cancelListening()
        smartTalk.stopPlayback()
        chat.stopListening()
        Speaker.shared.stop()
        let s = AVAudioSession.sharedInstance()
        try? s.overrideOutputAudioPort(.none)
        try? s.setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 1) 앱 전용 주소  2) 유니버설 링크  3) 앱이 없으면 앱 안 웹
    private func openChatApp(_ app: ChatApp) {
        releaseAudio()
        Task { @MainActor in
            for scheme in app.appSchemes {
                if let url = URL(string: scheme), await UIApplication.shared.open(url) { return }
            }
            if await UIApplication.shared.open(app.url, options: [.universalLinksOnly: true]) { return }
            webURL = ExternalAIBar.IdentifiableURL(url: app.url)
        }
    }

    /// AI 대화: 설정에서 고른 앱(Claude/ChatGPT/Gemini/DeepSeek)을 바로 열기
    private var chatAppCard: some View {
        Button {
            openChatApp(settings.chatApp)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.title2)
                    .foregroundStyle(Color.white)
                    .frame(width: 50, height: 50)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.blue.gradient))
                Spacer(minLength: 0)
                Text("My AI").font(.headline).foregroundStyle(Color.primary)
                HStack(spacing: 3) {
                    Text("\(settings.chatApp.title) 앱 열기")
                    Image(systemName: "arrow.up.forward.app")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 160, alignment: .topLeading)
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground)))
        }
        .buttonStyle(.plain)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image("Logo")
                .resizable()
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("Morago").font(.title.bold())
                Text("동시통역 · 사진 번역 · My AI").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.top, 12)
    }

    private func card(_ route: Route, title: String, icon: String, detail: String, color: Color) -> some View {
        NavigationLink(value: route) {
            VStack(alignment: .leading, spacing: 10) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundStyle(Color.white)
                    .frame(width: 50, height: 50)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(color.gradient))
                Spacer(minLength: 0)
                Text(title).font(.headline).foregroundStyle(Color.primary)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, minHeight: 160, alignment: .topLeading)
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground)))
        }
        .buttonStyle(.plain)
    }

    private var languageSummary: some View {
        HStack {
            Image(systemName: "globe")
            Text("\(settings.theirLang.name) → \(settings.myLang.name)")
            Spacer()
            Text("번역: \(settings.aiRefine ? "애플+" + settings.refineEngine.shortTitle : "애플")  ·  My AI: \(settings.chatApp.title)")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }
}
