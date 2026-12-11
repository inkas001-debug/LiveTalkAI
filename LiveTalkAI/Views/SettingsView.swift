import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @State private var routeInfo = AudioRouteManager.routeDescription()

    var body: some View {
        Form {
            languageSection
            interpreterSection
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

    // MARK: 통역

    private var interpreterSection: some View {
        Section {
            Picker("번역 엔진", selection: $settings.translateEngine) {
                ForEach(Engine.allCases) { e in Text(e.title).tag(e) }
            }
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

    // MARK: AI 대화

    private var chatSection: some View {
        Section("AI 대화") {
            Picker("AI 엔진", selection: $settings.chatEngine) {
                ForEach(Engine.aiEngines) { e in Text(e.title).tag(e) }
            }
            Toggle("답변을 소리로 읽어 주기", isOn: $settings.speakChatReply)
            Toggle("음성 입력이 끝나면 바로 보내기", isOn: $settings.autoSendVoice)
            VStack(alignment: .leading, spacing: 6) {
                Text("AI 성격·지시문").font(.footnote).foregroundStyle(.secondary)
                TextEditor(text: $settings.chatSystemPrompt)
                    .frame(minHeight: 90)
                Button("기본값으로") {
                    settings.chatSystemPrompt = AppSettings.defaultSystemPrompt
                }
                .font(.footnote)
                .buttonStyle(.borderless)
            }
        }
    }

    // MARK: API 키

    private var keySection: some View {
        Section {
            ForEach(Engine.aiEngines) { e in
                APIKeyRow(engine: e)
            }
        } header: {
            Text("API 키")
        } footer: {
            Text("키는 이 아이폰의 키체인에 암호화되어 저장되고, GitHub나 다른 곳으로 보내지지 않습니다. 사용하는 엔진의 키만 넣으면 됩니다.")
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
