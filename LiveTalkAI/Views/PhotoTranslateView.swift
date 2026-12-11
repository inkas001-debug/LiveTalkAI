import SwiftUI
import UIKit

/// 사진 번역: 촬영 / 앨범 / 파일 → 글자 인식 → 내 언어로 번역
@MainActor
final class PhotoTranslateViewModel: ObservableObject {
    struct Item: Identifiable {
        let id = UUID()
        let image: UIImage
        var original = ""
        var translated = ""
        var status = "글자 인식 중…"
    }

    @Published var items: [Item] = []

    func add(_ images: [UIImage]) {
        for img in images {
            let item = Item(image: img)
            items.insert(item, at: 0)
            process(item.id, image: img)
        }
    }

    private func process(_ id: UUID, image: UIImage) {
        let s = AppSettings.shared
        Task {
            let text = await ImageTools.recognizeText(in: image)
            guard !text.trimmed.isEmpty else {
                update(id) { $0.status = "사진에서 글자를 찾지 못했습니다." }
                return
            }
            update(id) {
                $0.original = text
                $0.status = "번역 중…"
            }
            do {
                let r = try await TranslationService.translate(text, from: s.theirLang, to: s.myLang,
                                                               forward: true, detectSource: true)
                update(id) {
                    $0.translated = r
                    $0.status = ""
                }
            } catch {
                update(id) { $0.status = "⚠️ " + error.localizedDescription }
            }
        }
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        if let i = items.firstIndex(where: { $0.id == id }) { change(&items[i]) }
    }
}

struct PhotoTranslateView: View {
    @EnvironmentObject var settings: AppSettings
    @StateObject private var vm = PhotoTranslateViewModel()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                AttachButton(onImages: { vm.add($0) }) {
                    HStack(spacing: 10) {
                        Image(systemName: "camera.fill")
                        Text("사진 찍기 / 사진 선택").bold()
                    }
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(RoundedRectangle(cornerRadius: 16).fill(Color.orange.gradient))
                }
                Text("\(settings.theirLang.name) 등 사진 속 글자 → \(settings.myLang.name)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                if vm.items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.text.viewfinder")
                            .font(.system(size: 52))
                            .foregroundStyle(.secondary)
                        Text("메뉴판, 표지판, 안내문을 찍거나\n앨범·파일에서 사진을 고르세요.")
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 50)
                }

                ForEach(vm.items) { item in
                    VStack(alignment: .leading, spacing: 10) {
                        Image(uiImage: item.image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 260)
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        if !item.translated.isEmpty {
                            Text(item.translated)
                                .font(.body.weight(.medium))
                                .textSelection(.enabled)
                        }
                        if !item.status.isEmpty {
                            Text(item.status).font(.footnote).foregroundStyle(.secondary)
                        }
                        if !item.original.isEmpty {
                            Text(item.original)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemGroupedBackground)))
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("사진 번역")
        .navigationBarTitleDisplayMode(.inline)
    }
}
