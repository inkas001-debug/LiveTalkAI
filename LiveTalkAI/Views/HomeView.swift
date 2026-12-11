import SwiftUI
import UIKit

/// 메인 화면: 통역 / AI 대화 / 사진 번역 / 설정
struct HomeView: View {
    @EnvironmentObject var settings: AppSettings
    @StateObject private var interpreter = InterpreterViewModel()
    @StateObject private var chat = ChatViewModel()

    enum Route: Hashable {
        case interpreter, chat, photo, settings
    }

    private let columns = [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    LazyVGrid(columns: columns, spacing: 14) {
                        card(.interpreter, title: "동시통역", icon: "waveform",
                             detail: "들리는 말을 실시간 자막과 번역으로", color: Color.purple)
                        card(.chat, title: "AI 대화", icon: "bubble.left.and.bubble.right.fill",
                             detail: "음성·사진으로 AI에게 질문", color: Color.blue)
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
                case .chat: ChatView(vm: chat)
                case .photo: PhotoTranslateView()
                case .settings: SettingsView()
                }
            }
        }
        .tint(Color.purple)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image("Logo")
                .resizable()
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("LiveTalk AI").font(.title.bold())
                Text("동시통역 · AI 대화").font(.subheadline).foregroundStyle(.secondary)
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
            Text("번역: \(settings.translateEngine.shortTitle)  ·  대화: \(settings.chatEngine.shortTitle)")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
    }
}
