import SwiftUI
import UIKit

// MARK: - AI 대화 로직

@MainActor
final class ChatViewModel: ObservableObject {
    struct Message: Identifiable, Codable, Equatable {
        var id = UUID()
        var role: String          // "user" / "assistant"
        var text: String
        var jpegs: [Data] = []
        var isError = false
        var images: [UIImage] { jpegs.compactMap { UIImage(data: $0) } }
        static func == (a: Message, b: Message) -> Bool { a.id == b.id && a.text == b.text }
        enum CodingKeys: String, CodingKey { case id, role, text, jpegs, isError }
        init(role: String, text: String, images: [UIImage] = [], jpegs: [Data] = [], isError: Bool = false) {
            self.role = role; self.text = text; self.jpegs = jpegs; self.isError = isError
        }
    }

    /// 저장된 대화 한 개
    struct Conversation: Identifiable, Codable {
        var id = UUID()
        var title: String
        var date: Date
        var messages: [Message]
    }

    @Published var messages: [Message] = [] { didSet { save() } }
    @Published var conversations: [Conversation] = []
    @Published var currentID = UUID()
    @Published var playingID: UUID?
    private var playTimer: Timer?

    private static var folder: URL {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("chats", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    private static var fileURL: URL { folder.appendingPathComponent("conversations.json") }

    private func load() {
        guard let d = try? Data(contentsOf: Self.fileURL),
              let list = try? JSONDecoder().decode([Conversation].self, from: d) else { return }
        conversations = list.sorted { $0.date > $1.date }
        if let first = conversations.first { currentID = first.id; messages = first.messages }
    }

    private func save() {
        guard !messages.isEmpty else { return }
        let title = String((messages.first { $0.role == "user" }?.text ?? "새 대화").prefix(40))
        if let i = conversations.firstIndex(where: { $0.id == currentID }) {
            conversations[i].messages = messages
            conversations[i].date = Date()
            if conversations[i].title.isEmpty || conversations[i].title == "새 대화" { conversations[i].title = title }
        } else {
            conversations.insert(Conversation(id: currentID, title: title, date: Date(), messages: messages), at: 0)
        }
        persist()
    }

    private func persist() { try? JSONEncoder().encode(conversations).write(to: Self.fileURL, options: .atomic) }

    /// 새 대화 시작 (지금 대화는 목록에 남음)
    func newConversation() {
        stopPlaying()
        currentID = UUID()
        messages = []
        attachments = []
        errorMessage = nil
    }

    func open(_ c: Conversation) {
        stopPlaying()
        currentID = c.id
        messages = c.messages
    }

    func deleteConversations(_ ids: Set<UUID>) {
        conversations.removeAll { ids.contains($0.id) }
        persist()
        if ids.contains(currentID) { newConversation() }
    }

    /// 고른 메시지 지우기
    func deleteMessages(_ ids: Set<UUID>) {
        if let p = playingID, ids.contains(p) { stopPlaying() }
        messages.removeAll { ids.contains($0.id) }
        if messages.isEmpty, let i = conversations.firstIndex(where: { $0.id == currentID }) {
            conversations.remove(at: i); persist()
        }
    }

    // MARK: 읽어 주기 (▶)
    func play(_ m: Message) {
        if playingID == m.id { stopPlaying(); return }
        let text = Self.plainText(m.text)
        let lang = LanguageDetect.detect(text)?.ttsCode ?? settings.myLang.ttsCode
        Speaker.shared.stop()
        outputInfo = "답변: " + AudioDevices.prepareOutput(speakerChoice)
        Speaker.shared.speak(text, lang: lang, rate: settings.speechRate, toSpeaker: speakerChoice == .phone)
        playingID = m.id
        playTimer?.invalidate()
        playTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { t.invalidate(); return }
                if !Speaker.shared.isSpeaking {
                    self.playingID = nil; t.invalidate()
                    if self.followUpPending { self.followUpPending = false; self.startFollowUp() }
                }
            }
        }
    }

