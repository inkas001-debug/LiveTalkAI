import SwiftUI
import UIKit
import AVFoundation

// MARK: - 동시통역 화면 로직

@MainActor
final class InterpreterViewModel: ObservableObject {
    struct Line: Identifiable {
        let id = UUID()
        var original: String
        var translated: String
        var mine: Bool
        var failed = false
        var byAI = false
        var voiceSkipped = false
    }

    struct BigCard: Identifiable {
        let id = UUID()
        let text: String
    }

    @Published var lines: [Line] = [] { didSet { pipUpdate() } }
    @Published var partial = "" { didSet { pipUpdate() } }
    /// 🎧 내부 소리 (다른 앱 소리: 화면 기록 확장이 보내 줌) / 🎤 마이크
    @Published var internalMode = false
    @Published var internalConnected = false
    @Published var showInternalGuide = false

    private func pipUpdate() {
        guard internalMode, isRunning else { return }
        SubtitlePiP.shared.update(lines: lines.suffix(2).map { ($0.original, $0.translated) }, partial: partial)
    }

    /// 내부 소리용 소리 설정: 다른 앱 소리를 멈추지 않고(섞어서) 뒤에서도 계속 동작
    private func configureInternalAudio() throws {
        let s = AVAudioSession.sharedInstance()
        // 영상 재생 모드(moviePlayback)로 두면 아이폰이 Morago를 '영상 앱'으로 보고 유튜브를 멈췄음
        try s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try s.setActive(true)
        if interruptObserver == nil {
            // 유튜브가 소리를 가져가도 끝나면 조용히 다시 켬 (멈추지 않음)
            interruptObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
                MainActor.assumeIsolated {
                    guard let self, self.isRunning, self.internalMode,
                          AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
                    try? AVAudioSession.sharedInstance().setActive(true)
                }
            }
        }
    }
    private var interruptObserver: NSObjectProtocol?
    @Published var partialTranslation = ""
    @Published var isRunning = false
    @Published var myTurn = false
    @Published var routeInfo = ""
    @Published var errorMessage: String?
    @Published var bigCard: BigCard?
    @Published var photoBusy = false
    @Published var hint: String?
    /// 번역 언어팩이 없을 때 안내창
    @Published var missingPack = false
    /// 지금 소리로 읽고 있는 번역 줄
    @Published var speakingLineID: UUID?

    private let legacyStreamer = SpeechStreamer()
    private var modernStreamer: Transcribing?
    /// 지금 쓰는 음성인식 엔진
    private var streamer: Transcribing
    private let settings = AppSettings.shared
    private var routeObserver: NSObjectProtocol?

    // 실시간 미리보기 번역 상태
    private var segmentGen = 0
    private var pendingPartial: String?
    private var partialInFlight = false
    /// 화면에 먼저 표시했지만 아직 확정되지 않은 문장들 (순서대로)
    private var pendingLines: [UUID] = []

    init() {
        streamer = legacyStreamer
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) { modernStreamer = AnalyzerStreamer() }
        #endif
        Speaker.shared.onSpeakingLine = { [weak self] id in
            MainActor.assumeIsolated { self?.speakingLineID = id }
        }
        wire(legacyStreamer)
        if let m = modernStreamer { wire(m) }
        let d = detector
        legacyStreamer.onAudio = { d.feed($0) }
        modernStreamer?.onAudio = { d.feed($0) }
        detector.onReady = { [weak self] samples, rate in
            Task { @MainActor in await self?.detected(samples, rate: rate) }
        }
    }

    // MARK: 상대 언어 자동 감지 (Gemini)
    private let detector = SpokenLanguageDetector()
    private var lastTextAt = Date()
    private var detectTimer: Timer?
    private var detecting = false

    private var canAutoDetect: Bool { settings.autoDetectLang && KeychainStore.hasKey(.gemini) }

    /// 시작할 때와, 말이 들리는데 한동안 글자가 안 나올 때 감지
    private func beginAutoDetect() {
        detectTimer?.invalidate(); detectTimer = nil
        guard canAutoDetect else { detector.disarm(); return }
        lastTextAt = Date()
        hookInternalSink()
        detector.arm()
        detectTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRunning, !self.myTurn, !self.detecting, !self.detector.isArmed else { return }
                if Date().timeIntervalSince(self.lastTextAt) > 12 { self.detector.arm() }
            }
        }
    }

    private func endAutoDetect() {
        detectTimer?.invalidate(); detectTimer = nil
        detector.disarm()
    }

    /// 🎧 내부 소리는 음성인식이 직접 받으므로 감지기에도 나눠 줌
    private func hookInternalSink() {
        guard ExternalAudio.active, let inner = ExternalAudio.sink else { return }
        let d = detector
        ExternalAudio.sink = { b in inner(b); d.feed(b) }
    }

    private func detected(_ samples: [Float], rate: Double) async {
        guard isRunning, !myTurn else { return }
        detecting = true
        defer { detecting = false; lastTextAt = Date() }
        guard let lang = await SpokenLanguageDetector.ask(samples, rate: rate) else { return }
        guard isRunning, !myTurn, lang.id != settings.theirLangID, lang.id != settings.myLangID else { return }
        hint = "🌐 \(lang.name)로 들려서 바꿨어요"
        settings.theirLangID = lang.id
        restart()
    }

    private func wire(_ streamer: Transcribing) {
        streamer.onPartial = { [weak self] text in
            MainActor.assumeIsolated { self?.handlePartial(text) }
        }
        streamer.onSegmentEnd = { [weak self] text, tag in
            MainActor.assumeIsolated { self?.handleSegmentEnd(text, mine: tag == 1) }
        }
        streamer.onFinal = { [weak self] text, tag in
            MainActor.assumeIsolated { self?.handleFinal(text, mine: tag == 1) }
        }
        streamer.onError = { [weak self] msg in
            MainActor.assumeIsolated { self?.errorMessage = msg }
        }
    }

    private var sourceLang: Lang { myTurn ? settings.myLang : settings.theirLang }

    func toggleRunning() {
        if isRunning {
            stop()
        } else {
            Task { await start() }
        }
    }

    func start() async {
        if VoiceMessage.shared.running { VoiceMessage.shared.stop() }
        errorMessage = nil
        guard await checkLanguagePack() else { return }
        guard await Permissions.requestMicAndSpeech() else {
            errorMessage = "마이크와 음성인식 권한을 허용해 주세요. (아이폰 설정 → Morago)"
            return
        }
        AudioOwner.claim { [weak self] in
            MainActor.assumeIsolated { self?.stop() }
        }
        do {
            if internalMode {
                try configureInternalAudio()
                ExternalAudio.active = true
                InternalAudioServer.shared.onState = { [weak self] on in
                    self?.internalConnected = on
                    self?.hint = on ? "🎧 영상 소리를 받는 중 · 유튜브·틱톡으로 가면 PiP 자막이 떠요" : "🎧 '화면 기록 시작'을 눌러 주세요"
                }
                InternalAudioServer.shared.start()
                SubtitlePiP.shared.onMessage = { [weak self] m in self?.hint = m }
                SubtitlePiP.shared.prepare()
                showInternalGuide = true
            } else {
                ExternalAudio.active = false
                routeInfo = try AudioRouteManager.configure(micMode: settings.micMode)
            }
            myTurn = false
            try await startRecognizer()
            Speaker.shared.pauseTarget = streamer
            isRunning = true
            updateHint()

            UIApplication.shared.isIdleTimerDisabled = true
            observeRouteChanges()
            beginAutoDetect()
        } catch {
            errorMessage = error.localizedDescription
            streamer.stop()
        }
    }

    /// 새 엔진(iOS 26)을 먼저 쓰고, 안 되면 기존 엔진으로
    private func startRecognizer() async throws {
        if let modern = modernStreamer {
            streamer = modern
            streamer.tag = 0
            modern.smartSplit = settings.smartSplit && sourceLang.speechLocale.hasPrefix("en")
            hint = "음성인식 준비 중… (처음에는 언어 모델을 내려받아 조금 걸립니다)"
            do {
                try await modern.start(localeID: sourceLang.speechLocale, onDevice: true)
                hint = nil
                return
            } catch {
                modern.stop()
                hint = "새 음성인식을 쓸 수 없어 기존 방식으로 듣습니다: \(error.localizedDescription)"
            }
        }
        streamer = legacyStreamer
        streamer.tag = 0
        streamer.silenceInterval = 0.9
        try await legacyStreamer.start(localeID: sourceLang.speechLocale, onDevice: false)
    }

    func stop() {
        endAutoDetect()
        Speaker.shared.stop()
        if isRunning { streamer.flushNow() }   // 말하던 문장까지 번역(글자만)
        streamer.stop()
        if ExternalAudio.active {
            ExternalAudio.active = false
            InternalAudioServer.shared.stop()   // 연결이 끊기면 화면 기록도 끝남
            SubtitlePiP.shared.stop()
            internalConnected = false
            showInternalGuide = false
        }
        pendingLines.removeAll()
        isRunning = false
        myTurn = false
        partial = ""
        partialTranslation = ""
        pendingPartial = nil
        segmentGen += 1
        UIApplication.shared.isIdleTimerDisabled = false
        if let o = routeObserver {
            NotificationCenter.default.removeObserver(o)
            routeObserver = nil
        }
    }

    /// '내가 말하기' : 통역 중에만 동작. 내 말 한 문장이 끝나면 자동으로 상대 말 듣기로 돌아감
    func toggleMyTurn() {
        guard isRunning else { return }
        setMyTurn(!myTurn, flushFirst: true)
    }

    private func setMyTurn(_ value: Bool, flushFirst: Bool) {
        guard myTurn != value else { return }
        if flushFirst { streamer.flush() }   // 지금까지 들은 말은 이전 방향으로 번역
        myTurn = value
        streamer.tag = value ? 1 : 0
        guard isRunning else { return }
        let locale = sourceLang.speechLocale
        Task {
            do {
                try await streamer.switchLanguage(localeID: locale)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 번역 언어팩이 있는지 확인. 없으면 안내창을 띄우고 false
    func checkLanguagePack() async -> Bool {
        let state = await OfflineStatus.translation(from: settings.theirLang, to: settings.myLang)
        // AI 번역을 쓰는 중이면 언어팩 없이도 진행 (미리보기만 빠짐)
        if TranslationService.activeAIEngine != nil { return true }
        switch state {
        case .needsDownload:
            if isRunning { stop() }
            missingPack = true
            return false
        case .unsupported:
            if isRunning { stop() }
            errorMessage = "\(settings.theirLang.name) → \(settings.myLang.name) 번역은 애플 번역이 지원하지 않습니다."
            return false
        default:
            return true
        }
    }

    /// 듣는 언어가 바뀌면 음성인식 언어도 바꿈
    func languageChanged() {
        streamer.smartSplit = settings.smartSplit && sourceLang.speechLocale.hasPrefix("en")
        guard isRunning else { return }
        let locale = sourceLang.speechLocale
        Task {
            do {
                try await streamer.switchLanguage(localeID: locale)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// 원문(위쪽) 자막 전체
    var originalText: String {
        var parts = lines.map { $0.original }
        if !partial.isEmpty { parts.append(partial) }
        return parts.joined(separator: "\n")
    }

    /// 내보내기용 전체 자막
    var transcriptText: String {
        lines.map { "\($0.original)\n\($0.translated)" }.joined(separator: "\n\n")
    }

    /// 번역 음성을 아이폰 스피커로 읽으면 마이크에 섞여 원문을 놓침
    func updateHint() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let onSpeaker = outputs.contains { $0.portType == .builtInSpeaker || $0.portType == .builtInReceiver }
        hint = (isRunning && onSpeaker && settings.speakTranslation)
            ? "번역 음성이 스피커로 나오면 마이크에 섞여 원문을 놓칠 수 있어요. 이어폰을 쓰거나 위의 음성 버튼을 끄세요."
            : nil
    }

    func clear() {
        lines.removeAll()
        pendingLines.removeAll()
        partial = ""
        partialTranslation = ""
    }

    // MARK: 말하는 중 실시간 번역 (애플 내장, 무료)

    private func handlePartial(_ text: String) {
        if !text.isEmpty { lastTextAt = Date() }
        partial = text
        guard !text.isEmpty else {
            pendingPartial = nil
            return
        }
        guard settings.theirLangID != settings.myLangID else { return }
        pendingPartial = text
        guard !partialInFlight else { return }
        partialInFlight = true
        Task {
            while let t = pendingPartial {
                pendingPartial = nil
                let gen = segmentGen
                let translator = myTurn ? AppleTranslator.reverse : AppleTranslator.forward
                if let r = try? await translator.translate(t), gen == segmentGen, !partial.isEmpty {
                    partialTranslation = r
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            partialInFlight = false
        }
    }

    // 이어폰 연결/해제 시 다시 설정
    private func observeRouteChanges() {
        guard routeObserver == nil else { return }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue)
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                // 🎧 내부 소리는 화면 기록으로 받으므로 이어폰·스피커가 바뀌어도 다시 시작할 필요 없음
                // (다시 시작하면 PiP 자막 창이 닫혔음)
                if self.internalMode { return }
                if reason == .newDeviceAvailable || reason == .oldDeviceUnavailable {
                    self.restart()
                } else {
                    self.routeInfo = AudioRouteManager.routeDescription()
                }
                self.updateHint()
            }
        }
    }

    private func restart() {
        streamer.stop()
        do {
            if internalMode { try configureInternalAudio() }
            else { routeInfo = try AudioRouteManager.configure(micMode: settings.micMode) }
        } catch {
            errorMessage = error.localizedDescription
            stop()
            return
        }
        Task {
            do {
                try await startRecognizer()
                hookInternalSink()
            } catch {
                errorMessage = error.localizedDescription
                stop()
            }
        }
    }

    /// 문장 경계: 미리보기 번역과 함께 바로 화면에 올림
    private func handleSegmentEnd(_ text: String, mine: Bool) {
        let preview = partialTranslation
        segmentGen += 1
        pendingPartial = nil
        partial = ""
        partialTranslation = ""
        let line = Line(original: text, translated: preview.isEmpty ? "번역 중…" : preview + " …", mine: mine)
        lines.append(line)
        pendingLines.append(line.id)
        if mine {
            // 내 말 한 문장이 끝나면 다시 상대 말을 듣도록 자동 복귀
            setMyTurn(false, flushFirst: false)
        }
    }

    /// 확정 문장: 원문을 최종본으로 바꾸고 번역
    private func handleFinal(_ text: String, mine: Bool) {
        lastTextAt = Date()
        let id: UUID
        if pendingLines.isEmpty {
            let line = Line(original: text, translated: "번역 중…", mine: mine)
            lines.append(line)
            id = line.id
        } else {
            id = pendingLines.removeFirst()
            update(id) { $0.original = text }
        }
        let from = mine ? settings.myLang : settings.theirLang
        let to = mine ? settings.theirLang : settings.myLang
        let context = recentContext(before: id, mine: mine)
        let aiEngine = TranslationService.activeAIEngine
        if settings.aiRefine && aiEngine == nil && !AIUsage.allowed(dailyLimit: settings.aiDailyLimit) {
            hint = "오늘 AI 번역 한도에 도달해 애플 번역으로 바꿨습니다."
        }
        Task {
            // 1) 애플 번역 (빠름·무료) — 먼저 보여 줌
            var appleResult: String?
            do {
                let r: String
                if from.id == to.id {
                    r = text
                } else {
                    r = try await TranslationService.appleTranslate(text, forward: !mine)
                }
                appleResult = r
                update(id) {
                    $0.translated = r
                    $0.failed = false
                }
            } catch {
                if aiEngine == nil {
                    update(id) {
                        $0.translated = "⚠️ " + error.localizedDescription
                        $0.failed = true
                    }
                    return
                }
            }

            guard let engine = aiEngine, from.id != to.id else {
                if let r = appleResult { speakResult(r, mine: mine, to: to, id: id) }
                return
            }

            // 2) AI 로 다듬기 — 3초 안에 오면 그걸 읽어 주고, 늦으면 애플 번역을 먼저 읽음
            let aiTask = Task {
                try await TranslationService.aiTranslate(text, from: from, to: to, context: context, engine: engine)
            }
            if let ai = await TranslationService.result(of: aiTask, within: 3) {
                applyAI(ai, id: id)
                speakResult(ai, mine: mine, to: to, id: id)
                return
            }
            if let r = appleResult { speakResult(r, mine: mine, to: to, id: id) }
            // 늦게라도 (최대 12초) 오면 글자만 교체
            if let ai = await TranslationService.result(of: aiTask, within: 9) {
                applyAI(ai, id: id)
            } else if appleResult == nil {
                update(id) {
                    $0.translated = "⚠️ 번역하지 못했습니다."
                    $0.failed = true
                }
            }
        }
    }

    private func applyAI(_ text: String, id: UUID) {
        update(id) {
            $0.translated = text
            $0.byAI = true
            $0.failed = false
        }
    }

    private func speakResult(_ result: String, mine: Bool, to: Lang, id: UUID) {
        guard isRunning else { return }   // 중지·뒤로가기 후에는 읽지 않음
        if internalMode { return }        // 영상 자막은 소리로 읽지 않음 (영상 소리와 겹침)
        if mine {
            if settings.showCardForMine { bigCard = BigCard(text: result) }
            if settings.speakMine {
                Speaker.shared.speak(result, lang: to.ttsCode, rate: settings.speechRate, toSpeaker: settings.mineToSpeaker)
            }
        } else if settings.speakTranslation {
            Speaker.shared.enqueue(result, lang: to.ttsCode, baseRate: settings.speechRate, id: id) { [weak self] in
                MainActor.assumeIsolated { self?.update(id) { $0.voiceSkipped = true } }
            }
        }
    }

    /// AI 에게 참고로 보낼 직전 문장들 (같은 방향, 최대 3개)
    private func recentContext(before id: UUID, mine: Bool) -> [String] {
        guard let idx = lines.firstIndex(where: { $0.id == id }) else { return [] }
        return lines[..<idx].filter { $0.mine == mine && !$0.failed }.suffix(3).map { $0.original }
    }

    /// 메뉴판·표지판 사진 → 글자 인식 → 내 언어로 번역
    func translatePhotos(_ images: [UIImage]) {
        photoBusy = true
        Task {
            for img in images {
                let text = await ImageTools.recognizeText(in: img)
                guard !text.trimmed.isEmpty else {
                    lines.append(Line(original: "📷 사진", translated: "사진에서 글자를 찾지 못했습니다.", mine: false, failed: true))
                    continue
                }
                let line = Line(original: "📷 " + text, translated: "번역 중…", mine: false)
                lines.append(line)
                do {
                    let result = try await TranslationService.translate(
                        text, from: settings.theirLang, to: settings.myLang, forward: true, detectSource: true)
                    update(line.id) { $0.translated = result }
                } catch {
                    update(line.id) {
                        $0.translated = "⚠️ " + error.localizedDescription
                        $0.failed = true
                    }
                }
            }
            photoBusy = false
        }
    }

    private func update(_ id: UUID, _ change: (inout Line) -> Void) {
        if let i = lines.firstIndex(where: { $0.id == id }) {
            change(&lines[i])
        }
    }
}

// MARK: - 동시통역 화면 (위: 원문 / 아래: 번역)

struct InterpreterView: View {
    @EnvironmentObject var settings: AppSettings
    @ObservedObject var vm: InterpreterViewModel
    /// 첫 화면이면 뒤로 버튼 대신 설정 버튼
    var isRoot: Bool = false
    var open: (HomeView.Route) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var toastText: String?
    /// 통역 중에는 위·아래 버튼을 숨기고, 화면을 만지면 잠깐 보여 줌
    @State private var controlsVisible = true
    @State private var showVoiceMessage = false
    @State private var hideTask: Task<Void, Never>?

    private let currentSize: CGFloat = 19   // 지금 들리는 문장
    private let pastSize: CGFloat = 14      // 지나간 문장

    /// 번역 영역 배경 (밝은 보라 / 다크모드는 어두운 보라)
    private let translationFill = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.17, green: 0.13, blue: 0.24, alpha: 1)
            : UIColor(red: 0.953, green: 0.925, blue: 0.984, alpha: 1)
    })

    var body: some View {
        GeometryReader { geo in
            Group {
                if geo.size.width > geo.size.height {
                    // 가로 화면: 왼쪽 원문 / 오른쪽 번역
                    HStack(spacing: 0) {
                        pane(original: true)
                            .frame(width: geo.size.width * 0.5)
                        sideDivider
                        pane(original: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(translationFill)
                    }
                } else {
                    // 세로 화면: 위 원문 / 아래 번역
                    VStack(spacing: 0) {
                        pane(original: true)
                            .frame(height: geo.size.height * 0.47)
                        glowDivider
                        pane(original: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(translationFill)
                    }
                }
            }
            // 가운데(자막)를 누르면 위·아래 숨김, 맨 위나 맨 아래를 누르면 다시 나타남
            .simultaneousGesture(
                SpatialTapGesture().onEnded { value in
                    handleTap(y: value.location.y, height: geo.size.height)
                }
            )
        }
        .overlay(alignment: .bottom) {
            controls
                .opacity(controlsVisible ? 1 : 0)
                .allowsHitTesting(controlsVisible)
        }
        .background(translationFill.ignoresSafeArea(edges: .bottom))
        .toolbar(controlsVisible ? .visible : .hidden, for: .navigationBar)
        .animation(.easeInOut(duration: 0.25), value: controlsVisible)
        .onChange(of: vm.isRunning) {
            hideTask?.cancel()
            if vm.isRunning {
                // 통역을 시작하면 잠시 뒤 위·아래를 숨기고 자막만 보여 줌
                hideTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled, vm.isRunning else { return }
                    controlsVisible = false
                }
            } else {
                controlsVisible = true
            }
        }
        .navigationBarBackButtonHidden(true)
        .sheet(isPresented: $showVoiceMessage) { VoiceMessageView() }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if isRoot {
                    HStack(spacing: 14) {
                        Button { vm.stop(); open(.settings) } label: {
                            Image(systemName: "gearshape").font(.title3.weight(.medium)).foregroundStyle(Color.primary)
                        }
                        // 💬 채팅 음성 메시지 번역
                        Button { vm.stop(); showVoiceMessage = true } label: {
                            Image(systemName: "waveform.badge.mic").font(.title3.weight(.medium)).foregroundStyle(Color.purple)
                        }
                    }
                } else {
                    Button {
                        vm.stop()
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.title3.weight(.medium))
                            .foregroundStyle(Color.primary)
                    }
                }
            }
            ToolbarItem(placement: .principal) { languageBar }
            ToolbarItemGroup(placement: .topBarTrailing) {
                // AI 로 최종 번역 다듬기 켜기/끄기
                Button {
                    toggleAI()
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "sparkles").font(.system(size: 11))
                        Text("AI").font(.system(size: 12, weight: .bold))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(settings.aiRefine ? Color.purple : Color(.systemGray5)))
                    .foregroundStyle(settings.aiRefine ? Color.white : Color.secondary)
                }
            }
        }
        .overlay(alignment: .top) {
            if let toastText {
                Text(toastText)
                    .font(.caption)
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.black.opacity(0.75)))
                    .padding(.top, 6)
                    .transition(.opacity)
            }
        }
        .onChange(of: settings.theirLangID) {
            vm.errorMessage = nil
            Task { if await vm.checkLanguagePack() { vm.languageChanged() } }
        }
        .onChange(of: settings.myLangID) {
            vm.errorMessage = nil
            Task { _ = await vm.checkLanguagePack() }
        }
        .modifier(InternalModeOverlay(vm: vm, guide: AnyView(internalGuide)))
        .packDownloader()
        .alert("번역 언어팩이 없습니다", isPresented: $vm.missingPack) {
            Button("내려받기") { PackDownloader.shared.request(from: settings.theirLang, to: settings.myLang) }
            Button("닫기", role: .cancel) {}
        } message: {
            Text("\(settings.theirLang.name) → \(settings.myLang.name) 번역에 필요한 언어팩을 먼저 내려받아야 합니다. '내려받기'를 누르면 아이폰 다운로드 창이 뜹니다(와이파이 권장). 다 받은 뒤 다시 시작하세요. 창이 안 뜨면 아이폰 설정 → 앱 → 번역 → 언어에서 내려받으세요.")
        }
        .onDisappear {
            hideTask?.cancel()
            if !isRoot { vm.stop() }
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toastText = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            withAnimation { if toastText == text { toastText = nil } }
        }
    }

    private func toggleAI() {
        if settings.aiRefine {
            settings.aiRefine = false
            showToast("AI 다듬기 끔 · 애플 번역(무료)만 사용")
        } else if !KeychainStore.hasKey(settings.refineEngine) {
            showToast("설정 → API 키에 \(settings.refineEngine.shortTitle) 키를 넣어 주세요")
        } else {
            settings.aiRefine = true
            showToast("AI 다듬기 켬 · \(settings.refineEngine.shortTitle)")
        }
    }

    /// 누른 위치에 따라 위·아래 버튼 숨김/표시
    private func handleTap(y: CGFloat, height: CGFloat) {
        hideTask?.cancel()
        // 화면 아무 곳(가운데 포함)이나 누르면 버튼 보이기/숨기기, 보이면 잠시 뒤 다시 숨김
        guard vm.isRunning else { controlsVisible = true; return }
        controlsVisible.toggle()
        if controlsVisible {
            hideTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                guard !Task.isCancelled, vm.isRunning else { return }
                controlsVisible = false
            }
        }
    }

    // MARK: 상단 언어 선택 (영어 ▾  ⇄  한국어 ▾)

    private var languageBar: some View {
        HStack(spacing: 18) {
            languageMenu(selection: $settings.theirLangID, name: settings.theirLang.name)
            Button {
                settings.swapLanguages()
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color.purple)
            }
            languageMenu(selection: $settings.myLangID, name: settings.myLang.name)
        }
    }

    private func languageMenu(selection: Binding<String>, name: String) -> some View {
        Menu {
            Picker("언어", selection: selection) {
                ForEach(Lang.all) { l in Text(l.name).tag(l.id) }
            }
        } label: {
            HStack(spacing: 4) {
                Text(name).font(.headline.weight(.regular))
                Image(systemName: "arrowtriangle.down.fill").font(.system(size: 9))
            }
            .foregroundStyle(Color.primary)
        }
    }

    // MARK: 원문 / 번역 영역

    private func pane(original: Bool) -> some View {
        let live = original ? vm.partial : vm.partialTranslation
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if vm.lines.isEmpty && vm.partial.isEmpty {
                        Text(original
                             ? "원문 자막\n아래 보라색 버튼을 누르면 들리는 말이 여기에 나타납니다."
                             : "번역 자막\n번역이 여기에 나타납니다.")
                            .font(.system(size: pastSize + 1))
                            .foregroundStyle(Color(.systemGray2))
                            .padding(.top, 24)
                    }
                    ForEach(Array(vm.lines.enumerated()), id: \.element.id) { index, line in
                        let isCurrent = index == vm.lines.count - 1 && live.isEmpty
                        Group {
                            if original {
                                Text(line.original)
                            } else {
                                translatedText(line)
                            }
                        }
                            // 지금 줄: 원문·번역 같은 크기로 크게·굵게, 연보라 배경, 아래 한 줄 띄움
                            .font(.system(size: isCurrent ? currentSize + 2 : pastSize,
                                          weight: isCurrent ? .bold : .regular))
                            .lineSpacing(isCurrent ? 4 : 2)
                            .foregroundStyle(original && line.id == vm.speakingLineID
                                             ? Color.blue
                                             : color(for: line, isCurrent: isCurrent))
                            .animation(.easeInOut(duration: 0.25), value: vm.speakingLineID)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(isCurrent ? 10 : 0)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(isCurrent ? Color(red: 0.937, green: 0.906, blue: 1.0) : Color.clear))
                            .padding(.bottom, isCurrent ? 22 : 0)
                            .textSelection(.enabled)
                            .animation(.easeOut(duration: 0.2), value: isCurrent)
                    }
                    if !live.isEmpty {
                        Text(live)
                            .font(.system(size: currentSize + 2, weight: .bold))
                            .lineSpacing(4)
                            .foregroundStyle(Color.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color(red: 0.937, green: 0.906, blue: 1.0)))
                            .padding(.bottom, 22)
                    }
                    // 아래쪽은 떠 있는 버튼에 가리지 않도록 여백
                    Color.clear.frame(height: original ? 8 : 64).id("end")
                }
                .padding(.horizontal, 18)
                .padding(.top, 6)
            }
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .mask(
                // 위쪽 끝은 흐리게 사라지도록
                LinearGradient(stops: [.init(color: .clear, location: 0),
                                       .init(color: .black, location: 0.07),
                                       .init(color: .black, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            )
            .onChange(of: vm.lines.count) { scrollToEnd(proxy) }
            .onChange(of: vm.partial) { scrollToEnd(proxy) }
            .onChange(of: vm.partialTranslation) { scrollToEnd(proxy) }
            .onChange(of: vm.lines.last?.translated) { scrollToEnd(proxy) }
        }
    }

    /// 번역 줄: AI가 다듬었으면 ✨, 음성을 건너뛰었으면 ⏭
    private func translatedText(_ line: InterpreterViewModel.Line) -> Text {
        var t = Text(line.translated)
        if line.byAI { t = Text("\(t) \(Image(systemName: "sparkles"))") }
        if line.voiceSkipped { t = Text("\(t) \(Image(systemName: "forward.end"))") }
        return t
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.2)) {
            proxy.scrollTo("end", anchor: .bottom)
        }
    }

    /// 지금 말하는 문장은 진하게, 지난 문장은 회색
    private func color(for line: InterpreterViewModel.Line, isCurrent: Bool) -> Color {
        if line.failed { return Color.red }
        return isCurrent ? Color.primary : Color(.systemGray)
    }

    /// 가로 화면용 세로 구분선
    private var sideDivider: some View {
        Capsule()
            .fill(Color.purple.opacity(vm.isRunning ? 0.55 : 0.3))
            .frame(width: 4)
            .blur(radius: 2)
            .mask(LinearGradient(colors: [.clear, .white, .white, .clear], startPoint: .top, endPoint: .bottom))
            .frame(width: 8)
            .animation(.easeInOut(duration: 0.4), value: vm.isRunning)
    }

    private var glowDivider: some View {
        ZStack {
            Rectangle()
                .fill(translationFill)
                .frame(height: 10)
                .offset(y: 5)
            Capsule()
                .fill(Color.purple.opacity(vm.isRunning ? 0.55 : 0.3))
                .frame(height: 5)
                .blur(radius: 2.5)
                .mask(
                    LinearGradient(colors: [.clear, .white, .white, .clear],
                                   startPoint: .leading, endPoint: .trailing)
                )
                .animation(.easeInOut(duration: 0.4), value: vm.isRunning)
        }
        .frame(height: 10)
    }

    // MARK: 아래 버튼 (음성 켜기/끄기 · 시작/일시정지 · 더보기)

    private var controls: some View {
        VStack(spacing: 10) {
            if let e = vm.errorMessage {
                notice(e, color: Color.red)
            } else if let h = vm.hint {
                notice(h, color: Color.orange)
            }
            HStack {
                if isRoot {
                    circleButton("camera") { vm.stop(); open(.photo) }
                        .opacity(vm.isRunning ? 0.35 : 1).disabled(vm.isRunning)
                    Spacer()
                }
                Button {
                    settings.speakTranslation.toggle()
                    if !settings.speakTranslation { Speaker.shared.stop() }
                    vm.updateHint()
                } label: {
                    Image(systemName: settings.speakTranslation ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(Color.primary)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(Color(.systemBackground)))
                        .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
                }

                Spacer()

                // 누르기: 시작/멈춤 · 길게 누르기: 🎤 마이크 / 🎧 내부 소리(다른 앱 소리)
                Menu {
                    Button { vm.internalMode = false } label: {
                        Label("🎤 마이크" + (vm.internalMode ? "" : "  ✓"), systemImage: "mic")
                    }
                    Button { vm.internalMode = true } label: {
                        Label("🎧 내부 소리 (유튜브·틱톡 등)" + (vm.internalMode ? "  ✓" : ""), systemImage: "headphones")
                    }
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: vm.isRunning ? "pause.fill" : (vm.internalMode ? "headphones" : "mic.fill"))
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(Color.white)
                            .frame(width: 52, height: 52)
                            .background(Circle().fill(Color(red: 0.55, green: 0.33, blue: 0.93)))
                            .shadow(color: Color.purple.opacity(0.3), radius: 6, y: 2)
                        Text(vm.internalMode ? "🎧" : "🎤").font(.system(size: 10))
                            .frame(width: 18, height: 18).background(Circle().fill(Color.white))
                            .offset(x: 4, y: -4)
                    }
                } primaryAction: {
                    if vm.isRunning && vm.internalMode && !vm.internalConnected { vm.showInternalGuide = true; return }
                    vm.toggleRunning()
                }
                .disabled(vm.isRunning && false)

                Spacer()

                Menu {
                    Button {
                        UIPasteboard.general.string = vm.originalText
                        showToast("\(settings.theirLang.name) 자막을 복사했습니다")
                    } label: {
                        Label("\(settings.theirLang.name) 자막 복사", systemImage: "doc.on.doc")
                    }
                    .disabled(vm.lines.isEmpty && vm.partial.isEmpty)
                    ShareLink(item: vm.transcriptText) {
                        Label("자막 내보내기", systemImage: "square.and.arrow.up")
                    }
                    .disabled(vm.lines.isEmpty)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color.primary)
                        .frame(width: 38, height: 38)
                        .background(Circle().fill(Color(.systemBackground)))
                        .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
                }
                if isRoot {
                    Spacer()
                    circleButton("person.2") { vm.stop(); open(.conversation) }
                        .opacity(vm.isRunning ? 0.35 : 1).disabled(vm.isRunning)
                }
            }
            .padding(.horizontal, isRoot ? 24 : 44)
        }
        .padding(.bottom, 6)
    }

    /// 🎧 내부 소리 시작 안내: 화면 기록(방송) 시작 버튼
    private var internalGuide: some View {
        VStack(spacing: 14) {
            Text("🎧 영상 소리 번역").font(.headline)
            if vm.internalConnected {
                Text("✓ 영상 소리를 받고 있어요").foregroundStyle(Color.purple).font(.subheadline.bold())
                Text("이제 유튜브·틱톡·X로 가서 영상을 틀면, 작은 PiP 창에 자막이 떠요. PiP 창은 끌어서 옮기거나 크기를 바꿀 수 있어요.")
                    .font(.footnote).multilineTextAlignment(.center)
                Button("PiP 자막 지금 띄우기") { SubtitlePiP.shared.start(); vm.showInternalGuide = false }
                    .buttonStyle(.borderedProminent)
            } else {
                Text("1. 아래 동그란 버튼을 누르고 '방송 시작'을 눌러 주세요 (Morago 자막이 골라져 있어요)")
                    .font(.footnote)
                BroadcastPicker().frame(width: 64, height: 64)
                    .background(Circle().fill(Color.purple.opacity(0.15)))
                Text("2. 3초 뒤 녹화가 시작되면 유튜브·틱톡으로 가서 영상을 틀어 주세요.\n3. 끌 때는 Morago에서 멈추거나, 상단의 빨간 녹화 표시를 눌러 끄세요.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("넷플릭스처럼 녹화를 막는 앱은 소리가 들어오지 않아요. 자막은 소리로 읽지 않아요.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(24)
    }

    private func circleButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.primary)
                .frame(width: 38, height: 38)
                .background(Circle().fill(Color(.systemBackground)))
                .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
        }
    }

    private func notice(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color(.systemBackground).opacity(0.9)))
            .padding(.horizontal, 20)
    }
}

