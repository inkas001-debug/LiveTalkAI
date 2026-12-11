import SwiftUI
import UIKit
import SafariServices

/// 구독 중인 Claude / Gemini 앱을 바로 여는 버튼 (API 요금 없음)
struct ExternalAIBar: View {
    /// 열기 전에 복사해 둘 글 (입력창 내용)
    var textToCopy: String

    @State private var webURL: IdentifiableURL?
    @State private var toast: String?

    struct IdentifiableURL: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Text("구독 앱으로")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                appButton(title: "Claude 앱", color: Color(red: 0.85, green: 0.47, blue: 0.34),
                          url: "https://claude.ai/new")
                appButton(title: "Gemini 앱", color: Color.blue,
                          url: "https://gemini.google.com/app")
                Spacer(minLength: 0)
            }
            if let toast {
                Text(toast)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
        .sheet(item: $webURL) { item in
            SafariView(url: item.url).ignoresSafeArea()
        }
    }

    private func appButton(title: String, color: Color, url: String) -> some View {
        Button {
            open(url)
        } label: {
            HStack(spacing: 4) {
                Text(title).font(.footnote.weight(.semibold))
                Image(systemName: "arrow.up.forward.app").font(.system(size: 11))
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(color))
        }
    }

    private func open(_ string: String) {
        guard let url = URL(string: string) else { return }
        let text = textToCopy.trimmed
        if !text.isEmpty {
            UIPasteboard.general.string = text
            showToast("입력한 글을 복사했습니다. 열린 앱에서 붙여넣기 하세요.")
        }
        // 앱이 깔려 있으면 앱으로, 없으면 이 앱 안에서 웹으로
        UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { opened in
            if !opened { webURL = IdentifiableURL(url: url) }
        }
    }

    private func showToast(_ message: String) {
        withAnimation { toast = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            withAnimation { toast = nil }
        }
    }
}

/// 앱 안의 사파리 창 (사파리 로그인 상태 공유)
struct SafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