    func stopPlaying() {
        playTimer?.invalidate(); playTimer = nil
        if playingID != nil { Speaker.shared.stop() }
        playingID = nil
    }
    @Published var input = ""
    @Published var attachments: [UIImage] = []
    @Published var busy = false
    @Published var listening = false
    @Published var partial = ""
    @Published var errorMessage: String?

    private let streamer = SpeechStreamer()
    /// 🕶 안경(블루투스) 마이크로 듣기
    /// 마이크 · 답변 스피커 고르기
    @Published var micChoice: AudioChoice = AudioChoice(rawValue: UserDefaults.standard.string(forKey: "chat.mic") ?? "") ?? .glasses {
        didSet { UserDefaults.standard.set(micChoice.rawValue, forKey: "chat.mic") }
    }
    @Published var speakerChoice: AudioChoice = AudioChoice(rawValue: UserDefaults.standard.string(forKey: "chat.speaker") ?? "") ?? .glasses {
        didSet { UserDefaults.standard.set(speakerChoice.rawValue, forKey: "chat.speaker") }
    }
    @Published var outputInfo = ""
    /// 예전 '안경 마이크' 스위치 자리 (안경 연결 중이면 안경 마이크를 고른 것으로)
    var glassesMic: Bool { micChoice == .glasses }
    @Published var route = ""
    private let settings = AppSettings.shared

    init() {
        load()
        // 안경이 AI 사진을 보내면 대화 첨부로
        GlassesManager.shared.onAIImage = { [weak self] img in
            self?.attachments.append(img)
            if self?.input.trimmed.isEmpty ?? false { self?.input = "이 사진에 뭐가 보여? 짧게 설명해 줘." }
        }
        // 안경에서 "Hey Cyan" → 안경(블루투스) 마이크로 바로 듣기 시작
        GlassesManager.shared.onWake = { [weak self] in
            guard let self, !self.listening, !self.busy else { return }
            self.wakeMode = true
            self.toggleListening()
        }
        streamer.silenceInterval = 1.5
        streamer.onPartial = { [weak self] text in
            MainActor.assumeIsolated { self?.partial = text }
        }
        streamer.onFinal = { [weak self] text, _ in
            MainActor.assumeIsolated { self?.appendDictation(text) }
        }
    }

    var canSend: Bool {
        !busy && (!input.trimmed.isEmpty || !attachments.isEmpty)
    }

