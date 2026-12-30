import Foundation
import AVFoundation
import Speech

/// 음성인식 엔진 공통 형태 (기존 SFSpeechRecognizer / iOS 26 SpeechAnalyzer)
protocol Transcribing: AnyObject {
    var onPartial: ((String) -> Void)? { get set }
    var onSegmentEnd: ((String, Int) -> Void)? { get set }
    var onFinal: ((String, Int) -> Void)? { get set }
    var onError: ((String) -> Void)? { get set }
    var onAudio: ((AVAudioPCMBuffer) -> Void)? { get set }
    var tag: Int { get set }
    var paused: Bool { get set }
    var silenceInterval: TimeInterval { get set }
    /// 영어 긴 문장을 안전한 지점에서 먼저 나누기
    var smartSplit: Bool { get set }
    var isRunning: Bool { get }
    func start(localeID: String, onDevice: Bool) async throws
    func switchLanguage(localeID: String) async throws
    func flush()
    func flushNow()
    func stop()
}

extension SpeechStreamer: Transcribing {}

#if compiler(>=6.2)

/// 마이크 소리를 SpeechAnalyzer 가 원하는 형식으로 바꿔 넣어 줌 (오디오 스레드에서 호출)
@available(iOS 26.0, *)
final class AnalyzerFeeder {
    private let lock = NSLock()
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var target: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var _paused = false

    var paused: Bool {
        get { lock.withLock { _paused } }
        set { lock.withLock { _paused = newValue } }
    }

    func configure(target: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation) {
        lock.withLock {
            self.target = target
            self.continuation = continuation
            self.converter = nil
        }
    }

    func finish() {
        lock.withLock {
            continuation?.finish()
            continuation = nil
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            guard !_paused, let cont = continuation, let target else { return }
            guard let out = convert(buffer, to: target) else { return }
            cont.yield(AnalyzerInput(buffer: out))
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
            converter?.primeMethod = .none
        }
        guard let converter else { return nil }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        if status == .error || out.frameLength == 0 { return nil }
        return out
    }
}

/// iOS 26 새 음성인식 (메모·음성메모 앱과 같은 엔진)
/// - 기기 안에서 동작, 무료, 긴 연속 발화·멀리서 나는 소리에 강함
/// - 인식을 끊고 다시 시작하지 않으므로 문장 사이 말을 놓치지 않음
@available(iOS 26.0, *)
final class AnalyzerStreamer: Transcribing {
    var onPartial: ((String) -> Void)?
    var onSegmentEnd: ((String, Int) -> Void)?
    var onFinal: ((String, Int) -> Void)?
    var onError: ((String) -> Void)?
    var onAudio: ((AVAudioPCMBuffer) -> Void)?
    var tag = 0
    var silenceInterval: TimeInterval = 1.2   // 이 엔진은 스스로 문장을 나눔 (사용 안 함)
    var smartSplit = false
    /// 지금 문장에서 이미 먼저 내보낸 단어 수
    private var emittedWords = 0

    var paused: Bool {
        get { feeder.paused }
        set { feeder.paused = newValue }
    }

    private let engine = AVAudioEngine()
    private let feeder = AnalyzerFeeder()
    private var analyzer: SpeechAnalyzer?
    private var resultsTask: Task<Void, Never>?
    private var volatileText = ""
    private var runID = 0
    private var localeID = ""
    private(set) var isRunning = false

    /// 이 언어의 음성인식 모델이 기기에 설치되어 있는지
    static func isModelInstalled(_ id: String) async -> Bool? {
        guard let locale = try? await resolveLocale(id) else { return nil }   // nil = 지원 안 함
        let installed = await SpeechTranscriber.installedLocales
        return installed.contains { $0.identifier(.bcp47) == locale.identifier(.bcp47) }
    }

