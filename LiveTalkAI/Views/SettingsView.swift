import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var routeInfo = AudioRouteManager.routeDescription()

    var body: some View {
        Form {
            languageSection
            aiSection
            interpreterSection
            voiceSection
            chatSection
            keySection
            modelSection
            audioSection
        }
        .navigationTitle("설정")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: 언어

    private var languageSection: some View {
        Section("언어") {
            Picker("상대 언어", selection: $settings.theirLangID) {
                ForEach(Lang.all) { l in Text(l.name).tag(l.id) }
            }
            Picker("내 언어", selection: $settings.myLangID) {
                ForEach(Lang.all) { l in Text(l.name).tag(l.id) }
            }
            Button {
                settings.swapLanguages()
            } label: {
                Label("두 언어 바꾸기", systemImage: "arrow.left.arrow.right")
            }
        }
    }

    // MARK: AI 번역 (선택, 유료)

    @State private var usageTick = 0
    @State private var aiMessage: String?

    private var aiSection: some View {
        Section {
            Toggle("AI로 최종 번역 다듬기", isOn: Binding(
                get: { settings.aiRefine },
                set: { on in
                    if on && !KeychainStore.hasKey(settings.refineEngine) {
                        aiMessage = "\(settings.refineEngine.shortTitle) API 키를 아래 'API 키'에 먼저 넣어 주세요."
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
                    Text(e.shortTitle + (KeychainStore.hasKey(e) ? "" : " (키 없음)")).tag(e)
                }
            }
            Picker("하루 사용 한도", selection: $settings.aiDailyLimit) {
                Text("제한 없음").tag(0)
                Text("5,000자").tag(5_000)
                Text("20,000자").tag(20_000)
                Text("50,000자").tag(50_000)
                Text("100,000자").tag(100_000)
            }
            VStack(alignment: .leading, spacing: 4) {
                let _ = usageTick
                Text("이번 달: \(AIUsage.monthSentences)문장 · \(AIUsage.monthChars.formatted())자")
                Text("오늘: \(AIUsage.todayChars.formatted())자" +
                     (settings.aiDailyLimit > 0 ? " / \(settings.aiDailyLimit.formatted())자" : ""))
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            Button("사용량 초기화") {
                AIUsage.reset()
                usageTick += 1
            }
            .font(.footnote)
        } header: {
            Text("AI 번역 (선택, 유료)")
        } footer: {
            Text("끄면 전부 애플 번역(무료·오프라인)입니다. 켜면 말하는 동안은 애플 번역으로 빠르게 보여 주고, 문장이 끝나면 AI가 앞 문장 흐름까지 보고 다듬어 바꿉니다(✨ 표시). AI가 늦거나 실패하면 애플 번역을 그대로 씁니다. 한도를 넘으면 그날은 자동으로 애플 번역만 씁니다. 사진 번역에도 같은 설정이 적용됩니다.")
        }
        .onReceive(NotificationCenter.default.publisher(for: .aiUsageChanged)) { _ in usageTick += 1 }
    }

    // MARK: 통역

    private var interpreterSection: some View {
        Section {
            Toggle("새 음성인식 엔진 (iOS 26, 빠른 말·뉴스에 강함)", isOn: $settings.useNewRecognizer)
            Toggle("말하는 중 실시간 번역 미리보기 (무료)", isOn: $settings.livePartial)
            Picker("마이크", selection: $settings.micMode) {
                ForEach(MicMode.allCases) { m in Text(m.title).tag(m) }
            }
            Toggle("번역을 이어폰으로 읽어 주기", isOn: $settings.speakTranslation)
            Toggle("내 말 번역을 소리로 읽기", isOn: $settings.speakMine)
            Toggle("내 말 번역은 아이폰 스피커로", isOn: $settings.mineToSpeaker)
            Toggle("내 말 번역을 큰 글씨로 보여 주기", isOn: $settings.showCardForMine)
            VStack(alignment: .leading) {
                Text("읽는 속도: \(String(format: "%.2f", settings.speechRate))")
                Slider(value: $settings.speechRate, in: 0.3...0.65)
            }
            VStack(alignment: .leading) {
                Text("문장 끊는 간격: \(String(format: "%.1f", settings.silenceSeconds))초")
                Slider(value: $settings.silenceSeconds, in: 0.6...3.0, step: 0.1)
            }
            Toggle("기기 내 음성인식 (오프라인)", isOn: $settings.onDeviceSpeech)
            Toggle("읽어 주는 동안 듣기 멈춤", isOn: $settings.pauseWhileSpeaking)
        } header: {
            Text("동시통역")
        } footer: {
            Text("실시간 미리보기는 항상 애플 내장 번역(기기 내, 무료)으로 보여 주고, 문장이 끝나면 선택한 번역 엔진의 결과로 바뀝니다. 스피커로 크게 읽을 때는 '읽어 주는 동안 듣기 멈춤'을 켜면 번역 음성이 다시 마이크로 들어가는 것을 막을 수 있습니다. 이어폰을 쓰면 꺼 두세요.")
        }
    }

    // MARK: 번역 음성 (목소리)

    @State private var voiceTick = 0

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
                Text("목소리 높이: \(String(format: "%.2f", settings.speechPitch))")
                Slider(value: $settings.speechPitch, in: 0.8...1.2)
            }
            Button {
                Speaker.shared.speak(sampleText(for: settings.myLang.id), lang: lang, rate: settings.speechRate)
            } label: {
                Label("들어보기", systemImage: "play.circle")
            }
        } header: {
            Text("번역 음성 (목소리)")
        } footer: {
            Text("기계적인 목소리가 싫으면 아이폰 설정 → 손쉬운 사용 → 읽기 및 말하기 → 음성 → \(settings.myLang.name)에서 '고품질/최고품질' 목소리를 내려받은 뒤 여기서 고르세요. 내려받은 뒤 이 화면을 다시 열면 목록에 나타납니다.")
        }
    }

    private func sampleText(for id: String) -> String {
        switch id {
        case "ko": return "안녕하세요. 지금 들리는 목소리로 번역을 읽어 드립니다."
        case "en": return "Hello. This is the voice that will read your translations."
        case "ja": return "こんにちは。この声で翻訳を読み上げます。"
        case "zh": return "你好。我会用这个声音朗读翻译。"
        default: return "Hello."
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
            Text("메인 화면의 'AI 대화'를 누르면 고른 앱이 열립니다. 구독 중인 앱을 쓰므로 API 요금이 들지 않습니다. 앱이 설치되어 있지 않으면 웹 버전이 열립니다.")
        }
    }

    // MARK: API 키

    private var keySection: some View {
        Section {
            ForEach(Engine.aiEngines) { e in
                APIKeyRow(engine: e)
            }
        } header: {
            Text("API 키 (AI 번역용)")
        } footer: {
            Text("번역 엔진을 애플 대신 AI로 고를 때만 필요합니다. 키는 이 아이폰의 키체인에 암호화되어 저장되고, GitHub나 다른 곳으로 보내지지 않습니다.")
        }
    }

    // MARK: 모델

    private var modelSection: some View {
        Section {
            ForEach(Engine.aiEngines) { e in
                VStack(alignment: .leading, spacing: 6) {
                    Text(e.shortTitle).bold()
                    HStack {
                        Text("대화").font(.footnote).frame(width: 36, alignment: .leading)
                        TextField(e.defaultChatModel, text: Binding(
                            get: { settings.chatModel(for: e) },
                            set: { settings.setChatModel($0, for: e) }))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote.monospaced())
                    }
                    HStack {
                        Text("번역").font(.footnote).frame(width: 36, alignment: .leading)
                        TextField(e.defaultTranslateModel, text: Binding(
                            get: { settings.translateModel(for: e) },
                            set: { settings.setTranslateModel($0, for: e) }))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote.monospaced())
                    }
                }
            }
            Button("모델 이름 모두 기본값으로") { settings.resetModels() }
        } header: {
            Text("모델 이름")
        } footer: {
            Text("API 오류에 '모델을 찾을 수 없음'이 나오면 각 회사 문서에서 최신 모델 이름을 확인해 바꿔 주세요.")
        }
    }

    // MARK: 오디오 상태

    private var audioSection: some View {
        Section {
            Text(routeInfo).font(.footnote)
            Button("다시 확인") { routeInfo = AudioRouteManager.routeDescription() }
        } header: {
            Text("현재 오디오 연결")
        } footer: {
            Text("앱 버전 \(appVersion)")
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
    }
}
