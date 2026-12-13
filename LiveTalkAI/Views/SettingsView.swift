import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var usageTick = 0
    @State private var keyTick = 0
    @State private var aiMessage: String?
    @State private var voiceTick = 0
    @State private var transState: OfflineStatus.State = .unknown
    @State private var speechState: OfflineStatus.State = .unknown
    @State private var speechDownloading = false
    @State private var offlineMessage: String?

    var body: some View {
        Form {
            offlineSection
            aiSection
            voiceSection
            listenSection
            chatSection
            infoSection
        }
        .navigationTitle("설정")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: .aiUsageChanged)) { _ in usageTick += 1 }
    }

    // MARK: 오프라인 준비 (기기 안 번역·음성인식)

    private var offlineSection: some View {
        Section {
            statusRow(title: "번역 언어팩 (\(settings.theirLang.name) → \(settings.myLang.name))",
                      state: transState, busy: false) {
                AppleTranslator.forward.requestDownload()
                offlineMessage = "다운로드 창이 뜨면 '다운로드'를 누르세요. 끝나면 '다시 확인'을 누르세요."
            }
            statusRow(title: "음성인식 모델 (\(settings.theirLang.name))",
                      state: speechState, busy: speechDownloading) {
                speechDownloading = true
                Task {
                    do {
                        try await OfflineStatus.downloadSpeech(settings.theirLang)
                        offlineMessage = nil
                    } catch {
                        offlineMessage = "음성 모델을 내려받지 못했습니다: \(error.localizedDescription)"
                    }
                    speechDownloading = false
                    await refreshOffline()
                }
            }
            if let offlineMessage {
                Text(offlineMessage).font(.footnote).foregroundStyle(Color.orange)
            }
            Button("다시 확인") { Task { await refreshOffline() } }
                .font(.footnote)
        } header: {
            Text("오프라인 준비")
        } footer: {
            Text("AI를 쓰지 않으면 번역과 음성인식 모두 아이폰 안에서 처리합니다(인터넷 불필요). 처음 한 번만 언어팩과 음성 모델을 내려받으면 됩니다. 와이파이에서 받으세요.")
        }
        .task(id: settings.theirLangID + settings.myLangID) { await refreshOffline() }
    }

    private func refreshOffline() async {
        transState = await OfflineStatus.translation(from: settings.theirLang, to: settings.myLang)
        speechState = await OfflineStatus.speech(settings.theirLang)
    }

    @ViewBuilder
    private func statusRow(title: String, state: OfflineStatus.State, busy: Bool,
                           download: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline)
                switch state {
                case .installed:
                    Label("설치됨 · 오프라인 사용 가능", systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(Color.green)
                case .needsDownload:
                    Label("다운로드 필요", systemImage: "arrow.down.circle")
                        .font(.caption).foregroundStyle(Color.orange)
                case .unsupported:
                    Text("이 언어는 지원하지 않습니다").font(.caption).foregroundStyle(.secondary)
                case .unknown:
                    Text("확인 중…").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if busy {
                ProgressView()
            } else if state == .needsDownload {
                Button("내려받기", action: download)
                    .buttonStyle(.bordered)
                    .font(.footnote)
            }
        }
    }

    // MARK: AI 번역 (선택, 유료)

    private var aiSection: some View {
        Section {
            Toggle("AI로 최종 번역 다듬기", isOn: Binding(
                get: { settings.aiRefine },
                set: { on in
                    if on && !KeychainStore.hasKey(settings.refineEngine) {
                        aiMessage = "아래에 \(settings.refineEngine.shortTitle) API 키를 먼저 넣어 주세요."
                        settings.aiRefine = false
                    } else {
                        aiMessage = nil
                        settings.aiRefine = on
                    }
                }))
            if let aiMessage {
                Text(aiMessage).font(.footnote).foregroundStyle(Color.orange)
            }

            Picker("AI 엔진", selection: $settings.refineEngine) {
                ForEach(Engine.aiEngines) { e in
                    let _ = keyTick
                    Text(e.shortTitle + (KeychainStore.hasKey(e) ? " ✓" : "")).tag(e)
                }
            }

            // 고른 엔진의 API 키만 보여 줌
            APIKeyRow(engine: settings.refineEngine) {
                keyTick += 1
                if KeychainStore.hasKey(settings.refineEngine) { aiMessage = nil }
            }
            .id(settings.refineEngine)

            Picker("하루 사용 한도", selection: $settings.aiDailyLimit) {
                Text("제한 없음").tag(0)
                Text("5,000자").tag(5_000)
                Text("20,000자").tag(20_000)
                Text("50,000자").tag(50_000)
                Text("100,000자").tag(100_000)
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    let _ = usageTick
                    Text("이번 달 \(AIUsage.monthSentences)문장 · \(AIUsage.monthChars.formatted())자")
                    Text("오늘 \(AIUsage.todayChars.formatted())자" +
                         (settings.aiDailyLimit > 0 ? " / \(settings.aiDailyLimit.formatted())자" : ""))
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                Spacer()
                Button("초기화") {
                    AIUsage.reset()
                    usageTick += 1
                }
                .font(.footnote)
                .buttonStyle(.borderless)
            }
        } header: {
            Text("AI 번역 (선택, 유료)")
        } footer: {
            Text("끄면 전부 애플 번역(무료·오프라인)입니다. 켜면 문장이 끝날 때 AI가 앞 문장 흐름까지 보고 다듬어 바꿉니다(✨). AI가 늦거나 실패하면 애플 번역을 그대로 씁니다. 사진 번역에도 적용됩니다.")
        }
    }

    // MARK: 번역 음성

    private var voiceSection: some View {
        let lang = settings.myLang.ttsCode
        let key = "voice.\(lang)"
        let list = Speaker.voices(for: lang)
        return Section {
            Picker("\(settings.myLang.name) 목소리", selection: Binding(
                get: { let _ = voiceTick; return UserDefaults.standard.string(forKey: key) ?? "" },
                set: { id in
                    if id.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
                    else { UserDefaults.standard.set(id, forKey: key) }
                    voiceTick += 1
                })) {
                Text("자동 (가장 좋은 품질)").tag("")
                ForEach(list, id: \.identifier) { v in
                    Text("\(v.name) · \(Speaker.qualityLabel(v))").tag(v.identifier)
                }
            }
            VStack(alignment: .leading) {
                Text("읽는 속도: \(String(format: "%.2f", settings.speechRate))")
                Slider(value: $settings.speechRate, in: 0.3...0.65)
            }
            VStack(alignment: .leading) {
                Text("목소리 높이: \(String(format: "%.2f", settings.speechPitch))")
                Slider(value: $settings.speechPitch, in: 0.8...1.2)
            }
            Button {
                Speaker.shared.preview(sampleText(for: settings.myLang.id), lang: lang, rate: settings.speechRate)
            } label: {
                Label("들어보기", systemImage: "play.circle")
            }
        } header: {
            Text("번역 음성")
        } footer: {
            Text("기계적인 목소리가 싫으면 아이폰 설정 → 손쉬운 사용 → 읽기 및 말하기 → 음성 → \(settings.myLang.name)에서 '고품질/최고품질' 목소리를 내려받은 뒤 여기서 고르세요. 음성 켜기/끄기는 통역 화면 아래 스피커 버튼으로 합니다.")
        }
    }

    private func sampleText(for id: String) -> String {
        switch id {
        case "ko": return "안녕하세요. 지금 들리는 목소리로 번역을 읽어 드립니다."
        case "en", "en-GB": return "Hello. This is the voice that will read your translations."
        case "ja": return "こんにちは。この声で翻訳を読み上げます。"
        case "zh", "zh-Hant": return "你好。我会用这个声音朗读翻译。"
        default: return "Hello."
        }
    }

    // MARK: 듣기 (마이크)

    private var listenSection: some View {
        Section {
            Picker("마이크", selection: $settings.micMode) {
                ForEach(MicMode.allCases) { m in Text(m.title).tag(m) }
            }
            Toggle("읽어 주는 동안 듣기 멈춤", isOn: $settings.pauseWhileSpeaking)
        } header: {
            Text("듣기")
        } footer: {
            Text("이어폰 없이 스피커로 번역을 들을 때만 '듣기 멈춤'을 켜세요. 번역 음성이 다시 마이크로 들어가는 것을 막습니다.")
        }
    }

    // MARK: AI 대화

    private var chatSection: some View {
        Section {
            Picker("AI 대화 앱", selection: $settings.chatApp) {
                ForEach(ChatApp.allCases) { app in Text(app.title).tag(app) }
            }
        } header: {
            Text("AI 대화")
        } footer: {
            Text("메인 화면의 'AI 대화'를 누르면 고른 앱이 열립니다(구독 앱 사용, API 요금 없음).")
        }
    }

    // MARK: 정보

    private var infoSection: some View {
        Section {
            HStack {
                Text("앱 버전")
                Spacer()
                Text(appVersion).foregroundStyle(.secondary)
            }
        }
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "-"
        let b = info?["CFBundleVersion"] as? String ?? "-"
        return "\(v) (빌드 \(b))"
    }
}

struct APIKeyRow: View {
    let engine: Engine
    var onChange: () -> Void = {}
    @State private var key = ""
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(engine.shortTitle).bold()
                if saved {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.green)
                }
                Spacer()
                if let url = engine.keyURL {
                    Link("키 발급", destination: url).font(.footnote)
                }
            }
            SecureField("API 키 붙여넣기", text: $key)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit(save)
            HStack {
                Button("저장", action: save)
                    .buttonStyle(.bordered)
                Spacer()
                if saved {
                    Button("삭제", role: .destructive) {
                        KeychainStore.delete(engine.keychainKey)
                        key = ""
                        saved = false
                        onChange()
                    }
                    .buttonStyle(.borderless)
                    .font(.footnote)
                }
            }
        }
        .onAppear {
            key = KeychainStore.get(engine.keychainKey) ?? ""
            saved = !key.isEmpty
        }
    }

    private func save() {
        let v = key.trimmed
        KeychainStore.set(v, for: engine.keychainKey)
        saved = !v.isEmpty
        onChange()
    }
}
