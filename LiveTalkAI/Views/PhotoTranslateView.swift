import SwiftUI
import UIKit
import PhotosUI
import VisionKit
import Translation
import UniformTypeIdentifiers

// MARK: - 사진 번역 로직 (찍은 사진·앨범·파일·문서 스캔)

@MainActor
final class PhotoTranslateViewModel: ObservableObject {
    struct Page: Identifiable {
        let id = UUID()
        let image: UIImage
        let cgImage: CGImage
        var size: CGSize { CGSize(width: cgImage.width, height: cgImage.height) }
        var blocks: [TextBlock] = []
        var status = "글자 읽는 중…"
    }

    @Published var pages: [Page] = []
    @Published var pageIndex = 0

    var isShowingResult: Bool { !pages.isEmpty }

    func reset() {
        pages = []
        pageIndex = 0
    }

    /// 카메라 화면에서 찍은 사진 (이미 세로 방향)
    func addCaptured(_ cg: CGImage) {
        add(pagesFrom: [(UIImage(cgImage: cg), cg)])
    }

    /// 앨범·파일·문서 스캔 사진
    func add(images: [UIImage]) {
        let list: [(UIImage, CGImage)] = images.compactMap { img in
            let n = ImageTools.normalized(img, maxSide: 2400)
            guard let cg = n.cgImage else { return nil }
            return (n, cg)
        }
        add(pagesFrom: list)
    }

    private func add(pagesFrom list: [(UIImage, CGImage)]) {
        guard !list.isEmpty else { return }
        pages = list.map { Page(image: $0.0, cgImage: $0.1) }
        pageIndex = 0
        for p in pages { process(p.id) }
    }

    private func process(_ id: UUID) {
        guard let page = pages.first(where: { $0.id == id }) else { return }
        Task {
            var blocks = await TextScanner.blocks(in: page.cgImage, fast: false)
            TextScanner.applyColors(&blocks, image: page.cgImage)
            update(id) {
                $0.blocks = blocks
                $0.status = blocks.isEmpty ? "사진에서 글자를 찾지 못했습니다." : "번역 중…"
            }
            await translate(id)
        }
    }

    private func translate(_ id: UUID) async {
        guard let page = pages.first(where: { $0.id == id }), !page.blocks.isEmpty else { return }
        let s = AppSettings.shared
        let target = s.photoTargetLang
        // 원문 언어: 직접 고른 언어, 또는 사진 전체 글자로 알아냄
        let source: Lang
        if let chosen = s.photoSourceLang {
            source = chosen
        } else if let found = LanguageDetect.detect(page.blocks.map { $0.text }.joined(separator: " ")) {
            source = found
            s.photoDetectedLangID = found.id
        } else {
            update(id) { $0.status = "글자의 언어를 알아볼 수 없습니다. 아래에서 '사진 속 언어'를 직접 고르세요." }
            return
        }
        if source.id == target.id {
            update(id) { $0.status = "이미 \(target.name)입니다. 번역할 언어를 바꿔 보세요." }
            return
        }
        let appleReady = await AppleTranslator.photo.ensurePhotoLanguages(source: source.translationCode, target: target.translationCode)
        if !appleReady && TranslationService.activeAIEngine == nil {
            update(id) { $0.status = "\(source.name) → \(target.name) 언어팩이 없습니다. 아이폰 설정 → 앱 → 번역에서 내려받거나 AI 번역을 켜세요." }
            return
        }
        var failed = 0, tried = 0
        for b in page.blocks {
            // 글자가 거의 없거나 이미 번역할 언어인 줄은 그대로 둠
            if LanguageDetect.letterCount(b.text) < 2 { continue }
            if let own = LanguageDetect.detect(b.text, minConfidence: 0.8), own.id == target.id { continue }
            tried += 1
            do {
                let t = try await TranslationService.translatePhoto(b.text, source: source, target: target, appleReady: appleReady)
                update(id) { p in
                    if let i = p.blocks.firstIndex(where: { $0.id == b.id }) { p.blocks[i].translated = t }
                }
            } catch {
                failed += 1
            }
        }
        let allFailed = tried > 0 && failed == tried
        let detected = s.photoSourceLang == nil
        update(id) {
            $0.status = allFailed
                ? "번역하지 못했습니다. \(source.name) → \(target.name) 언어팩이 있는지 확인하세요."
                : (detected ? "" : "")
        }
    }

