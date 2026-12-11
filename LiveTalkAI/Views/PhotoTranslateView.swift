import SwiftUI
import UIKit
import Translation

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
            update(id) { $0.original = text }
            await translate(id, text: text)
        }
    }

    private func translate(_ id: UUID, text: String) async {
        let s = AppSettings.shared
        update(id) {
            $0.translated = ""
            $0.status = "\(s.photoTargetLang.name)로 번역 중…"
        }
        do {
            let r = try await TranslationService.translatePhoto(text, source: s.photoSourceLang, target: s.photoTargetLang)
            update(id) {
                $0.translated = r
                $0.status = ""
            }
        } catch {
            update(id) { $0.status = "⚠️ " + error.localizedDescription }
        }
    }

    /// 언어를 바꾸면 이미 넣은 사진도 다시 번역
    func retranslateAll() {
        for item in items where !item.original.isEmpty {
            let id = item.id, text = item.original
            Task { await translate(id, text: text) }
        }
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        if let i = items.firstIndex(where: { $0.id == id }) { change(&items[i]) }
    }
}

struct PhotoTranslateView: View {
    @EnvironmentObject var settings: AppSettings
    @StateObject private var vm = PhotoTranslateViewModel()
    @ObservedObject private var photoTranslator = AppleTranslator.photo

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
                languageBar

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
        .translationTask(photoTranslator.configuration) { session in
            await AppleTranslator.photo.run(session: session)
        }
        .onAppear { settings.syncPhotoTranslator() }
        // 번역 세션이 새 언어로 바뀔 시간을 조금 준 뒤 다시 번역
        .onChange(of: settings.photoSourceLangID) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { vm.retranslateAll() }
        }
        .onChange(of: settings.photoTargetLangID) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { vm.retranslateAll() }
        }
    }

    // 원문 언어(자동 감지) → 번역할 언어
    private var languageBar: some View {
        HStack(spacing: 10) {
            Menu {
                Picker("사진 속 언어", selection: $settings.photoSourceLangID) {
                    Text("자동 감지").tag("auto")
                    ForEach(Lang.all) { l in Text(l.name).tag(l.id) }
                }
            } label: {
                langChip(title: "사진 속 언어", value: settings.photoSourceLang?.name ?? "자동 감지")
            }
            Image(systemName: "arrow.right")
                .foregroundStyle(Color.orange)
            Menu {
                Picker("번역할 언어", selection: $settings.photoTargetLangID) {
                    ForEach(Lang.all) { l in Text(l.name).tag(l.id) }
                }
            } label: {
                langChip(title: "번역할 언어", value: settings.photoTargetLang.name)
            }
        }
    }

    private func langChip(title: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Text(value).font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
    }
}
