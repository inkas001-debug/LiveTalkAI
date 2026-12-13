import SwiftUI
import UIKit
import AVFoundation
import Translation

// MARK: - 대화 기록

struct ConvMessage: Identifiable, Codable, Equatable {
    var id = UUID()
    /// true: 내 언어로 말함(오른쪽) / false: 상대 언어로 말함(왼쪽)
    var mine: Bool
    var original: String
    var translated: String
    /// 번역 음성 언어 (다시 듣기용)
    var speakLang: String
    var date = Date()
}

// MARK: - 대화 번역 로직

@MainActor
final class ConversationViewModel: ObservableObject {
    enum Side { case their, mine }

    @Published var messages: [ConvMessage] = [] { didSet { save() } }
    @Published var listening: Side?
    @Published var livePartial = ""
    @Published var speakingID: UUID?
    @Published var errorMessage: String?
    @Published var missingPackFor: Side?
    /// 말소리 크기 느낌 (0~1, 물결 애니메이션용)
    @Published var voiceLevel: Double = 0
    // 지우기 모드
    @Published var selecting = false
    @Published var selected: Set<UUID> = []

    private let settings = AppSettings.shared
    private let legacy = SpeechStreamer()
    private var modern: Transcribing?
    private var streamer: Transcribing
    private var committed = ""
    private var lastActivity = Date()
    private var heardSomething = false
    private var silenceTimer: Timer?
    private var speakObserver: NSObjectProtocol?