    /// 안경 "Hey Cyan"으로 시작한 듣기: 한 문장 끝나면 자동으로 보냄
    var wakeMode = false
    /// 이번 질문이 안경에서 왔는지 (답을 짧게, 답 뒤에 이어서 듣기)
    private var glassesTurn = false
    private var followUpPending = false
    @Published var followUpOn: Bool = (UserDefaults.standard.object(forKey: "chat.followUp") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(followUpOn, forKey: "chat.followUp") }
    }

    /// 답을 다 읽은 뒤 "Hey Cyan" 없이 바로 다음 질문 듣기 (7초 동안 말이 없으면 끝)
    private func startFollowUp() {
        guard followUpOn, GlassesManager.shared.connected, !listening, !busy else { return }
        wakeMode = true
        toggleListening()
        DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in
            guard let self, self.listening, self.wakeMode, self.input.trimmed.isEmpty, self.partial.isEmpty else { return }
            self.wakeMode = false
            self.stopListening()
        }
    }

    static func wantsTranslation(_ t: String) -> Bool {
        let s = t.lowercased()
        return ["번역", "translate", "무슨 뜻", "뜻이 뭐", "읽어 줘", "읽어줘"].contains { s.contains($0) }
    }

    /// 질문이 눈앞의 것을 묻는지 (그러면 안경으로 사진을 찍어 같이 보냄)
    static func looksVisual(_ t: String) -> Bool {
        let keys = ["보여", "보이", "봐", "뭐야", "뭐지", "이거", "이건", "저거", "앞에", "사진", "읽어", "번역", "글자", "무슨", "어떤", "what", "look", "see", "read"]
        let s = t.lowercased()
        return keys.contains { s.contains($0) }
    }

    func send() {
        guard canSend else { return }
        let g = GlassesManager.shared
        glassesTurn = g.connected && (g.sessionActive || wakeMode || glassesMic)
        if g.sessionActive { g.sendUserText(input.trimmed) }
        if g.connected && g.sessionActive && attachments.isEmpty && Self.looksVisual(input) {
            busy = true
            g.captureForChat { [weak self] img in
                guard let self else { return }
                if let img { self.attachments = [img] }
                self.busy = false
                self.sendNow()
            }
            return
        }
        sendNow()
    }

    private func sendNow() {
        guard canSend else { return }
        let text = input.trimmed
        let images = attachments
        let jpegs = images.compactMap { ImageTools.jpegForAI($0) }
        messages.append(Message(role: "user", text: text, images: images, jpegs: jpegs))
        input = ""
        attachments = []
        errorMessage = nil
        busy = true

        // 설정에서 고른 AI 엔진을 그대로 씀
        let engine = settings.refineEngine == .apple ? Engine.gemini : settings.refineEngine
        let model = settings.chatModel(for: engine)
        var system = settings.chatSystemPrompt
        if Self.wantsTranslation(text) && !jpegs.isEmpty {
            system += "\n\n[번역 모드] 사진 속 글자(메뉴판·표지판·안내문 등)를 찾아, 원문 언어를 먼저 짧게 밝히고 \(settings.myLang.englishName)로 자연스럽게 번역해 줘. 메뉴면 항목별로 한 줄씩, 가격은 그대로 적어 줘."
        }
        let fromGlasses = glassesTurn
        if fromGlasses {
            system += "\n\n[안경 음성] 답은 안경 스피커로 읽어 줘. 마크다운·목록 기호 없이 말하듯이, 꼭 필요하지 않으면 3문장 안으로 짧게."
        }
        let turns = buildTurns()

        Task {
            do {
                let reply = try await completeWithFallback(engine: engine, model: model, system: system, turns: turns,
                                                           hasImages: !jpegs.isEmpty)
                let m = Message(role: "assistant", text: reply.trimmed)
                messages.append(m)
                GlassesManager.shared.sendAnswer(Self.plainText(reply))
                GlassesManager.shared.endSession()
                if fromGlasses { followUpPending = true }
                if settings.speakChatReply { play(m) } else if fromGlasses { followUpPending = false; startFollowUp() }
            } catch {
                messages.append(Message(role: "assistant", text: "⚠️ " + error.localizedDescription, isError: true))
            }
            busy = false
        }
    }

    /// AI가 붐비거나(503·429·500) 잠깐 실패하면: 한 번 더 시도 → 키가 있는 다른 엔진으로 답함
    private func completeWithFallback(engine: Engine, model: String, system: String, turns: [AITurn], hasImages: Bool) async throws -> String {
        func busy(_ e: Error) -> Bool {
            if case AIError.http(let code, let msg) = e {
                return [429, 500, 502, 503, 504].contains(code) || msg.lowercased().contains("demand") || msg.lowercased().contains("overload")
            }
            return (e as? URLError) != nil
        }
        do {
            return try await AIClient.complete(engine: engine, model: model, system: system, turns: turns)
        } catch let first where busy(first) {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if let r = try? await AIClient.complete(engine: engine, model: model, system: system, turns: turns) { return r }
            // 다른 엔진 (사진이 있으면 사진을 볼 수 있는 엔진만)
            let others: [Engine] = [.gemini, .openai, .claude, .deepseek].filter {
                $0 != engine && KeychainStore.hasKey($0) && !(hasImages && $0 == .deepseek)
            }
            for e in others {
                if let r = try? await AIClient.complete(engine: e, model: settings.chatModel(for: e), system: system, turns: turns) {
                    return r + "\n\n_(\(engine.shortTitle)가 붐벼서 \(e.shortTitle)로 답했어요)_"
                }
            }
            throw first
        }
    }

    /// 최근 대화 20개만 보내고, 사진은 최근 4개 메시지에 있는 것만 다시 보냄 (비용 절약)
    private func buildTurns() -> [AITurn] {
        let valid = messages.filter { !$0.isError }
        let recent = Array(valid.suffix(20))
        var turns: [AITurn] = []
        for (i, m) in recent.enumerated() {
            let keepImages = i >= recent.count - 4
            var text = m.text
            if !m.jpegs.isEmpty && !keepImages { text = "[사진] " + text }
            if text.isEmpty && !m.jpegs.isEmpty { text = "이 사진을 봐 주세요." }
            turns.append(AITurn(role: m.role, text: text, images: keepImages ? m.jpegs : []))
        }
        while turns.first?.role == "assistant" { turns.removeFirst() }
        return turns
    }

    func clear() { newConversation() }

    // MARK: 음성 입력

    func toggleListening() {
        if listening {
            streamer.flushNow()
            stopListening()
            if settings.autoSendVoice { send() }
            return
        }
        Task {
            guard await Permissions.requestMicAndSpeech() else {
                errorMessage = "마이크와 음성인식 권한을 허용해 주세요."
                return
            }
            AudioOwner.claim { [weak self] in
                MainActor.assumeIsolated { self?.stopListening() }
            }
            do {
                Speaker.shared.stop()
                _ = try AudioRouteManager.configure(micMode: micChoice == .phone ? .iphone : .bluetooth)
                route = AudioDevices.applyMic(micChoice)
                try streamer.start(localeID: settings.myLang.speechLocale, onDevice: settings.onDeviceSpeech)
                Speaker.shared.pauseTarget = streamer
                listening = true
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func stopListening() {
        streamer.stop()
        listening = false
        partial = ""
    }

    private func appendDictation(_ text: String) {
        input = input.isEmpty ? text : input + " " + text
        partial = ""
        if wakeMode && !text.trimmed.isEmpty {
            wakeMode = false
            stopListening()
            send()
        }
    }

    static func plainText(_ markdown: String) -> String {
        var s = markdown
        for token in ["**", "__", "`", "#", "* ", "- "] {
            s = s.replacingOccurrences(of: token, with: token.hasSuffix(" ") ? " " : "")
        }
        return s
    }
}

// MARK: - AI 대화 화면

struct ChatView: View {
    @EnvironmentObject var settings: AppSettings
    @ObservedObject var vm: ChatViewModel
    @FocusState private var focused: Bool
    @State private var selecting = false
    @State private var selected = Set<UUID>()
    @State private var showList = false
    @State private var confirmDelete = false
    @State private var showGlasses = false
    @ObservedObject private var glasses = GlassesManager.shared

    var body: some View {
        VStack(spacing: 0) {
            messageList
            if selecting { selectionBar } else { Divider(); inputBar }
        }
        .background(Color(.systemGroupedBackground).opacity(0.5))
        .navigationTitle("AI 대화")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button { selecting = true; selected.removeAll() } label: { Label("선택해서 지우기", systemImage: "checkmark.circle") }
                        .disabled(vm.messages.isEmpty)
                    Toggle(isOn: $settings.speakChatReply) { Label("답변 자동으로 읽기", systemImage: "speaker.wave.2") }
                    Picker(selection: $vm.micChoice) {
                        ForEach(AudioChoice.allCases) { c in Label(c.micTitle, systemImage: c.icon).tag(c) }
                    } label: { Label("마이크", systemImage: "mic") }
                    .pickerStyle(.menu)
                    Picker(selection: $vm.speakerChoice) {
                        ForEach(AudioChoice.allCases) { c in Label(c.speakerTitle, systemImage: c.icon).tag(c) }
                    } label: { Label("답변 듣기", systemImage: "speaker.wave.2") }
                    .pickerStyle(.menu)
                    Toggle(isOn: $vm.followUpOn) { Label("답 뒤에 이어서 듣기", systemImage: "arrow.triangle.2.circlepath") }
                } label: {
                    // 설정의 AI 엔진 이름만 보여 줌 (따로 고르지 않음)
                    HStack(spacing: 3) {
                        Text(settings.refineEngine == .apple ? Engine.gemini.shortTitle : settings.refineEngine.shortTitle)
                        Image(systemName: "ellipsis.circle")
                    }
                    .font(.footnote)
                }
                // AI 안경
                Button { showGlasses = true } label: {
                    Image(systemName: "eyeglasses").foregroundStyle(glasses.connected ? Color.purple : Color.secondary)
                }
                // 대화 목록
                Button { showList = true } label: { Image(systemName: "bubble.left.and.bubble.right") }
                // 새 대화
                Button { vm.newConversation() } label: { Image(systemName: "square.and.pencil") }
                    .disabled(vm.messages.isEmpty)
            }
        }
        .sheet(isPresented: $showList) { ChatListView(vm: vm) }
        .sheet(isPresented: $showGlasses) { GlassesView() }
        .confirmationDialog("고른 \(selected.count)개 메시지를 지울까요?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("삭제", role: .destructive) { vm.deleteMessages(selected); selected.removeAll(); selecting = false }
            Button("취소", role: .cancel) {}
        }
        .onDisappear { vm.stopListening(); vm.stopPlaying() }
    }

    private var selectionBar: some View {
        HStack {
            Button { selecting = false; selected.removeAll() } label: {
                Label("나가기", systemImage: "arrowshape.turn.up.left")
            }
            .foregroundStyle(.secondary)
            Spacer()
            Button {
                if selected.count == vm.messages.count { selected.removeAll() } else { selected = Set(vm.messages.map(\.id)) }
            } label: {
                Label("전체 선택", systemImage: selected.count == vm.messages.count && !selected.isEmpty ? "checkmark.circle.fill" : "circle")
            }
            .foregroundStyle(.primary)
            Spacer()
            Button(role: .destructive) { confirmDelete = true } label: { Label("삭제", systemImage: "trash") }
                .disabled(selected.isEmpty)
        }
        .padding(.horizontal, 28).padding(.vertical, 14)
        .background(.bar)
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    if vm.messages.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "bubble.left.and.text.bubble.right")
                                .font(.system(size: 44))
                                .foregroundStyle(Color.purple.opacity(0.6))
                            Text("글이나 음성으로 AI와 대화하세요.")
                            Text("+ 버튼으로 사진을 넣을 수 있고, 답변은 ▶로 다시 들을 수 있어요.")
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 60)
                    }
                    ForEach(vm.messages) { m in
                        HStack(alignment: .center, spacing: 10) {
                            if selecting {
                                Image(systemName: selected.contains(m.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title2)
                                    .foregroundStyle(selected.contains(m.id) ? Color.purple : Color.secondary)
                            }
                            MessageBubble(message: m, playing: vm.playingID == m.id) { vm.play(m) }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard selecting else { return }
                            if selected.contains(m.id) { selected.remove(m.id) } else { selected.insert(m.id) }
                        }
                    }
                    if vm.busy {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("생각 중…").foregroundStyle(.secondary)
                            Spacer()
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: vm.messages.count) {
                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: vm.currentID) { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: vm.busy) {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    private var inputBar: some View {
        VStack(spacing: 6) {
            if let e = vm.errorMessage {
                Text(e).font(.caption).foregroundStyle(Color.red)
            }
            if !vm.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(vm.attachments.enumerated()), id: \.offset) { index, img in
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 64, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(alignment: .topTrailing) {
                                    Button {
                                        if vm.attachments.indices.contains(index) {
                                            vm.attachments.remove(at: index)
                                        }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(Color.white, Color.black.opacity(0.6))
                                    }
                                    .padding(2)
                                }
                        }
                    }
                    .padding(.horizontal)
                }
            }
            if glasses.connected {
                HStack(spacing: 10) {
                    Button { glasses.takeAIPhoto() } label: {
                        Label(glasses.waitingPhoto ? "안경이 찍는 중…" : "안경으로 찍어서 묻기", systemImage: "camera.viewfinder")
                            .font(.footnote.weight(.semibold))
                    }
                    .buttonStyle(.bordered).tint(.purple)
                    if let b = glasses.battery { Text("🕶 \(b)%").font(.caption).foregroundStyle(.secondary) }
                }
            }
            if vm.playingID != nil && !vm.outputInfo.isEmpty {
                Text(vm.outputInfo).font(.caption2).foregroundStyle(.secondary)
            }
            if vm.listening && !vm.route.isEmpty {
                Text(vm.route).font(.caption2).foregroundStyle(.secondary)
            }
            if vm.listening {
                Text(vm.partial.isEmpty ? "듣는 중… (다 말하면 마이크 버튼을 다시 누르세요)" : vm.partial)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.horizontal)
            }
            HStack(alignment: .bottom, spacing: 10) {
                AttachButton(onImages: { vm.attachments.append(contentsOf: $0) }) {
                    Image(systemName: "plus.circle.fill")
                        .font(.title)
                }
                TextField("메시지 입력", text: $vm.input, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                Button {
                    vm.toggleListening()
                } label: {
                    Image(systemName: vm.listening ? "stop.circle.fill" : "mic.circle.fill")
                        .font(.title)
                        .foregroundStyle(vm.listening ? Color.red : Color.blue)
                }
                Button {
                    focused = false
                    vm.send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title)
                }
                .disabled(!vm.canSend)
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
        .padding(.top, 6)
    }
}

