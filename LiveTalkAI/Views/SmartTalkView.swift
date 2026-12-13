import SwiftUI
import UIKit
import AVFoundation
import Translation

// MARK: - Smart Talk 기록

struct SmartMessage: Identifiable, Codable, Equatable {
    var id = UUID()
    var original: String
    var translated: String
    var theirLangID: String
    var myLangID: String
    var hasAudio = false
    var replies: [SmartReply] = []
    /// nil: 만드는 중 / "": 완료 / 그 밖: 안내 문구
    var replyNote: String?
    var date = Date()
}

// MARK: - Smart Talk 로직

@MainActor
final class SmartTalkViewModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var messages: [SmartMessage] = [] { didSet { save() } }
    @Published var listening = false
    @Published var livePartial = ""
    @Published var voiceLevel: Double = 0
    @Published var errorMessage: String?
    @Published var missingPack = false
    @Published var playingID: UUID?
    @Published var speakingReply: String?
    @Published var expanded: Set<UUID> = []
    @Published var selecting = false
    @Published var selected: Set<UUID> = []

    private let settings = AppSettings.shared
    private let legacy = SpeechStreamer()
    private var modern: Transcribing?
    private var streamer: Transcribing
    private let recorder = TalkRecorder()
    private var recordingID = UUID()
    private var committed = ""
    private var lastActivity = Date()
    private var heardSomething = false
    private var silenceTimer: Timer?
    private var player: AVAudioPlayer?
    private var speakObserver: NSObjectProtocol?

    private static var folder: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SmartTalk", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static var fileURL: URL { folder.appendingPathComponent("smarttalk.json") }
    static func audioURL(_ id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).m4a") }

    override init() {
        streamer = legacy
        super.init()
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) { modern = AnalyzerStreamer() }
        #endif
        wire(legacy)
        if let m = modern { wire(m) }
        if let data = try? Data(contentsOf: Self.fileURL),
           let saved = try? JSONDecoder().decode([SmartMessage].self, from: data) {
            // 만드는 중에 앱이 닫혔던 답변은 안내로 바꿈
            messages = saved.map { m in
                var m = m
                if m.replyNote == nil { m.replyNote = "추천 답변을 만들지 못했습니다." }
                return m
            }
        }
        speakObserver = NotificationCenter.default.addObserver(
            forName: .speakingLineChanged, object: nil, queue: .main
        ) { [weak self] note in
            let id = note.object as? UUID
            MainActor.assumeIsolated {
                if id == nil { self?.speakingReply = nil }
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
        let recorder = self.recorder
        t.onAudio = { buffer in recorder.write(buffer) }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(messages) {
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }

    /// 추천 답변을 펼쳐 보여 줄지 (가장 최근 것은 기본으로 펼침)
    func isExpanded(_ m: SmartMessage) -> Bool {
        expanded.contains(m.id) || m.id == messages.last?.id
    }

    func toggleExpanded(_ m: SmartMessage) {
        if expanded.contains(m.id) { expanded.remove(m.id) } else { expanded.insert(m.id) }
    }

    // MARK: 듣기

    func toggleListening() {
        if listening { finishListening() } else { Task { await startListening() } }
    }

    private func startListening() async {
        errorMessage = nil
        guard await Permissions.requestMicAndSpeech() else {
            errorMessage = "마이크와 음성인식 권한을 허용해 주세요. (아이폰 설정 → Morago)"
            return
        }
        let from = settings.smartTheirLang
        let to = settings.smartMyLang
        if from.id == to.id {
            errorMessage = "왼쪽과 오른쪽 언어가 같습니다."
            return
        }
        if TranslationService.activeAIEngine == nil {
            let state = await OfflineStatus.translation(from: from, to: to)
            if state == .needsDownload { missingPack = true; return }
            if state == .unsupported {
                errorMessage = "\(from.name) → \(to.name) 번역은 애플 번역이 지원하지 않습니다."
                return
            }
        }
        AudioOwner.claim { [weak self] in
            MainActor.assumeIsolated { self?.cancelListening() }
        }
        stopPlayback()
        do {
            try ConversationViewModel.configureSpeakerSession()
            committed = ""
            livePartial = ""
            heardSomething = false
            lastActivity = Date()
            recordingID = UUID()
            recorder.begin(url: Self.audioURL(recordingID))
            if let m = modern {
                streamer = m
                m.smartSplit = false
                do {
                    try await m.start(localeID: from.speechLocale, onDevice: true)
                } catch {
                    m.stop()
                    recorder.begin(url: Self.audioURL(recordingID))
                    streamer = legacy
                    legacy.silenceInterval = 1.2
                    try await legacy.start(localeID: from.speechLocale, onDevice: false)
                }
            } else {
                streamer = legacy
                legacy.silenceInterval = 1.2
                try await legacy.start(localeID: from.speechLocale, onDevice: false)
            }
            listening = true
            startSilenceTimer()
        } catch {
            errorMessage = error.localizedDescription
            streamer.stop()
            recorder.finish()
            try? FileManager.default.removeItem(at: Self.audioURL(recordingID))
        }
    }

    func finishListening() {
        guard listening else { return }
        streamer.flushNow()
        streamer.stop()
        let recorded = recorder.finish()
        stopSilenceTimer()
        listening = false
        let text = committed.trimmed
        committed = ""
        livePartial = ""
        guard !text.isEmpty else {
            try? FileManager.default.removeItem(at: Self.audioURL(recordingID))
            return
        }
        addMessage(text, id: recordingID, hasAudio: recorded)
    }

    func cancelListening() {
        guard listening else { return }
        streamer.stop()
        recorder.finish()
        try? FileManager.default.removeItem(at: Self.audioURL(recordingID))
        stopSilenceTimer()
        listening = false
        committed = ""
        livePartial = ""
    }

    private func partialChanged(_ text: String) {
        guard listening else { return }
        let live = text.trimmed
        livePartial = [committed.trimmed, live].filter { !$0.isEmpty }.joined(separator: " ")
        if !live.isEmpty {
            heardSomething = true
            lastActivity = Date()
            voiceLevel = 1
        }
    }

    private func finalReceived(_ text: String) {
        guard listening else { return }
        committed = [committed.trimmed, text.trimmed].filter { !$0.isEmpty }.joined(separator: " ")
        livePartial = committed
        heardSomething = true
        lastActivity = Date()
    }

    // 1.5초 조용하면 끝, 8초 동안 아무 말이 없으면 취소
    private func startSilenceTimer() {
        stopSilenceTimer()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.listening else { return }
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

    // MARK: 번역 + 추천 답변

    private func addMessage(_ text: String, id: UUID, hasAudio: Bool) {
        let their = settings.smartTheirLang
        let my = settings.smartMyLang
        let msg = SmartMessage(id: id, original: text, translated: "번역 중…",
                               theirLangID: their.id, myLangID: my.id, hasAudio: hasAudio, replyNote: nil)
        let context = messages.suffix(3).map { $0.original }
        messages.append(msg)
        Task {
            let result = await translate(text, from: their, to: my, context: context)
            update(id) { $0.translated = result ?? "⚠️ 번역하지 못했습니다." }
        }
        Task {
            do {
                let replies = try await ReplySuggester.suggest(heard: text, context: context, their: their, my: my)
                update(id) {
                    $0.replies = replies
                    $0.replyNote = ""
                }
            } catch {
                update(id) { $0.replyNote = error.localizedDescription }
            }
        }
    }

    private func translate(_ text: String, from: Lang, to: Lang, context: [String]) async -> String? {
        if let engine = TranslationService.activeAIEngine {
            let task = Task {
                try await TranslationService.aiTranslate(text, from: from, to: to, context: context, engine: engine)
            }
            if let ai = await TranslationService.result(of: task, within: 6) { return ai }
        }
        return try? await AppleTranslator.smart.translate(text)
    }

    /// 답변을 다시 만들기
    func regenerate(_ m: SmartMessage) {
        let their = Lang.find(m.theirLangID), my = Lang.find(m.myLangID)
        let id = m.id
        update(id) { $0.replyNote = nil; $0.replies = [] }
        let context = messages.prefix { $0.id != id }.suffix(3).map { $0.original }
        Task {
            do {
                let replies = try await ReplySuggester.suggest(heard: m.original, context: context, their: their, my: my)
                update(id) { $0.replies = replies; $0.replyNote = "" }
            } catch {
                update(id) { $0.replyNote = error.localizedDescription }
            }
        }
    }

    private func update(_ id: UUID, _ change: (inout SmartMessage) -> Void) {
        if let i = messages.firstIndex(where: { $0.id == id }) { change(&messages[i]) }
    }

    // MARK: 듣기 (녹음 재생 · 답변 발음)

    /// 녹음한 실제 목소리 재생
    func playRecording(_ m: SmartMessage) {
        guard !listening, m.hasAudio else { return }
        if playingID == m.id { stopPlayback(); return }
        stopPlayback()
        try? ConversationViewModel.configureSpeakerSession()
        guard let p = try? AVAudioPlayer(contentsOf: Self.audioURL(m.id)) else {
            errorMessage = "녹음 파일을 찾을 수 없습니다."
            return
        }
        p.delegate = self
        p.volume = 1
        p.play()
        player = p
        playingID = m.id
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.playingID = nil }
    }

    /// 추천 답변 발음 듣기 (slow: 천천히)
    func speakReply(_ r: SmartReply, langID: String, slow: Bool = false) {
        guard !listening else { return }
        stopPlayback()
        try? ConversationViewModel.configureSpeakerSession()
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
        let rate = settings.speechRate * (slow ? 0.75 : 1)
        Speaker.shared.enqueue(r.text, lang: Lang.find(langID).ttsCode, baseRate: rate, id: UUID(), adaptive: false)
        speakingReply = r.text
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playingID = nil
        Speaker.shared.stop()
        speakingReply = nil
    }

    // MARK: 지우기

    func startSelecting() {
        stopPlayback()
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
        remove(selected)
        selected = []
        if messages.isEmpty { selecting = false }
    }

    func delete(_ id: UUID) { remove([id]) }

    private func remove(_ ids: Set<UUID>) {
        stopPlayback()
        for id in ids { try? FileManager.default.removeItem(at: Self.audioURL(id)) }
        messages.removeAll { ids.contains($0.id) }
        expanded.subtract(ids)
    }
}

// MARK: - Smart Talk 화면

struct SmartTalkView: View {
    @EnvironmentObject var settings: AppSettings
    @ObservedObject var vm: SmartTalkViewModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var translator = AppleTranslator.smart
    @State private var toastText: String?

    private let pageBackground = Color(red: 0.965, green: 0.965, blue: 0.98)
    private let bubbleFill = Color(red: 0.925, green: 0.906, blue: 0.996)
    private let replyFill = Color.white

    var body: some View {
        VStack(spacing: 0) {
            header
            languageBar
            messageList
            bottomBar
        }
        .background(pageBackground.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .translationTask(translator.configuration) { session in
            await AppleTranslator.smart.run(session: session)
        }
        .onAppear { settings.syncSmartTranslator() }
        .onDisappear {
            vm.cancelListening()
            vm.stopPlayback()
            vm.endSelecting()
        }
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
        .alert("번역 언어팩이 없습니다", isPresented: $vm.missingPack) {
            Button("내려받기") { AppleTranslator.smart.requestDownload() }
            Button("닫기", role: .cancel) {}
        } message: {
            Text("\(settings.smartTheirLang.name) → \(settings.smartMyLang.name) 번역 언어팩을 먼저 내려받아야 합니다. '내려받기'를 누르면 아이폰 다운로드 창이 뜹니다.")
        }
    }

    // MARK: 위쪽

    private var header: some View {
        HStack {
            Button {
                vm.cancelListening()
                vm.stopPlayback()
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.title2.weight(.medium))
                    .foregroundStyle(Color.primary)
                    .frame(width: 44, height: 44)
            }
            Spacer()
            Text("Smart Talk").font(.system(size: 16, weight: .semibold))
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

    private var aiButton: some View {
        Button {
            if settings.aiRefine {
                settings.aiRefine = false
                showToast("AI 끔 · 애플 번역 + 아이폰 AI 추천 (무료)")
            } else if !KeychainStore.hasKey(settings.refineEngine) {
                showToast("설정 → AI 번역에서 \(settings.refineEngine.shortTitle) API 키를 넣어 주세요")
            } else {
                settings.aiRefine = true
                showToast("AI 켬 · \(settings.refineEngine.shortTitle)로 번역·추천")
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
        HStack(spacing: 10) {
            languageChip(selection: $settings.smartTheirLangID, name: settings.smartTheirLang.name, icon: "ear")
            Button {
                let t = settings.smartTheirLangID
                settings.smartTheirLangID = settings.smartMyLangID
                settings.smartMyLangID = t
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.purple)
                    .frame(width: 44, height: 34)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.white))
            }
            .disabled(vm.listening)
            languageChip(selection: $settings.smartMyLangID, name: settings.smartMyLang.name, icon: "text.bubble")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func languageChip(selection: Binding<String>, name: String, icon: String) -> some View {
        Menu {
            Picker("언어", selection: selection) {
                ForEach(Lang.all) { l in Text(l.name).tag(l.id) }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 12)).foregroundStyle(Color.purple)
                Text(name).font(.system(size: 14)).foregroundStyle(Color.primary)
                Spacer(minLength: 2)
                Image(systemName: "arrowtriangle.down.fill").font(.system(size: 9)).foregroundStyle(Color.primary)
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(Capsule().fill(Color.white))
        }
        .disabled(vm.listening)
    }

    // MARK: 말풍선

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    if vm.messages.isEmpty && !vm.listening {
                        VStack(spacing: 8) {
                            Image(systemName: "sparkles.rectangle.stack")
                                .font(.system(size: 44))
                                .foregroundStyle(.secondary)
                            Text("아래 버튼을 누르고 상대의 \(settings.smartTheirLang.name)를 들려주세요.\n번역과 함께 대답할 말 4가지를 추천해 드립니다.")
                                .font(.footnote)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 70)
                    }
                    ForEach(vm.messages) { m in
                        row(m).id(m.id)
                    }
                    if vm.listening { liveBubble.id("live") }
                    Color.clear.frame(height: 4).id("end")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .onChange(of: vm.messages.count) { scroll(proxy) }
            .onChange(of: vm.livePartial) { scroll(proxy) }
            .onChange(of: vm.messages.last?.replies.count) { scroll(proxy) }
            .onChange(of: vm.listening) { scroll(proxy) }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) }
    }

    private func row(_ m: SmartMessage) -> some View {
        HStack(alignment: .top, spacing: 8) {
            if vm.selecting {
                Image(systemName: vm.selected.contains(m.id) ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(vm.selected.contains(m.id) ? Color.purple : Color.secondary)
                    .padding(.top, 12)
                    .onTapGesture { vm.toggleSelect(m.id) }
            }
            bubble(m)
        }
        .contextMenu {
            if !vm.selecting {
                Button { UIPasteboard.general.string = m.original } label: { Label("원문 복사", systemImage: "doc.on.doc") }
                Button { UIPasteboard.general.string = m.translated } label: { Label("번역 복사", systemImage: "doc.on.doc.fill") }
                Button { vm.regenerate(m) } label: { Label("추천 답변 다시 만들기", systemImage: "arrow.clockwise") }
                Button(role: .destructive) { vm.delete(m.id) } label: { Label("삭제", systemImage: "trash") }
            }
        }
    }

    private func bubble(_ m: SmartMessage) -> some View {
        let playing = vm.playingID == m.id
        return VStack(alignment: .leading, spacing: 8) {
            Text(m.original).font(.system(size: 14))
            Divider()
            Text(m.translated)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(m.translated.hasPrefix("⚠️") ? Color.red : Color.primary)
            if m.hasAudio {
                Button { vm.playRecording(m) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: playing ? "stop.circle" : "waveform.circle")
                            .font(.system(size: 18))
                        Image(systemName: "waveform")
                            .font(.system(size: 14))
                            .symbolEffect(.variableColor.iterative, isActive: playing)
                        Text("녹음 듣기").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .foregroundStyle(playing ? Color.purple : Color.primary.opacity(0.8))
                }
                .buttonStyle(.plain)
                .disabled(vm.selecting)
            }
            repliesSection(m)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(bubbleFill))
        .contentShape(Rectangle())
        .onTapGesture { if vm.selecting { vm.toggleSelect(m.id) } }
    }

    @ViewBuilder
    private func repliesSection(_ m: SmartMessage) -> some View {
        let open = vm.isExpanded(m)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if m.id != vm.messages.last?.id { withAnimation { vm.toggleExpanded(m) } }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "text.bubble").font(.system(size: 11))
                    Text(m.replies.isEmpty ? "추천 답변" : "추천 답변 \(m.replies.count)개")
                        .font(.system(size: 11, weight: .semibold))
                    if m.id != vm.messages.last?.id {
                        Image(systemName: open ? "chevron.up" : "chevron.right").font(.system(size: 9))
                    }
                    Spacer()
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .disabled(vm.selecting)

            if open {
                if m.replyNote == nil {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("대답할 말을 만드는 중…").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                } else if !m.replies.isEmpty {
                    ForEach(Array(m.replies.enumerated()), id: \.offset) { i, r in
                        replyRow(r, number: i + 1, langID: m.theirLangID)
                    }
                } else if let note = m.replyNote, !note.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Text(note).font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button { vm.regenerate(m) } label: {
                            Image(systemName: "arrow.clockwise").font(.system(size: 12))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.purple)
                    }
                }
            }
        }
        .padding(.top, 2)
    }

    private func replyRow(_ r: SmartReply, number: Int, langID: String) -> some View {
        let speaking = vm.speakingReply == r.text
        return HStack(alignment: .top, spacing: 8) {
            Text("\(number).")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.purple)
            VStack(alignment: .leading, spacing: 2) {
                Text(r.text).font(.system(size: 13.5)).fixedSize(horizontal: false, vertical: true)
                if !r.meaning.isEmpty {
                    Text(r.meaning).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                if !r.reading.isEmpty {
                    Text(r.reading).font(.system(size: 11.5)).foregroundStyle(Color.purple.opacity(0.85))
                }
            }
            Spacer(minLength: 4)
            Image(systemName: speaking ? "speaker.wave.2.fill" : "speaker.wave.2")
                .font(.system(size: 15))
                .foregroundStyle(speaking ? Color.purple : Color.primary.opacity(0.7))
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.purple.opacity(0.08)))
                .onTapGesture { vm.speakReply(r, langID: langID) }
                .onLongPressGesture { vm.speakReply(r, langID: langID, slow: true) }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(replyFill))
        .contentShape(Rectangle())
        .onTapGesture { if !vm.selecting { vm.speakReply(r, langID: langID) } }
        .contextMenu {
            Button { vm.speakReply(r, langID: langID, slow: true) } label: { Label("천천히 듣기", systemImage: "tortoise") }
            Button { UIPasteboard.general.string = r.text } label: { Label("복사", systemImage: "doc.on.doc") }
        }
    }

    private var liveBubble: some View {
        HStack(spacing: 8) {
            ProgressView()
            Text(vm.livePartial.isEmpty ? "듣는 중…" : vm.livePartial)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white))
    }

    // MARK: 아래쪽

    @ViewBuilder
    private var bottomBar: some View {
        if vm.listening {
            VStack(spacing: 14) {
                Text("말하세요: \(settings.smartTheirLang.name)").font(.system(size: 15))
                VoiceWaves(level: vm.voiceLevel)
                    .frame(height: 50)
                    .padding(.horizontal, 30)
                Text("말하기 중지 클릭").font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 20)
            .padding(.bottom, 22)
            .background(Color(.secondarySystemBackground).ignoresSafeArea(edges: .bottom))
            .contentShape(Rectangle())
            .onTapGesture { vm.finishListening() }
        } else if vm.selecting {
            HStack {
                Button { vm.endSelecting() } label: {
                    Label("나가기", systemImage: "arrowshape.turn.up.left").foregroundStyle(Color.secondary)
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
            .padding(.vertical, 18)
        } else {
            VStack(spacing: 6) {
                if let e = vm.errorMessage {
                    Text(e).font(.caption).foregroundStyle(Color.red).padding(.horizontal)
                }
                Button { vm.toggleListening() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "mic.fill")
                        Text(settings.smartTheirLang.name)
                    }
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(RoundedRectangle(cornerRadius: 26).fill(Color.black))
                }
                .padding(.horizontal, 22)
            }
            .padding(.top, 6)
            .padding(.bottom, 12)
        }
    }
}
