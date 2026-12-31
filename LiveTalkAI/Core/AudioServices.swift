import Foundation
import AVFoundation
import Speech

// MARK: - 권한

enum Permissions {
    static func requestMicAndSpeech() async -> Bool {
        let mic = await AVAudioApplication.requestRecordPermission()
        let speech: Bool = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
        return mic && speech
    }
}

// MARK: - 마이크를 동시에 하나의 화면만 쓰도록 조정

enum AudioOwner {
    private static var stopper: (() -> Void)?

    static func claim(_ stop: @escaping () -> Void) {
        let previous = stopper
        stopper = nil
        previous?()
        stopper = stop
    }
}

// MARK: - 오디오 경로 (AirPods / 일반 블루투스 / 아이폰 마이크)

enum AudioRouteManager {

    static func isAirPodsConnected() -> Bool {
        let s = AVAudioSession.sharedInstance()
        let outputs = s.currentRoute.outputs.contains { $0.portName.localizedCaseInsensitiveContains("AirPods") }
        let inputs = (s.availableInputs ?? []).contains { $0.portName.localizedCaseInsensitiveContains("AirPods") }
        return outputs || inputs
    }

    /// 오디오 세션 설정. 반환값은 현재 마이크/출력 설명.
    @discardableResult
    static func configure(micMode: MicMode) throws -> String {
        let s = AVAudioSession.sharedInstance()
        let airpods = isAirPodsConnected()
        let useBluetoothMic = (micMode == .bluetooth) || (micMode == .auto && airpods)

        // A2DP: 이어폰으로 고음질 출력 / defaultToSpeaker: 이어폰 없을 때 스피커로
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP, .defaultToSpeaker, .mixWithOthers]
        if useBluetoothMic {
            options.insert(.allowBluetooth)
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                // iOS 26: AirPods 고음질 녹음 (지원 안 하면 자동으로 일반 블루투스 마이크로)
                options.insert(.bluetoothHighQualityRecording)
            }
            #endif
        }

        try s.setCategory(.playAndRecord, mode: .default, options: options)
        try s.setActive(true, options: [])
        try? s.overrideOutputAudioPort(.none)   // 대화 번역의 '스피커 고정'이 남지 않게

        let inputs = s.availableInputs ?? []
        if useBluetoothMic {
            if let bt = inputs.first(where: {
                $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE ||
                $0.portName.localizedCaseInsensitiveContains("AirPods")
            }) {
                try? s.setPreferredInput(bt)
            }
        } else if let mic = inputs.first(where: { $0.portType == .builtInMic }) {
            try? s.setPreferredInput(mic)
        }
        return routeDescription()
    }

    static func routeDescription() -> String {
        let r = AVAudioSession.sharedInstance().currentRoute
        let i = r.inputs.map { $0.portName }.joined(separator: ", ")
        let o = r.outputs.map { $0.portName }.joined(separator: ", ")
        return "마이크: \(i.isEmpty ? "없음" : i)  ·  출력: \(o.isEmpty ? "없음" : o)"
    }
}

// MARK: - 실시간 음성인식 (문장 단위로 끊어서 전달)

enum StreamerError: LocalizedError {
    case unsupported(String), unavailable, noInput
    var errorDescription: String? {
        switch self {
        case .unsupported(let l): return "이 언어(\(l))는 음성인식을 지원하지 않습니다."
        case .unavailable: return "음성인식을 지금 사용할 수 없습니다. 인터넷 연결을 확인하세요."
        case .noInput: return "마이크 입력을 찾을 수 없습니다."
        }
    }
}

final class BufferSink {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var _paused = false

    var paused: Bool {
        get { lock.withLock { _paused } }
        set { lock.withLock { _paused = newValue } }
    }

    func set(_ r: SFSpeechAudioBufferRecognitionRequest?) {
        lock.withLock { request = r }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            if !_paused { request?.append(buffer) }
        }
    }
}

final class SpeechStreamer {
    /// 말하는 중간 결과 (빈 문자열이면 지움)
    var onPartial: ((String) -> Void)?
    /// 문장 경계 — 화면에 바로 표시하기 위한 임시 문장 (tag: 0 상대, 1 나)
    var onSegmentEnd: ((String, Int) -> Void)?
    /// 확정된 문장 (onSegmentEnd 와 같은 순서로 하나씩 옴)
    var onFinal: ((String, Int) -> Void)?
    var onError: ((String) -> Void)?
    /// 마이크 소리 (녹음용, 오디오 스레드에서 호출)
    var onAudio: ((AVAudioPCMBuffer) -> Void)?