struct MessageBubble: View {
    let message: ChatViewModel.Message
    var playing = false
    var onPlay: () -> Void = {}
    private var isUser: Bool { message.role == "user" }

    private var attributed: AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: message.text, options: options)) ?? AttributedString(message.text)
    }

    var body: some View {
        HStack(alignment: .top) {
            if isUser { Spacer(minLength: 40) }
            VStack(alignment: isUser ? .trailing : .leading, spacing: 6) {
                ForEach(Array(message.images.enumerated()), id: \.offset) { _, img in
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 220, maxHeight: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                if !message.text.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(attributed)
                            .font(.system(size: 17))
                            .lineSpacing(5)
                            .foregroundStyle(message.isError ? Color.red : Color.primary)
                            .textSelection(.enabled)
                        if !isUser && !message.isError {
                            Button(action: onPlay) {
                                HStack(spacing: 8) {
                                    Image(systemName: playing ? "stop.circle" : "play.circle").font(.system(size: 24))
                                    Image(systemName: "waveform").font(.system(size: 18))
                                        .symbolEffect(.variableColor.iterative, isActive: playing)
                                }
                                .foregroundStyle(playing ? Color.purple : Color.primary)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(isUser ? Color(red: 0.92, green: 0.90, blue: 1.0) : Color(.systemBackground))
                    )
                    .contextMenu {
                        Button { UIPasteboard.general.string = message.text } label: { Label("복사", systemImage: "doc.on.doc") }
                        Button(action: onPlay) { Label("읽어 주기", systemImage: "speaker.wave.2") }
                    }
                }
            }
            if !isUser { Spacer(minLength: 40) }
        }
    }
}

/// 저장된 대화 목록
struct ChatListView: View {
    @ObservedObject var vm: ChatViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Button {
                    vm.newConversation(); dismiss()
                } label: { Label("새 대화", systemImage: "square.and.pencil") }
                Section("대화 목록") {
                    if vm.conversations.isEmpty {
                        Text("아직 저장된 대화가 없어요").foregroundStyle(.secondary)
                    }
                    ForEach(vm.conversations) { c in
                        Button {
                            vm.open(c); dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(c.title).font(.body.weight(c.id == vm.currentID ? .bold : .regular)).foregroundStyle(.primary).lineLimit(1)
                                Text("\(c.date.formatted(date: .abbreviated, time: .shortened)) · \(c.messages.count)개")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { idx in vm.deleteConversations(Set(idx.map { vm.conversations[$0].id })) }
                }
            }
            .navigationTitle("대화 목록")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .topBarTrailing) { Button("닫기") { dismiss() } }
            }
        }
    }
}
