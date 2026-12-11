import SwiftUI
import UIKit

// MARK: - AI 대화 로직

@MainActor
final class ChatViewModel: ObservableObject {
    struct Message: Identifiable {
        let id = UUID()
        let role: String          // "user" / "assistant"
        var text: String
        var images: [UIImage] = []
        var jpegs: [Data] = []
        var isError = false
    }

    @Published var messages: [Message] = []
    @Published var input = ""
    @Published var attachments: [UIImage] = []
    @Published var busy = false
    @Published var listening = false
    @Published var partial = ""
    @Published var errorMessage: String?

    private let streamer = SpeechStreamer()
    private let settings = AppSettings.shared

    init() {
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

    func send() {
        guard canSend else { return }
        let text = input.trimmed
        let images = attachments
        let jpegs = images.compactMap { ImageTools.jpegForAI($0) }
        messages.append(Message(role: "user", text: text, images: images, jpegs: jpegs))
        input = ""
        attachments = []
        errorMessage = nil
        busy = true

        let engine = settings.chatEngine
        let model = settings.chatModel(for: engine)
        let system = settings.chatSystemPrompt
        let turns = buildTurns()

        Task {
            do {
                let reply = try await AIClient.complete(engine: engine, model: model, system: system, turns: turns)
                messages.append(Message(role: "assistant", text: reply.trimmed))
                if settings.speakChatReply {
                    Speaker.shared.speak(Self.plainText(reply), lang: settings.myLang.ttsCode, rate: settings.speechRate)
                }
            } catch {
                messages.append(Message(role: "assistant", text: "⚠️ " + error.localizedDescription, isError: true))
            }
            busy = false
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

    func clear() {
        Speaker.shared.stop()
        messages.removeAll()
        attachments.removeAll()
        errorMessage = nil
    }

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
                try AudioRouteManager.configure(micMode: settings.micMode)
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
    @StateObject private var vm = ChatViewModel()
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                messageList
                Divider()
                inputBar
            }
            .navigationTitle("AI 대화")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("AI 엔진", selection: $settings.chatEngine) {
                            ForEach(Engine.aiEngines) { e in
                                Text(e.title).tag(e)
                            }
                        }
                    } label: {
                        Label(settings.chatEngine.shortTitle, systemImage: "cpu")
                            .labelStyle(.titleAndIcon)
                            .font(.footnote)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        vm.clear()
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .disabled(vm.messages.isEmpty)
                }
            }
        }
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 10) {
                    if vm.messages.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 44))
                                .foregroundStyle(.secondary)
                            Text("글이나 음성으로 질문하세요.")
                            Text("+ 버튼으로 사진을 찍거나 앨범·파일의 사진을 넣을 수 있습니다.")
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 60)
                    }
                    ForEach(vm.messages) { m in
                        MessageBubble(message: m)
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
            .onChange(of: vm.messages.count) {
                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
            }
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
                    Text(attributed)
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 14)
                                .fill(isUser ? Color.blue : Color(.secondarySystemBackground))
                        )
                        .foregroundStyle(isUser ? Color.white : (message.isError ? Color.red : Color.primary))
                        .textSelection(.enabled)
                        .contextMenu {
                            Button {
                                UIPasteboard.general.string = message.text
                            } label: {
                                Label("복사", systemImage: "doc.on.doc")
                            }
                            Button {
                                let s = AppSettings.shared
                                Speaker.shared.speak(ChatViewModel.plainText(message.text), lang: s.myLang.ttsCode, rate: s.speechRate)
                            } label: {
                                Label("읽어 주기", systemImage: "speaker.wave.2")
                            }
                        }
                }
            }
            if !isUser { Spacer(minLength: 40) }
        }
    }
}