    var silenceInterval: TimeInterval = 1.2
    /// 쉬지 않고 계속 말할 때(뉴스 등) 강제로 문장을 나누는 기준
    var maxSegmentSeconds: TimeInterval = 10
    var maxSegmentChars = 140
    /// 지금 듣는 말의 표시 (0: 상대, 1: 나)
    var tag = 0
    var smartSplit = false   // 예전 엔진에서는 사용 안 함

    private struct Pending {
        var text: String
        var tag: Int
        var done = false
        var task: SFSpeechRecognitionTask?
    }

    private let engine = AVAudioEngine()
    private let sink = BufferSink()
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var currentRequest: SFSpeechAudioBufferRecognitionRequest?
    private var generation = 0
    private var currentText = ""
    private var segmentStart = Date()
    private var silenceTimer: Timer?
    private var onDevice = false
    private var errorCount = 0
    private var pending: [Int: Pending] = [:]
    private var pendingOrder: [Int] = []
    private(set) var isRunning = false

    var paused: Bool {
        get { sink.paused }
        set { sink.paused = newValue }
    }

    func start(localeID: String, onDevice: Bool) throws {
        stop()
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: localeID)) else {
            throw StreamerError.unsupported(localeID)
        }
        guard rec.isAvailable else { throw StreamerError.unavailable }
        recognizer = rec
        self.onDevice = onDevice

        // 🎧 내부 소리: 마이크 대신 방송 확장이 보내 주는 소리
        if ExternalAudio.active {
            let sink = self.sink
            ExternalAudio.sink = { b in sink.append(b) }
            isRunning = true
            errorCount = 0
            startTask()
            return
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw StreamerError.noInput }
        input.removeTap(onBus: 0)
        let sink = self.sink
        let audio = self.onAudio
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            sink.append(buffer)
            audio?(buffer)
        }
        engine.prepare()
        try engine.start()
        isRunning = true
        errorCount = 0
        startTask()
    }

    /// 듣는 언어 바꾸기 (마이크는 계속 켜둠)
    func switchLanguage(localeID: String) throws {
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: localeID)) else {
            throw StreamerError.unsupported(localeID)
        }
        recognizer = rec
        finalizeSegment(emit: false)
    }

    /// 지금까지 들은 말을 문장으로 나눔 (확정은 잠시 뒤 onFinal 로)
    func flush() {
        finalizeSegment(emit: true)
    }

    /// 기다리지 않고 지금 들은 말까지 모두 바로 확정
    func flushNow() {
        resolveAllPending()
        let text = currentText.trimmed
        silenceTimer?.invalidate()
        silenceTimer = nil
        task?.cancel()
        task = nil
        currentRequest?.endAudio()
        currentRequest = nil
        sink.set(nil)
        currentText = ""
        generation += 1
        if isRunning { startTask() }
        onPartial?("")
        if !text.isEmpty { onFinal?(text, tag) }
    }

    func stop() {
        resolveAllPending()
        silenceTimer?.invalidate()
        silenceTimer = nil
        generation += 1
        task?.cancel()
        task = nil
        currentRequest?.endAudio()
        currentRequest = nil
        sink.set(nil)
        if ExternalAudio.active { ExternalAudio.sink = nil }
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        isRunning = false
        currentText = ""
    }

    private func startTask() {
        guard isRunning, let rec = recognizer else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if onDevice && rec.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
        }
        currentRequest = req
        sink.set(req)
        generation += 1
        let gen = generation
        currentText = ""
        segmentStart = Date()

        task = rec.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = (error != nil)
            DispatchQueue.main.async {
                guard let self else { return }
                if gen == self.generation {
                    self.handleCurrent(text: text, isFinal: isFinal, failed: failed)
                } else if let p = self.pending[gen], !p.done {
                    // 이미 나눈 문장: 마지막 단어까지 포함된 최종 결과로 교체
                    if let text, !text.trimmed.isEmpty { self.pending[gen]?.text = text }
                    if isFinal || failed { self.resolve(gen) }
                }
            }
        }
    }

    private func handleCurrent(text: String?, isFinal: Bool, failed: Bool) {
        if let text, text != currentText {
            currentText = text
            errorCount = 0
            onPartial?(text)
            scheduleSilenceTimer()
            // 쉬지 않고 이어지는 말은 일정 길이마다 나눔
            if !isFinal && (Date().timeIntervalSince(segmentStart) > maxSegmentSeconds || text.count > maxSegmentChars) {
                finalizeSegment(emit: true)
                return
            }
        }
        if isFinal {
            finalizeSegment(emit: true, alreadyFinal: true)
        } else if failed {
            handleError()
        }
    }

    private func scheduleSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: silenceInterval, repeats: false) { [weak self] _ in
            self?.finalizeSegment(emit: true)
        }
    }

    private func handleError() {
        if !currentText.trimmed.isEmpty {
            finalizeSegment(emit: true, alreadyFinal: true)
            return
        }
        // 무음 등으로 끊긴 경우 조용히 다시 시작
        errorCount += 1
        generation += 1
        task?.cancel()
        task = nil
        currentRequest?.endAudio()
        currentRequest = nil
        sink.set(nil)
        if errorCount == 6 {
            onError?("음성인식이 계속 끊깁니다. 인터넷 연결이나 '기기 내 음성인식' 설정을 확인하세요.")
        }
        let delay = errorCount > 5 ? 2.0 : 0.3
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isRunning, self.task == nil else { return }
            self.startTask()
        }
    }

    /// 문장 나누기: 새 인식을 바로 시작해 소리를 놓치지 않고,
    /// 이전 인식은 끝까지 마무리하게 둬서 마지막 단어까지 받음
    private func finalizeSegment(emit: Bool, alreadyFinal: Bool = false) {
        silenceTimer?.invalidate()
        silenceTimer = nil
        let text = currentText.trimmed
        let oldGen = generation
        let oldTask = task
        let oldRequest = currentRequest
        task = nil
        currentRequest = nil
        currentText = ""

        if emit && !text.isEmpty {
            pending[oldGen] = Pending(text: text, tag: tag, done: alreadyFinal, task: oldTask)
            pendingOrder.append(oldGen)
            if alreadyFinal {
                oldTask?.cancel()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.resolve(oldGen)
                }
            }
        } else {
            oldTask?.cancel()
        }

        if isRunning {
            startTask()          // 새 요청이 곧바로 소리를 받음
        } else {
            generation += 1
            sink.set(nil)
        }
        oldRequest?.endAudio()   // 이전 요청은 받은 소리까지만 마무리

        onPartial?("")
        if emit && !text.isEmpty { onSegmentEnd?(text, tag) }
        flushResolved()
    }

    private func resolve(_ gen: Int) {
        guard let p = pending[gen], !p.done else { return }
        pending[gen]?.done = true
        p.task?.cancel()
        flushResolved()
    }

    private func resolveAllPending() {
        for g in pendingOrder {
            pending[g]?.done = true
            pending[g]?.task?.cancel()
        }
        flushResolved()
    }

    /// 순서대로 확정된 문장 전달
    private func flushResolved() {
        while let first = pendingOrder.first, let p = pending[first], p.done {
            pendingOrder.removeFirst()
            pending[first] = nil
            let text = p.text.trimmed
            if !text.isEmpty { onFinal?(text, p.tag) }
        }
    }
}

