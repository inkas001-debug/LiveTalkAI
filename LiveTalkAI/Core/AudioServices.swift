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
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP, .defaultToSpeaker]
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
    /// 한 문장이 끝났을 때
    var onFinal: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var silenceInterval: TimeInterval = 1.2

    private let engine = AVAudioEngine()
    private let sink = BufferSink()
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var currentRequest: SFSpeechAudioBufferRecognitionRequest?
    private var generation = 0
    private var currentText = ""
    private var silenceTimer: Timer?
    private var onDevice = false
    private var errorCount = 0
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

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw StreamerError.noInput }
        input.removeTap(onBus: 0)
        let sink = self.sink
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            sink.append(buffer)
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

    /// 지금까지 들은 말을 문장으로 확정
    func flush() {
        finalizeSegment(emit: true)
    }

    func stop() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        generation += 1
        task?.cancel()
        task = nil
        currentRequest?.endAudio()
        currentRequest = nil
        sink.set(nil)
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

        task = rec.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = (error != nil)
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                if let text, text != self.currentText {
                    self.currentText = text
                    self.errorCount = 0
                    self.onPartial?(text)
                    self.scheduleSilenceTimer()
                }
                if isFinal {
                    self.finalizeSegment(emit: true)
                } else if failed {
                    self.handleError()
                }
            }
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
            finalizeSegment(emit: true)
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

    private func finalizeSegment(emit: Bool) {
        silenceTimer?.invalidate()
        silenceTimer = nil
        let text = currentText.trimmed
        generation += 1
        task?.cancel()
        task = nil
        currentRequest?.endAudio()
        currentRequest = nil
        sink.set(nil)
        currentText = ""
        if isRunning { startTask() }
        onPartial?("")
        if emit && !text.isEmpty { onFinal?(text) }
    }
}

// MARK: - 음성 출력 (TTS)

final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = Speaker()

    private let synth = AVSpeechSynthesizer()
    private var restoreRoute = false
    /// 말하는 동안 일시정지할 음성인식 (설정에서 켠 경우)
    weak var pauseTarget: SpeechStreamer?

    override init() {
        super.init()
        synth.delegate = self
    }

    func speak(_ text: String, lang: String, rate: Float, toSpeaker: Bool = false) {
        let clean = text.trimmed
        guard !clean.isEmpty else { return }
        let u = AVSpeechUtterance(string: clean)
        u.voice = AVSpeechSynthesisVoice(language: lang)
        u.rate = max(AVSpeechUtteranceMinimumSpeechRate, min(AVSpeechUtteranceMaximumSpeechRate, rate))
        if toSpeaker {
            try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.speaker)
            restoreRoute = true
        }
        synth.speak(u)
    }

    func stop() {
        synth.stopSpeaking(at: .immediate)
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
            guard !self.synth.isSpeaking else { return }
            if self.restoreRoute {
                try? AVAudioSession.sharedInstance().overrideOutputAudioPort(.none)
                self.restoreRoute = false
            }
            self.pauseTarget?.paused = false
        }
    }
}