    private static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("conversation.json")
    }

    init() {
        streamer = legacy
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) { modern = AnalyzerStreamer() }
        #endif
        wire(legacy)
        if let m = modern { wire(m) }
        if let data = try? Data(contentsOf: Self.fileURL),
           let saved = try? JSONDecoder().decode([ConvMessage].self, from: data) {
            messages = saved
        }
        speakObserver = NotificationCenter.default.addObserver(
            forName: .speakingLineChanged, object: nil, queue: .main
        ) { [weak self] note in
            let id = note.object as? UUID
            MainActor.assumeIsolated {
                guard let self else { return }
                if id == nil || self.messages.contains(where: { $0.id == id }) { self.speakingID = id }
            }
        }
    }

    private func wire(_ t: Transcribing) {
        t.onPartial = { [weak self] text in
            MainActor.assumeIsolated { self?.partialChanged(text) }
        }
        t.onFinal = { [weak self] text, _ in
            MainActor.assumeIsolated { self?.finalReceived(text) }
        }
        t.onSegmentEnd = nil
        t.onError = { [weak self] msg in
            MainActor.assumeIsolated { self?.errorMessage = msg }
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(messages) {
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }

    // MARK: 듣기

    func toggle(_ side: Side) {
        if listening == side {
            finishListening()
        } else {
            if listening != nil { cancelListening() }
            Task { await startListening(side) }
        }
    }

    private func startListening(_ side: Side) async {
        errorMessage = nil
        guard await Permissions.requestMicAndSpeech() else {
            errorMessage = "마이크와 음성인식 권한을 허용해 주세요. (아이폰 설정 → Morago)"
            return
        }
        // 번역 언어팩 확인 (AI 번역을 쓰면 없어도 진행)
        let from = side == .mine ? settings.convMyLang : settings.convTheirLang
        let to = side == .mine ? settings.convTheirLang : settings.convMyLang
        if TranslationService.activeAIEngine == nil {
            let state = await OfflineStatus.translation(from: from, to: to)
            if state == .needsDownload { missingPackFor = side; return }
            if state == .unsupported {
                errorMessage = "\(from.name) → \(to.name) 번역은 애플 번역이 지원하지 않습니다."
                return
            }
        }
        AudioOwner.claim { [weak self] in
            MainActor.assumeIsolated { self?.cancelListening() }
        }
        Speaker.shared.stop()
        do {
            try Self.configureSpeakerSession()
            committed = ""
            livePartial = ""
            heardSomething = false
            lastActivity = Date()
            if let m = modern {
                streamer = m
                m.smartSplit = false
                do {
                    try await m.start(localeID: from.speechLocale, onDevice: true)
                } catch {
                    m.stop()
                    streamer = legacy
                    legacy.silenceInterval = 1.2
                    try await legacy.start(localeID: from.speechLocale, onDevice: false)
                }
            } else {
                streamer = legacy
                legacy.silenceInterval = 1.2
                try await legacy.start(localeID: from.speechLocale, onDevice: false)
            }
            listening = side
            startSilenceTimer()
        } catch {
            errorMessage = error.localizedDescription
            streamer.stop()
        }
    }

    /// 말이 끝남 → 말풍선 만들고 번역·읽기
    func finishListening() {
        guard let side = listening else { return }
        streamer.flushNow()
        streamer.stop()
        stopSilenceTimer()
        listening = nil
        let text = committed.trimmed
        committed = ""
        livePartial = ""
        guard !text.isEmpty else { return }
        addMessage(text, side: side)
    }

    /// 아무것도 남기지 않고 듣기 중지 (뒤로가기·앱 닫기)
    func cancelListening() {
        guard listening != nil else { return }
        streamer.stop()
        stopSilenceTimer()
        listening = nil
        committed = ""
        livePartial = ""
    }

    private func partialChanged(_ text: String) {
        guard listening != nil else { return }
        let live = text.trimmed
        livePartial = [committed.trimmed, live].filter { !$0.isEmpty }.joined(separator: " ")
        if !live.isEmpty {
            heardSomething = true
            lastActivity = Date()
            voiceLevel = 1
        }
    }

    private func finalReceived(_ text: String) {
        guard listening != nil else { return }
        committed = [committed.trimmed, text.trimmed].filter { !$0.isEmpty }.joined(separator: " ")
        livePartial = committed
        heardSomething = true
        lastActivity = Date()
    }

    // 1.5초 조용하면 자동으로 끝, 8초 동안 아무 말이 없으면 취소
    private func startSilenceTimer() {
        stopSilenceTimer()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.listening != nil else { return }
                self.voiceLevel = max(0, self.voiceLevel - 0.12)
                let idle = Date().timeIntervalSince(self.lastActivity)
                if self.heardSomething && idle > 1.5 {
                    self.finishListening()
                } else if !self.heardSomething && idle > 8 {
                    self.cancelListening()
                }
            }
        }
    }

    private func stopSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = nil
    }

    // MARK: 번역·읽기

    private func addMessage(_ text: String, side: Side) {
        let mine = side == .mine
        let from = mine ? settings.convMyLang : settings.convTheirLang
        let to = mine ? settings.convTheirLang : settings.convMyLang
        let msg = ConvMessage(mine: mine, original: text, translated: "번역 중…", speakLang: to.ttsCode)
        messages.append(msg)
        let id = msg.id
        let context = messages.suffix(5).filter { $0.id != id }.map { $0.original }
        Task {
            let result = await translate(text, from: from, to: to, forward: !mine, context: context)
            if let i = messages.firstIndex(where: { $0.id == id }) {
                messages[i].translated = result ?? "⚠️ 번역하지 못했습니다."
            }
            if let result { speak(id: id, text: result, lang: to.ttsCode) }
        }
    }

    private func translate(_ text: String, from: Lang, to: Lang, forward: Bool, context: [String]) async -> String? {
        if from.id == to.id { return text }
        if let engine = TranslationService.activeAIEngine {
            let task = Task {
                try await TranslationService.aiTranslate(text, from: from, to: to, context: context, engine: engine)
            }
            if let ai = await TranslationService.result(of: task, within: 6) { return ai }
        }
        let t = forward ? AppleTranslator.convForward : AppleTranslator.convReverse
        return try? await t.translate(text)
    }

    /// 아이폰 스피커로 읽기 (이어폰이 있어도 스피커)
    func speak(id: UUID, text: String, lang: String) {
        guard listening == nil else { return }
        try? Self.configureSpeakerSession()
        Speaker.shared.stop()
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
        // 대화 번역은 빨리 읽기 없이 설정 속도 그대로
        Speaker.shared.enqueue(text, lang: lang, baseRate: settings.speechRate, id: id, adaptive: false)
    }

    func replay(_ m: ConvMessage) {
        guard !m.translated.hasPrefix("⚠️"), m.translated != "번역 중…" else { return }
        speak(id: m.id, text: m.translated, lang: m.speakLang)
    }

    /// 아이폰 마이크 + 아이폰 스피커만 사용 (블루투스 이어폰 사용 안 함)
    static func configureSpeakerSession() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try s.setActive(true)
        if let mic = (s.availableInputs ?? []).first(where: { $0.portType == .builtInMic }) {
            try? s.setPreferredInput(mic)
        }
        try? s.overrideOutputAudioPort(.speaker)
    }

    // MARK: 지우기

    func startSelecting() {
        Speaker.shared.stop()
        cancelListening()
        selected = []
        selecting = true
    }

    func endSelecting() {
        selecting = false
        selected = []
    }

    func toggleSelect(_ id: UUID) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    var allSelected: Bool { !messages.isEmpty && selected.count == messages.count }

    func toggleSelectAll() {
        selected = allSelected ? [] : Set(messages.map { $0.id })
    }

    func deleteSelected() {
        messages.removeAll { selected.contains($0.id) }
        selected = []
        if messages.isEmpty { selecting = false }
    }

    func delete(_ id: UUID) {
        messages.removeAll { $0.id == id }
    }
}