// MARK: - 음성 출력 (TTS)

final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = Speaker()

    private let synth = AVSpeechSynthesizer()
    private var restoreRoute = false
    /// 말하는 동안 일시정지할 음성인식 (설정에서 켠 경우)
    weak var pauseTarget: Transcribing?

    override init() {
        super.init()
        synth.delegate = self
    }

    func speak(_ text: String, lang: String, rate: Float, toSpeaker: Bool = false) {
        let clean = text.trimmed
        guard !clean.isEmpty else { return }
        let u = AVSpeechUtterance(string: clean)
        u.voice = Speaker.voice(for: lang)
        u.pitchMultiplier = AppSettings.shared.speechPitch
        u.postUtteranceDelay = 0.05
        u.rate = max(AVSpeechUtteranceMinimumSpeechRate, min(AVSpeechUtteranceMaximumSpeechRate, rate))
        if toSpeaker {
            try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
            restoreRoute = true
        }
        synth.speak(u)
    }

    var isSpeaking: Bool { synth.isSpeaking }

    func stop() {
        queue.removeAll()
        queueActive = false
        speakingLine = nil
        synth.stopSpeaking(at: .immediate)
    }

    // MARK: 통역용 읽기 대기줄 (긴 문장·밀린 줄은 빠르게, 너무 밀리면 오래된 줄 건너뛰기)

    private struct QueueItem {
        let id: UUID?
        let text: String
        let lang: String
        let baseRate: Float
        let adaptive: Bool
        let onSkip: (() -> Void)?
    }

    private var queue: [QueueItem] = []
    private var queueActive = false
    /// 지금 읽고 있는 번역 줄이 바뀔 때 (nil = 읽는 중 아님)
    var onSpeakingLine: ((UUID?) -> Void)?
    private var speakingLine: UUID? {
        didSet {
            if speakingLine != oldValue {
                onSpeakingLine?(speakingLine)
                NotificationCenter.default.post(name: .speakingLineChanged, object: speakingLine)
            }
        }
    }
    /// 기다리는 줄이 이보다 많으면 가장 오래된 줄을 건너뜀 (3줄 이상 밀리면)
    private let maxWaiting = 2

    /// adaptive: 긴 문장·밀린 줄을 빠르게 읽기 (동시통역용). 대화 번역은 false
    func enqueue(_ text: String, lang: String, baseRate: Float, id: UUID? = nil,
                 adaptive: Bool = true, onSkip: (() -> Void)? = nil) {
        let clean = text.trimmed
        guard !clean.isEmpty else { return }
        queue.append(QueueItem(id: id, text: clean, lang: lang, baseRate: baseRate, adaptive: adaptive, onSkip: onSkip))
        while queue.count > maxWaiting {
            let dropped = queue.removeFirst()
            dropped.onSkip?()
        }
        if !queueActive && !synth.isSpeaking {
            speakNextFromQueue()
        }
    }

    private func speakNextFromQueue() {
        guard !queue.isEmpty else {
            queueActive = false
            return
        }
        let item = queue.removeFirst()
        queueActive = true
        speakingLine = item.id
        // 속도 = 설정 속도 × 문장 길이 보정 × 밀린 줄 보정 (최대 +25%)
        var factor: Float = 1
        let length = item.adaptive ? item.text.count : 0
        if length > 80 { factor *= 1.2 } else if length > 40 { factor *= 1.1 }
        if item.adaptive && !queue.isEmpty { factor *= 1.10 }
        factor = min(factor, 1.25)
        let u = AVSpeechUtterance(string: item.text)
        u.voice = Speaker.voice(for: item.lang)
        u.pitchMultiplier = AppSettings.shared.speechPitch
        u.postUtteranceDelay = 0.05
        u.rate = max(AVSpeechUtteranceMinimumSpeechRate,
                     min(AVSpeechUtteranceMaximumSpeechRate, item.baseRate * factor))
        synth.speak(u)
    }

    /// 설정의 '들어보기': 무음 스위치가 켜져 있어도 들리도록 재생 전용으로 잠깐 전환
    func preview(_ text: String, lang: String, rate: Float) {
        let session = AVAudioSession.sharedInstance()
        stop()
        // 통역용(마이크) 설정이 남아 있으면 스피커로 나갈 수 있어서 재생 전용으로 바꿈
        // 재생 전용은 연결된 블루투스 이어폰(버즈·AirPods)으로 자동 출력됨
        try? session.overrideOutputAudioPort(.none)
        restoreRoute = false
        try? session.setCategory(.playback, mode: .spokenAudio, options: [])
        try? session.setActive(true)
        speak(text, lang: lang, rate: rate)
    }

    // MARK: 목소리 고르기

    /// 그 언어의 목소리 목록 (좋은 품질 순)
    static func voices(for lang: String) -> [AVSpeechSynthesisVoice] {
        let code = String(lang.prefix(2))
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == lang || $0.language.hasPrefix(code + "-") }
            .sorted { rank($0) > rank($1) }
    }

    private static func rank(_ v: AVSpeechSynthesisVoice) -> Int {
        var r: Int
        switch v.quality {
        case .premium: r = 300
        case .enhanced: r = 200
        default: r = 100
        }
        if v.voiceTraits.contains(.isNoveltyVoice) { r -= 150 }   // 장난감 목소리 제외
        return r
    }

    /// 설정에서 고른 목소리, 없으면 가장 좋은 품질
    static func voice(for lang: String) -> AVSpeechSynthesisVoice? {
        if let id = UserDefaults.standard.string(forKey: "voice.\(lang)"),
           let v = AVSpeechSynthesisVoice(identifier: id) {
            return v
        }
        return voices(for: lang).first ?? AVSpeechSynthesisVoice(language: lang)
    }

    static func qualityLabel(_ v: AVSpeechSynthesisVoice) -> String {
        switch v.quality {
        case .premium: return "최고품질"
        case .enhanced: return "고품질"
        default: return "기본"
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            if AppSettings.shared.pauseWhileSpeaking { self.pauseTarget?.paused = true }
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finished()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finished()
    }

    private func finished() {
        DispatchQueue.main.async {
            // 대기줄에 남은 번역이 있으면 이어서 읽음 (새 문장은 다시 기본 속도부터)
            if !self.queue.isEmpty {
                self.speakNextFromQueue()
                return
            }
            self.queueActive = false
            self.speakingLine = nil
            guard !self.synth.isSpeaking else { return }
            if self.restoreRoute {
                try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
                self.restoreRoute = false
            }
            self.pauseTarget?.paused = false
        }
    }
}

extension Notification.Name {
    /// 지금 읽고 있는 줄이 바뀜 (object: UUID?)
    static let speakingLineChanged = Notification.Name("speakingLineChanged")
}