    /// 음성인식 모델 내려받기
    static func downloadModel(_ id: String) async throws {
        let locale = try await resolveLocale(id)
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [], attributeOptions: [])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
    }

    static func resolveLocale(_ id: String) async throws -> Locale {
        let wanted = Locale(identifier: id)
        let supported = await SpeechTranscriber.supportedLocales
        let bcp = wanted.identifier(.bcp47)
        if let m = supported.first(where: { $0.identifier(.bcp47) == bcp }) { return m }
        if let lang = wanted.language.languageCode,
           let m = supported.first(where: { $0.language.languageCode == lang }) { return m }
        throw StreamerError.unsupported(id)
    }

    func start(localeID: String, onDevice: Bool) async throws {
        stop()
        runID += 1
        let myRun = runID
        self.localeID = localeID

        let locale = try await Self.resolveLocale(localeID)
        let transcriber = SpeechTranscriber(locale: locale,
                                            transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults],
                                            attributeOptions: [])
        // 처음 쓰는 언어면 음성 모델을 내려받음 (한 번만)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        guard myRun == runID else { return }

        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw StreamerError.noInput
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        feeder.configure(target: format, continuation: continuation)
        self.analyzer = analyzer

        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    let isFinal = result.isFinal
                    DispatchQueue.main.async {
                        self?.handle(text: text, isFinal: isFinal, run: myRun)
                    }
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    guard let self, self.runID == myRun else { return }
                    self.onError?("음성인식 오류: \(message)")
                }
            }
        }

        try await analyzer.start(inputSequence: stream)

        // 🎧 내부 소리: 마이크 대신 방송 확장이 보내 주는 소리
        if ExternalAudio.active {
            ExternalAudio.sink = { [feeder] b in feeder.feed(b) }
            isRunning = true
            return
        }
        let input = engine.inputNode
        let micFormat = input.outputFormat(forBus: 0)
        guard micFormat.sampleRate > 0, micFormat.channelCount > 0 else { throw StreamerError.noInput }
        input.removeTap(onBus: 0)
        let feeder = self.feeder
        let audio = self.onAudio
        input.installTap(onBus: 0, bufferSize: 4096, format: micFormat) { buffer, _ in
            feeder.feed(buffer)
            audio?(buffer)
        }
        engine.prepare()
        try engine.start()
        isRunning = true
    }

    func switchLanguage(localeID: String) async throws {
        let wasRunning = isRunning
        flushNow()
        stop()
        if wasRunning { try await start(localeID: localeID, onDevice: true) }
    }

    /// 지금까지 들은 말을 문장으로 확정해 달라고 요청
    func flush() {
        let a = analyzer
        Task { try? await a?.finalize(through: nil) }
    }

    /// 기다리지 않고 지금 들은 말을 바로 확정 (중지 직전에 사용)
    func flushNow() {
        let t = volatileText.trimmed
        volatileText = ""
        onPartial?("")
        if !t.isEmpty {
            onSegmentEnd?(t, tag)
            onFinal?(t, tag)
        }
    }

    func stop() {
        runID += 1
        if ExternalAudio.active { ExternalAudio.sink = nil }
        feeder.finish()
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        resultsTask?.cancel()
        resultsTask = nil
        let a = analyzer
        analyzer = nil
        if let a {
            Task { try? await a.finalizeAndFinishThroughEndOfInput() }
        }
        isRunning = false
        volatileText = ""
        emittedWords = 0
    }

    private func handle(text: String, isFinal: Bool, run: Int) {
        guard run == runID else { return }
        let words = SafeSplitter.words(text)
        var remaining = emittedWords < words.count ? Array(words[emittedWords...]) : []
        if isFinal {
            // 먼저 내보낸 부분을 뺀 나머지만 확정
            emittedWords = 0
            volatileText = ""
            onPartial?("")
            let rest = remaining.joined(separator: " ").trimmed
            if !rest.isEmpty {
                onSegmentEnd?(rest, tag)
                onFinal?(rest, tag)
            }
            return
        }
        // 말하는 도중: 안전한 지점이 생기면 그 앞부분을 먼저 확정
        if smartSplit, let cut = SafeSplitter.splitIndex(remaining) {
            let chunk = remaining[..<cut].joined(separator: " ").trimmed
            emittedWords += cut
            remaining = Array(remaining[cut...])
            if !chunk.isEmpty {
                onPartial?("")
                onSegmentEnd?(chunk, tag)
                onFinal?(chunk, tag)
            }
        }
        volatileText = remaining.joined(separator: " ")
        onPartial?(volatileText)
    }
}

#endif