// MARK: - 대화 번역 화면

struct ConversationView: View {
    @EnvironmentObject var settings: AppSettings
    @ObservedObject var vm: ConversationViewModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var forward = AppleTranslator.convForward
    @ObservedObject private var reverse = AppleTranslator.convReverse

    private let pageBackground = Color(UIColor { t in
        t.userInterfaceStyle == .dark ? UIColor.systemBackground : UIColor(red: 0.965, green: 0.965, blue: 0.98, alpha: 1)
    })
    private let mineFill = Color(UIColor { t in
        t.userInterfaceStyle == .dark
            ? UIColor(red: 0.24, green: 0.2, blue: 0.36, alpha: 1)
            : UIColor(red: 0.925, green: 0.906, blue: 0.996, alpha: 1)
    })

    var body: some View {
        VStack(spacing: 0) {
            header
            languageBar
            messageList
            bottomBar
        }
        .background(pageBackground.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .translationTask(forward.configuration) { session in
            await AppleTranslator.convForward.run(session: session)
        }
        .translationTask(reverse.configuration) { session in
            await AppleTranslator.convReverse.run(session: session)
        }
        .packDownloader()
        .onAppear { settings.syncConvTranslators() }
        .overlay(alignment: .top) {
            if let toastText {
                Text(toastText)
                    .font(.caption)
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.black.opacity(0.75)))
                    .padding(.top, 50)
                    .transition(.opacity)
            }
        }
        .onDisappear {
            vm.cancelListening()
            Speaker.shared.stop()
            vm.endSelecting()
        }
        .alert("번역 언어팩이 없습니다", isPresented: Binding(
            get: { vm.missingPackFor != nil },
            set: { if !$0 { vm.missingPackFor = nil } })) {
            Button("내려받기") {
                let mine = vm.missingPackFor == .mine
                PackDownloader.shared.request(from: mine ? settings.convMyLang : settings.convTheirLang,
                                              to: mine ? settings.convTheirLang : settings.convMyLang)
                vm.missingPackFor = nil
            }
            Button("닫기", role: .cancel) { vm.missingPackFor = nil }
        } message: {
            let mine = vm.missingPackFor == .mine
            let from = mine ? settings.convMyLang : settings.convTheirLang
            let to = mine ? settings.convTheirLang : settings.convMyLang
            Text("\(from.name) → \(to.name) 번역 언어팩을 먼저 내려받아야 합니다. '내려받기'를 누르면 아이폰 다운로드 창이 뜹니다. 창이 안 뜨면 아이폰 설정 → 앱 → 번역 → 언어에서 내려받으세요.")
        }
    }

    // MARK: 위쪽

    private var header: some View {
        HStack {
            Button {
                vm.cancelListening()
                Speaker.shared.stop()
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.title2.weight(.medium))
                    .foregroundStyle(Color.primary)
                    .frame(width: 44, height: 44)
            }
            Spacer()
            Text("대화 번역").font(.system(size: 16))
            Spacer()
            aiButton
            Button {
                vm.selecting ? vm.endSelecting() : vm.startSelecting()
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.title3)
                    .foregroundStyle(Color.primary)
                    .frame(width: 44, height: 44)
            }
            .disabled(vm.messages.isEmpty && !vm.selecting)
        }
        .padding(.horizontal, 10)
    }

    @State private var toastText: String?

    /// AI 번역 켜기/끄기 (통역·사진 번역과 같은 설정)
    private var aiButton: some View {
        Button {
            if settings.aiRefine {
                settings.aiRefine = false
                showToast("AI 번역 끔 · 애플 번역(무료)")
            } else if !KeychainStore.hasKey(settings.refineEngine) {
                showToast("설정 → AI 번역에서 \(settings.refineEngine.shortTitle) API 키를 넣어 주세요")
            } else {
                settings.aiRefine = true
                showToast("AI 번역 켬 · \(settings.refineEngine.shortTitle)")
            }
        } label: {
            HStack(spacing: 2) {
                Image(systemName: "sparkles").font(.system(size: 11))
                Text("AI").font(.system(size: 12, weight: .bold))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(settings.aiRefine ? Color.purple : Color(.systemGray5)))
            .foregroundStyle(settings.aiRefine ? Color.white : Color.secondary)
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toastText = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            withAnimation { if toastText == text { toastText = nil } }
        }
    }

    private var languageBar: some View {
        HStack(spacing: 12) {
            languageChip(selection: $settings.convTheirLangID, name: settings.convTheirLang.name)
            Button {
                let t = settings.convTheirLangID
                settings.convTheirLangID = settings.convMyLangID
                settings.convMyLangID = t
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.headline)
                    .foregroundStyle(Color.purple)
                    .frame(width: 48, height: 36)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color(.systemBackground)))
            }
            .disabled(vm.listening != nil)
            languageChip(selection: $settings.convMyLangID, name: settings.convMyLang.name)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func languageChip(selection: Binding<String>, name: String) -> some View {
        Menu {
            Picker("언어", selection: selection) {
                ForEach(Lang.all) { l in Text(l.name).tag(l.id) }
            }
        } label: {
            HStack {
                Text(name).font(.system(size: 15)).foregroundStyle(Color.primary)
                Spacer()
                Image(systemName: "arrowtriangle.down.fill").font(.system(size: 10)).foregroundStyle(Color.primary)
            }
            .padding(.horizontal, 16)
            .frame(height: 38)
            .background(Capsule().fill(Color(.systemBackground)))
        }
        .disabled(vm.listening != nil)
    }

    // MARK: 말풍선

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    if vm.messages.isEmpty && vm.listening == nil {
                        VStack(spacing: 8) {
                            Image(systemName: "bubble.left.and.text.bubble.right")
                                .font(.system(size: 46))
                                .foregroundStyle(.secondary)
                            Text("말할 사람이 아래에서 자기 언어 버튼을 누르고 말하세요.\n말이 끝나면 번역해서 스피커로 읽어 줍니다.")
                                .font(.footnote)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 70)
                    }
                    ForEach(vm.messages) { m in
                        row(m).id(m.id)
                    }
                    if let side = vm.listening {
                        liveBubble(side).id("live")
                    }
                    Color.clear.frame(height: 4).id("end")
                }
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .onChange(of: vm.messages.count) { scroll(proxy) }
            .onChange(of: vm.livePartial) { scroll(proxy) }
            .onChange(of: vm.listening) { scroll(proxy) }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) }
    }

    private func row(_ m: ConvMessage) -> some View {
        HStack(alignment: .center, spacing: 10) {
            if vm.selecting {
                Image(systemName: vm.selected.contains(m.id) ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(vm.selected.contains(m.id) ? Color.purple : Color.secondary)
            }
            if m.mine { Spacer(minLength: 36) }
            if !m.mine { avatar(mine: false) }
            bubble(m)
            if m.mine { avatar(mine: true) }
            if !m.mine { Spacer(minLength: 36) }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if vm.selecting { vm.toggleSelect(m.id) } else { vm.replay(m) }
        }
        .contextMenu {
            if !vm.selecting {
                Button { UIPasteboard.general.string = m.original } label: { Label("원문 복사", systemImage: "doc.on.doc") }
                Button { UIPasteboard.general.string = m.translated } label: { Label("번역 복사", systemImage: "doc.on.doc.fill") }
                Button(role: .destructive) { vm.delete(m.id) } label: { Label("삭제", systemImage: "trash") }
            }
        }
    }

    private func avatar(mine: Bool) -> some View {
        Image(systemName: mine ? "person.fill" : "person")
            .font(.system(size: 13))
            .foregroundStyle(Color.primary.opacity(0.7))
            .frame(width: 32, height: 32)
            .background(Circle().fill(mine ? mineFill : Color(.systemBackground)))
    }

    private func bubble(_ m: ConvMessage) -> some View {
        let speaking = vm.speakingID == m.id
        return VStack(alignment: .leading, spacing: 10) {
            Text(m.original).font(.system(size: 15))
            Divider()
            Text(m.translated)
                .font(.system(size: 15))
                .foregroundStyle(m.translated.hasPrefix("⚠️") ? Color.red : Color.primary)
            Button {
                if !vm.selecting { vm.replay(m) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.circle")
                        .font(.system(size: 20))
                    Image(systemName: "waveform")
                        .font(.system(size: 16))
                        .symbolEffect(.variableColor.iterative, isActive: speaking)
                }
                .foregroundStyle(speaking ? Color.purple : Color.primary.opacity(0.8))
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16).fill(m.mine ? mineFill : Color(.systemBackground)))
    }

    private func liveBubble(_ side: ConversationViewModel.Side) -> some View {
        let mine = side == .mine
        return HStack {
            if mine { Spacer(minLength: 36) }
            HStack(spacing: 8) {
                ProgressView()
                Text(vm.livePartial.isEmpty ? "듣는 중…" : vm.livePartial)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 18).fill(mine ? mineFill : Color(.systemBackground)))
            if !mine { Spacer(minLength: 36) }
        }
    }

    // MARK: 아래쪽

    @ViewBuilder
    private var bottomBar: some View {
        if let side = vm.listening {
            listeningPanel(side)
        } else if vm.selecting {
            HStack {
                Button { vm.endSelecting() } label: {
                    Label("나가기", systemImage: "arrowshape.turn.up.left")
                        .foregroundStyle(Color.secondary)
                }
                .frame(maxWidth: .infinity)
                Button { vm.toggleSelectAll() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: vm.allSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(vm.allSelected ? Color.purple : Color.secondary)
                        Text("전체 선택").foregroundStyle(Color.primary)
                    }
                }
                .frame(maxWidth: .infinity)
                Button(role: .destructive) { vm.deleteSelected() } label: {
                    Label("삭제", systemImage: "trash")
                        .foregroundStyle(vm.selected.isEmpty ? Color.secondary : Color.red)
                }
                .disabled(vm.selected.isEmpty)
                .frame(maxWidth: .infinity)
            }
            .font(.body)
            .padding(.vertical, 18)
        } else {
            VStack(spacing: 6) {
                if let e = vm.errorMessage {
                    Text(e).font(.caption).foregroundStyle(Color.red).padding(.horizontal)
                }
                HStack(spacing: 16) {
                    micButton(.their, name: settings.convTheirLang.name)
                    micButton(.mine, name: settings.convMyLang.name)
                }
                .padding(.horizontal, 22)
            }
            .padding(.top, 6)
            .padding(.bottom, 14)
        }
    }

    /// 듣는 중: "말하세요: 한국어" + 물결 + "말하기 중지 클릭" (누르면 끝)
    private func listeningPanel(_ side: ConversationViewModel.Side) -> some View {
        let lang = side == .mine ? settings.convMyLang : settings.convTheirLang
        return VStack(spacing: 18) {
            Text("말하세요: \(lang.name)")
                .font(.system(size: 16))
                .foregroundStyle(Color.primary)
            VoiceWaves(level: vm.voiceLevel)
                .frame(height: 56)
                .padding(.horizontal, 30)
            Text("말하기 중지 클릭")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
        .padding(.bottom, 26)
        .background(Color(.secondarySystemBackground).ignoresSafeArea(edges: .bottom))
        .contentShape(Rectangle())
        .onTapGesture { vm.finishListening() }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func micButton(_ side: ConversationViewModel.Side, name: String) -> some View {
        let active = vm.listening == side
        return Button {
            vm.toggle(side)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: active ? "stop.fill" : "mic.fill")
                Text(active ? "듣는 중" : name)
            }
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(Color.white)
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .background(RoundedRectangle(cornerRadius: 20).fill(active ? Color.red : Color.black))
        }
    }
}

// MARK: - 듣는 중 물결 애니메이션

struct VoiceWaves: View {
    /// 0~1: 말소리가 있을수록 크게 출렁임
    var level: Double

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                let mid = size.height / 2
                let amp = size.height * (0.12 + 0.36 * level)
                let waves: [(speed: Double, freq: Double, alpha: Double, width: CGFloat)] = [
                    (2.2, 2.0, 1.0, 2.2), (1.6, 2.6, 0.55, 1.6), (2.8, 1.5, 0.35, 1.4)
                ]
                for (i, w) in waves.enumerated() {
                    var path = Path()
                    let steps = 80
                    for s in 0...steps {
                        let x = size.width * CGFloat(s) / CGFloat(steps)
                        let p = Double(s) / Double(steps)
                        // 양 끝은 잔잔하게, 가운데는 크게
                        let envelope = sin(Double.pi * p)
                        let y = mid + CGFloat(sin(p * Double.pi * 2 * w.freq + t * w.speed + Double(i))
                                              * envelope) * amp
                        if s == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                    }
                    context.stroke(path, with: .color(Color.purple.opacity(w.alpha)), lineWidth: w.width)
                }
            }
        }
        .animation(.easeOut(duration: 0.25), value: level)
    }
}
