import SwiftUI
import AVFoundation

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var usageTick = 0
    @State private var keyTick = 0
    @State private var aiMessage: String?
    @State private var voiceTick = 0
    @State private var kbMessage: String?
    @State private var testing = false
    @State private var testMessage: String?

    private func sendToKeyboard() {
        settings.syncShared()
        UIPasteboard.general.string = SharedStore.exportString()
        let name = settings.aiRefine ? settings.refineEngine.shortTitle : "애플 AI"
        kbMessage = "키보드용 설정(\(name))을 복사했어요. 채팅 앱에서 Morago 키보드의 보라색 '붙여넣기'를 한 번 누르면 키보드도 \(name)로 바뀝니다."
    }

    private func testEngine() {
        let e = settings.refineEngine
        guard KeychainStore.hasKey(e) else { testMessage = "\(e.shortTitle) API 키를 먼저 넣어 주세요"; return }
        testing = true; testMessage = nil
        let model = settings.translateModel(for: e)
        let start = Date()
        Task {
            do {
                let r = try await AIClient.complete(engine: e, model: model, system: "Reply with exactly: OK",
                                                    turns: [AITurn(role: "user", text: "ping", images: [])], maxTokens: 16)
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                testMessage = "✓ \(e.shortTitle) 연결 성공 · \(model) · \(ms)ms" + (r.isEmpty ? "" : "")
            } catch {
                testMessage = "✗ 연결 실패: \(error.localizedDescription)"
            }
            testing = false
        }
    }

    var body: some View {
        Form {
            keyboardSection
            aiSection
            voiceSection
            listenSection
            infoSection
        }
        .navigationTitle("설정")
        .navigationBarTitleDisplayMode(.inline)
        .onReceive(NotificationCenter.default.publisher(for: .aiUsageChanged)) { _ in usageTick += 1 }
        // 엔진을 바꾸면 키보드용 설정도 바로 복사해 둠 → 키보드에서 '붙여넣기' 한 번이면 같은 엔진
        .onChange(of: settings.refineEngine) { sendToKeyboard() }
    }

    // MARK: Morago 키보드 (채팅 도우미)

    private var keyboardSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("채팅 앱에서 한국어로 쓴 답장을 현지 말투로 바꿔 넣고, 복사한 상대 메시지를 번역해 답장까지 추천합니다.")
                    .font(.footnote)
                Text("켜는 법: 아이폰 설정 → 일반 → 키보드 → 키보드 → 새로운 키보드 추가 → Morago → Morago를 눌러 '전체 접근 허용' 켜기")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("쓰는 법: 평소 키보드로 한국어 답장을 쓰고 🌐로 Morago 키보드로 바꾼 뒤 '현지 말로 바꾸기' → 골라서 누르면 입력칸의 글이 바뀝니다.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("키보드 오른쪽 위 엔진 이름이 여기서 고른 엔진과 다르면: 아래 '키보드에 설정 보내기'를 누른 뒤 Morago 키보드의 보라색 '붙여넣기' 버튼을 누르면 언어·AI 키를 가져갑니다.")
                    .font(.footnote).foregroundStyle(Color.orange)
            }
            Button("키보드에 설정 보내기 (언어·AI 키)") { sendToKeyboard() }
            if let kbMessage { Text(kbMessage).font(.footnote).foregroundStyle(Color.purple) }
            Button("아이폰 설정 열기") {
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            }
        } header: { Text("Morago 키보드 (채팅 도우미)") }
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

            // 연결 테스트: 키와 모델로 짧은 질문을 보내 봄
            Button {
                testEngine()
            } label: {
                HStack {
                    Label("연결 테스트", systemImage: "antenna.radiowaves.left.and.right")
                    if testing { Spacer(); ProgressView() }
                }
            }
            .disabled(testing)
            if let testMessage {
                Text(testMessage).font(.footnote)
                    .foregroundStyle(testMessage.hasPrefix("✓") ? Color.green : Color.red)
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    let _ = usageTick
                    Text("이번 달 \(AIUsage.monthSentences)문장 · \(AIUsage.monthChars.formatted())자")
                    Text("오늘 \(AIUsage.todayChars.formatted())자")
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
            if let v = { let _ = voiceTick; return Speaker.voice(for: lang) }() {
                Text("통역에서 읽는 목소리: \(v.name) · \(Speaker.qualityLabel(v))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button {
                Speaker.shared.preview(sampleText(for: settings.myLang.id), lang: lang, rate: AVSpeechUtteranceDefaultSpeechRate)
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
            Toggle("긴 문장 빨리 나누기 (영어)", isOn: $settings.smartSplit)
            Toggle("상대 언어 자동 감지 (Gemini·OpenAI·DeepSeek)", isOn: $settings.autoDetectLang)
        } header: {
            Text("듣기")
        } footer: {
            Text("'상대 언어 자동 감지'를 켜면 처음 몇 초를 설정 엔진(Claude면 키가 있는 Gemini·OpenAI·DeepSeek)으로 들어 보고 상대 언어를 알아서 바꿉니다(말이 한동안 글자로 안 나오면 다시 감지). 이어폰 없이 스피커로 번역을 들을 때만 '듣기 멈춤'을 켜세요. '긴 문장 빨리 나누기'는 영어를 들을 때 쉼표나 and/but/so처럼 뜻이 끊기지 않는 곳에서 먼저 번역해 음성이 덜 밀리게 합니다(문장이 쪼개져 번역이 조금 어색해질 수 있음). 번역 음성은 긴 문장·밀린 줄일수록 자동으로 조금 빠르게 읽고(최대 +25%), 3줄 이상 밀리면 오래된 줄은 건너뜁니다(⏭ 표시, 자막은 남음).")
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
        AppSettings.shared.syncShared()
        saved = !v.isEmpty
        onChange()
    }
}