    /// 언어를 바꾸면 다시 번역
    func retranslateAll() {
        for i in pages.indices {
            for j in pages[i].blocks.indices { pages[i].blocks[j].translated = nil }
            if !pages[i].blocks.isEmpty { pages[i].status = "번역 중…" }
            let id = pages[i].id
            Task { await translate(id) }
        }
    }

    private func update(_ id: UUID, _ change: (inout Page) -> Void) {
        if let i = pages.firstIndex(where: { $0.id == id }) { change(&pages[i]) }
    }

    var allText: String {
        pages.flatMap { $0.blocks }.map { "\($0.text)\n→ \($0.translated ?? "")" }.joined(separator: "\n\n")
    }

    var translatedText: String {
        pages.flatMap { $0.blocks }.compactMap { $0.translated }.joined(separator: "\n")
    }
}

// MARK: - 사진 번역 화면 (카메라 실시간 번역 + 찍기·앨범·파일·문서 스캔)

struct PhotoTranslateView: View {
    @EnvironmentObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @StateObject private var vm = PhotoTranslateViewModel()
    @StateObject private var camera = CameraModel()
    @ObservedObject private var photoTranslator = AppleTranslator.photo

    @State private var showOriginal = false
    @State private var showPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFiles = false
    @State private var showScanner = false
    @State private var showText = false
    @State private var toastText: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if vm.isShowingResult {
                resultView
            } else {
                liveCameraView
            }
            VStack(spacing: 0) {
                topBar
                Spacer()
                languageBar
                controls
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .translationTask(photoTranslator.configuration) { session in
            await AppleTranslator.photo.run(session: session)
        }
        .onAppear {
            settings.syncPhotoTranslator()
            camera.start()
        }
        .onDisappear { camera.stop() }
        .onChange(of: vm.isShowingResult) {
            if vm.isShowingResult { camera.stop() } else { camera.start() }
        }
        .onChange(of: settings.photoSourceLangID) { languageChanged() }
        .onChange(of: settings.photoTargetLangID) { languageChanged() }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: 10, matching: .images)
        .onChange(of: photoItems) {
            let picked = photoItems
            guard !picked.isEmpty else { return }
            photoItems = []
            Task {
                var images: [UIImage] = []
                for item in picked {
                    if let d = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: d) {
                        images.append(img)
                    }
                }
                vm.add(images: images)
            }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            var images: [UIImage] = []
            for url in urls.prefix(10) {
                let ok = url.startAccessingSecurityScopedResource()
                defer { if ok { url.stopAccessingSecurityScopedResource() } }
                if let d = try? Data(contentsOf: url), let img = UIImage(data: d) { images.append(img) }
            }
            vm.add(images: images)
        }
        .fullScreenCover(isPresented: $showScanner) {
            DocumentScanner { images in vm.add(images: images) }
                .ignoresSafeArea()
        }
        .sheet(isPresented: $showText) { textSheet }
        .overlay(alignment: .top) {
            if let toastText {
                Text(toastText)
                    .font(.caption)
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.black.opacity(0.75)))
                    .padding(.top, 60)
                    .transition(.opacity)
            }
        }
    }

    private func languageChanged() {
        if settings.photoSourceLangID != "auto" { settings.photoDetectedLangID = nil }
        // 번역 세션이 새 언어로 바뀔 시간을 조금 준 뒤 다시 번역
        camera.clearCache()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { vm.retranslateAll() }
    }

    // MARK: 실시간 카메라

    private var liveCameraView: some View {
        GeometryReader { geo in
            ZStack {
                CameraPreview(session: camera.session, angle: camera.rotationAngle)
                if camera.liveEnabled {
                    let frame = TextScanner.displayFrame(imageSize: camera.liveImageSize, in: geo.size, fill: true)
                    ForEach(camera.liveBlocks) { b in
                        if let t = b.translated {
                            overlayLabel(t, block: b, frame: frame,
                                         background: Color.white.opacity(0.88), foreground: Color.black)
                        }
                    }
                }
                if camera.permissionDenied {
                    Text("카메라 권한이 필요합니다.\n아이폰 설정 → Morago → 카메라를 켜 주세요.\n앨범·파일 사진은 아래 버튼으로 번역할 수 있습니다.")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Color.white)
                        .padding()
                }
            }
            .onChange(of: geo.size) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { camera.updateRotation() }
            }
        }
        .ignoresSafeArea()
        .onAppear { camera.updateRotation() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { camera.updateRotation() }
        }
    }

    // MARK: 찍은 사진·고른 사진 결과

    private var resultView: some View {
        TabView(selection: $vm.pageIndex) {
            ForEach(Array(vm.pages.enumerated()), id: \.element.id) { index, page in
                pageView(page).tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: vm.pages.count > 1 ? .automatic : .never))
        .ignoresSafeArea()
    }

    private func pageView(_ page: PhotoTranslateViewModel.Page) -> some View {
        GeometryReader { geo in
            let frame = TextScanner.displayFrame(imageSize: page.size, in: geo.size, fill: false)
            ZStack(alignment: .topLeading) {
                Image(uiImage: page.image)
                    .resizable()
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
                if !showOriginal {
                    ForEach(page.blocks) { b in
                        if let t = b.translated {
                            overlayLabel(t, block: b, frame: frame,
                                         background: Color(b.background),
                                         foreground: b.darkText ? Color.black : Color.white)
                        }
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            // 길게 누르는 동안 원문 보기
            .onLongPressGesture(minimumDuration: 0.2, pressing: { pressing in
                showOriginal = pressing
            }, perform: {})
        }
        .overlay(alignment: .center) {
            if !page.status.isEmpty {
                HStack(spacing: 8) {
                    if page.status.hasSuffix("…") { ProgressView().tint(Color.white) }
                    Text(page.status).font(.footnote).foregroundStyle(Color.white)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.black.opacity(0.6)))
            }
        }
    }

    /// 글자 자리에 번역문 덮기
    private func overlayLabel(_ text: String, block b: TextBlock, frame: CGRect,
                              background: Color, foreground: Color) -> some View {
        let r = TextScanner.viewRect(b.rect, frame: frame)
        let lineHeight = r.height / CGFloat(max(1, b.lineCount))
        return Text(text)
            .font(.system(size: max(9, lineHeight * 0.78), weight: .medium))
            .minimumScaleFactor(0.25)
            .lineLimit(max(1, b.lineCount + 1))
            .foregroundStyle(foreground)
            .padding(.horizontal, 2)
            .frame(width: max(r.width, 24), height: max(r.height, 12), alignment: .leading)
            .background(background)
            .rotationEffect(.radians(b.angle))
            .position(x: r.midX, y: r.midY)
    }

    // MARK: 위쪽 / 아래쪽

    private var topBar: some View {
        HStack {
            Button {
                if vm.isShowingResult { vm.reset() } else { dismiss() }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.title2.weight(.medium))
                    .foregroundStyle(Color.white)
                    .frame(width: 44, height: 44)
                    .shadow(radius: 3)
            }
            Spacer()
            aiButton
            if vm.isShowingResult {
                Text("길게 누르면 원문")
                    .font(.caption)
                    .foregroundStyle(Color.white.opacity(0.85))
                    .shadow(radius: 3)
            } else {
                Button {
                    camera.liveEnabled.toggle()
                    if !camera.liveEnabled { camera.liveBlocks = [] }
                } label: {
                    Image(systemName: camera.liveEnabled ? "text.viewfinder" : "eye.slash")
                        .font(.title3)
                        .foregroundStyle(Color.white)
                        .frame(width: 44, height: 44)
                        .shadow(radius: 3)
                }
            }
        }
        .padding(.horizontal, 12)
    }

    /// AI 번역 켜기/끄기 (찍은 사진·고른 사진에 적용, 실시간 카메라는 무료 애플 번역)
    private var aiButton: some View {
        Button {
            if settings.aiRefine {
                settings.aiRefine = false
                showToast("AI 번역 끔 · 애플 번역(무료)")
            } else if !KeychainStore.hasKey(settings.refineEngine) {
                showToast("설정 → AI 번역에서 \(settings.refineEngine.shortTitle) API 키를 넣어 주세요")
            } else {
                settings.aiRefine = true
                showToast("AI 번역 켬 · \(settings.refineEngine.shortTitle) (찍은 사진에 적용)")
            }
            if vm.isShowingResult {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { vm.retranslateAll() }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "sparkles").font(.system(size: 12))
                Text("AI").font(.system(size: 13, weight: .bold))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(settings.aiRefine ? Color.purple : Color.black.opacity(0.45)))
            .foregroundStyle(Color.white)
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toastText = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            withAnimation { if toastText == text { toastText = nil } }
        }
    }

    private var languageBar: some View {
        HStack {
            Menu {
                Picker("사진 속 언어", selection: $settings.photoSourceLangID) {
                    Text("자동 감지").tag("auto")
                    ForEach(Lang.all) { l in Text(l.name).tag(l.id) }
                }
            } label: {
                langLabel(settings.photoSourceLang?.name
                          ?? settings.photoDetectedLang.map { "\($0.name) (자동)" }
                          ?? "자동 감지")
            }
            .frame(maxWidth: .infinity)

            Button {
                if settings.photoSourceLangID != "auto" {
                    let s = settings.photoSourceLangID
                    settings.photoSourceLangID = settings.photoTargetLangID
                    settings.photoTargetLangID = s
                }
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .foregroundStyle(settings.photoSourceLangID == "auto" ? Color.gray : Color.white)
            }

            Menu {
                Picker("번역할 언어", selection: $settings.photoTargetLangID) {
                    ForEach(Lang.all) { l in Text(l.name).tag(l.id) }
                }
            } label: {
                langLabel(settings.photoTargetLang.name)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 12)
        .background(Color.black.opacity(0.55))
    }

    private func langLabel(_ name: String) -> some View {
        HStack(spacing: 6) {
            Text(name).font(.headline.weight(.regular))
            Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(Color.white)
    }

    private var controls: some View {
        HStack {
            // 앨범·파일·문서 스캔
            Menu {
                Button { showPhotos = true } label: { Label("앨범에서 선택", systemImage: "photo.on.rectangle") }
                Button { showFiles = true } label: { Label("파일에서 가져오기", systemImage: "folder") }
                Button { showScanner = true } label: { Label("문서 스캔", systemImage: "doc.viewfinder") }
                    .disabled(!VNDocumentCameraViewController.isSupported)
            } label: {
                Image(systemName: "photo")
                    .font(.title2)
                    .foregroundStyle(Color.white)
                    .frame(width: 56, height: 56)
            }
            .frame(maxWidth: .infinity)

            // 찍기 / 다시 찍기
            Button {
                if vm.isShowingResult {
                    vm.reset()
                } else if let cg = camera.currentFrame() {
                    vm.addCaptured(cg)
                }
            } label: {
                ZStack {
                    Circle().fill(Color.white).frame(width: 70, height: 70)
                    if vm.isShowingResult {
                        Image(systemName: "arrow.triangle.2.circlepath.camera")
                            .font(.title2)
                            .foregroundStyle(Color.black)
                    } else {
                        Circle().stroke(Color.black, lineWidth: 2).frame(width: 60, height: 60)
                    }
                }
            }
            .frame(maxWidth: .infinity)

            // 전체 글자 보기
            Button { showText = true } label: {
                Image(systemName: "text.alignleft")
                    .font(.title2)
                    .foregroundStyle(vm.isShowingResult ? Color.white : Color.clear)
                    .frame(width: 56, height: 56)
            }
            .disabled(!vm.isShowingResult)
            .frame(maxWidth: .infinity)
        }
        .padding(.top, 14)
        .padding(.bottom, 20)
        .background(Color.black)
    }

    // MARK: 전체 글자 (원문 + 번역)

    private var textSheet: some View {
        NavigationStack {
            List {
                ForEach(Array(vm.pages.enumerated()), id: \.element.id) { index, page in
                    Section(vm.pages.count > 1 ? "\(index + 1)쪽" : "인식한 글자") {
                        ForEach(page.blocks) { b in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(b.translated ?? "번역 중…").font(.body.weight(.medium))
                                Text(b.text).font(.caption).foregroundStyle(.secondary)
                            }
                            .textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("전체 글자")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("닫기") { showText = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            UIPasteboard.general.string = vm.translatedText
                        } label: { Label("번역만 복사", systemImage: "doc.on.doc") }
                        Button {
                            UIPasteboard.general.string = vm.allText
                        } label: { Label("원문+번역 복사", systemImage: "doc.on.doc.fill") }
                        ShareLink(item: vm.allText) { Label("공유", systemImage: "square.and.arrow.up") }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
        }
    }
}

// MARK: - 문서 스캔 (아이폰 기본 스캐너: 자동으로 테두리를 잡아 반듯하게 펴 줌)

struct DocumentScanner: UIViewControllerRepresentable {
    var onScan: ([UIImage]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let vc = VNDocumentCameraViewController()
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        let parent: DocumentScanner
        init(_ parent: DocumentScanner) { self.parent = parent }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController,
                                          didFinishWith scan: VNDocumentCameraScan) {
            let images = (0..<scan.pageCount).map { scan.imageOfPage(at: $0) }
            parent.dismiss()
            parent.onScan(images)
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            parent.dismiss()
        }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController,
                                          didFailWithError error: Error) {
            parent.dismiss()
        }
    }
}