struct LineCard: View {
    let line: InterpreterViewModel.Line

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(line.original)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(line.translated)
                .font(.title3)
                .fontWeight(.semibold)
                .foregroundStyle(line.failed ? Color.red : Color.primary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(line.mine ? Color.orange.opacity(0.15) : Color(.secondarySystemBackground))
        )
        .textSelection(.enabled)
    }
}

/// 상대방에게 보여 주는 큰 글씨 화면
struct BigCardView: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Text(text)
                .font(.system(size: 40, weight: .bold))
                .foregroundStyle(Color.white)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.3)
                .padding(24)
        }
        .overlay(alignment: .bottom) {
            Text("화면을 누르면 닫힙니다")
                .font(.footnote)
                .foregroundStyle(Color.gray)
                .padding(.bottom, 30)
        }
        .contentShape(Rectangle())
        .onTapGesture { dismiss() }
    }
}


/// 🎧 내부 소리: PiP 자막 미리보기 + 화면 기록 시작 안내 (본문 식을 짧게 하려고 따로 둠)
struct InternalModeOverlay: ViewModifier {
    @ObservedObject var vm: InterpreterViewModel
    let guide: AnyView
    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topLeading) { preview }
            .sheet(isPresented: $vm.showInternalGuide) { guide.presentationDetents([.medium]) }
    }
    @ViewBuilder private var preview: some View {
        // PiP 자막 미리보기 (PiP는 화면에 있는 층에서만 시작할 수 있어서 작게 보여 둠)
        if vm.internalMode && vm.isRunning {
            PiPLayerView()
                .frame(width: 128, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.purple.opacity(0.5)))
                .padding(8)
                .onTapGesture { SubtitlePiP.shared.start() }
                .overlay(alignment: .bottomLeading) { pipControls.offset(x: 8, y: 40) }
        }
    }
    /// PiP 창 크기 조절: 줄 수(창 높이)와 글자 크기
    private var pipControls: some View {
        HStack(spacing: 6) {
            Menu {
                Button("작게 · 1줄") { pip.pairs = 1; bump += 1 }
                Button("보통 · 2줄") { pip.pairs = 2; bump += 1 }
                Button("크게 · 3줄") { pip.pairs = 3; bump += 1 }
            } label: { chip("창 \(pip.pairs)줄") }
            Button { pip.scale = max(0.7, pip.scale - 0.15); bump += 1 } label: { chip("가−") }
            Button { pip.scale = min(1.6, pip.scale + 0.15); bump += 1 } label: { chip("가+") }
        }
        .id(bump)
    }
    private var pip: SubtitlePiP { SubtitlePiP.shared }
    @State private var bump = 0
    private func chip(_ t: String) -> some View {
        Text(t).font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.purple.opacity(0.15), in: Capsule()).foregroundStyle(.purple)
    }
}
