import Foundation
import AVFoundation
import Speech
import UIKit
import UserNotifications

/// 채팅 앱(탠덤·헬로톡 등)의 음성 메시지를 듣고 번역
/// - 스피커 모드: 아이폰 마이크로 들음 (음성 메시지를 스피커로 재생)
/// - 이어폰 모드: 화면 기록(방송) 확장이 보내 주는 앱 소리를 들음 (이어폰으로 들어도 됨)
/// 말이 끝나면 알림으로 번역을 보여 주고, 원문을 복사해 둠 → Morago 키보드 '복사한 상대 메시지 번역 · 답장 추천'
@MainActor
final class VoiceMessage: ObservableObject {
    static let shared = VoiceMessage()

    enum Mode: String { case mic, broadcast }
    struct Item: Identifiable, Codable, Equatable {
        var id = UUID()
        var date = Date()
        var original: String
        var translated: String
        var language: String
        /// 저장한 음성 파일 이름 (Documents/voicemsgs/)
        var file: String?
    }

    @Published private(set) var running = false
    @Published private(set) var mode: Mode = .mic
    @Published private(set) var status = ""
    @Published private(set) var hearing = false
    @Published private(set) var connected = false
    @Published var items: [Item] = [] { didSet { saveList() } }
    @Published private(set) var playingID: UUID?
    /// 번역을 알림(팝업)으로도 보여 줄지 (기본: 끔)
    @Published var showNotice: Bool = UserDefaults.standard.bool(forKey: "vm.notice") {
        didSet {
            UserDefaults.standard.set(showNotice, forKey: "vm.notice")
            if showNotice { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
        }
    }
    private var player: AVAudioPlayer?
    private var playerDelegate: PlayerDelegate?

    init() {
        if let d = try? Data(contentsOf: Self.listURL), let list = try? JSONDecoder().decode([Item].self, from: d) {
            items = list
            // 예전에 잘못 저장된 'None' 같은 빈 메시지는 정리
            let junk = Set(list.filter { Self.isEmptyAnswer($0.original) }.map(\.id))
            if !junk.isEmpty { delete(junk) }
        }
    }

    // MARK: 목록 저장 · 음성 다시 듣기 · 지우기

    private static var folder: URL {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("voicemsgs", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    private static var listURL: URL { folder.appendingPathComponent("list.json") }
    private func saveList() { try? JSONEncoder().encode(items).write(to: Self.listURL, options: .atomic) }

    func play(_ it: Item) {
        if playingID == it.id { stopPlaying(); return }
        stopPlaying()
        guard let f = it.file, let p = try? AVAudioPlayer(contentsOf: Self.folder.appendingPathComponent(f)) else { return }
        if !running { try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers]) }
        try? AVAudioSession.sharedInstance().setActive(true)
        collector.paused = true   // 다시 듣는 소리를 또 번역하지 않게
        let d = PlayerDelegate { [weak self] in Task { @MainActor in self?.stopPlaying() } }
        p.delegate = d
        playerDelegate = d
        player = p
        playingID = it.id
        p.play()
    }

    func stopPlaying() {
        player?.stop(); player = nil; playerDelegate = nil
        playingID = nil
        // 재생 소리가 다 사라진 뒤 다시 듣기
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.playingID == nil else { return }
            self.collector.paused = false
        }
    }

    func delete(_ ids: Set<UUID>) {
        if let p = playingID, ids.contains(p) { stopPlaying() }
        for it in items where ids.contains(it.id) {
            if let f = it.file { try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(f)) }
        }
        items.removeAll { ids.contains($0.id) }
    }

    func deleteAll() { delete(Set(items.map(\.id))) }

    private var engine = AVAudioEngine()
    private var silence = AVAudioPlayerNode()
    private var watchdog: Timer?
    private var configObs: NSObjectProtocol?
    private var lastFrames = 0
    /// 소리 신호가 들어오는지 (마이크/화면 기록)
    @Published private(set) var signal = false
    @Published private(set) var level: Float = 0
    private let collector = Collector()
    private var interruptObs: NSObjectProtocol?

    // MARK: 시작 / 멈춤

    func start(_ m: Mode) {
        stop()
        mode = m
        if showNotice { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in } }
        collector.reset(threshold: m == .mic ? 0.006 : 0.0025)
        // 매번 새 엔진 (스피커 모드에서 쓴 마이크 설정이 이어폰 모드를 막지 않게)
        engine = AVAudioEngine()
        silence = AVAudioPlayerNode()
        collector.onSegment = { [weak self] samples, rate in
            Task { @MainActor in self?.process(samples, rate: rate) }
        }
        collector.onLevel = { [weak self] speaking in
            Task { @MainActor in if self?.hearing != speaking { self?.hearing = speaking } }
        }
        do {
            let s = AVAudioSession.sharedInstance()
            if m == .mic {
                try startMic()
                status = "🎤 듣는 중 · 채팅 앱에서 음성 메시지를 스피커로 재생하세요"
            } else {
                // 앱이 뒤에서도 계속 돌도록 소리 없는 재생을 켜 둠
                try s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
                try s.setActive(true)
                startSilence()
                ExternalAudio.active = true
                let c = collector
                ExternalAudio.sink = { b in c.feed(b) }
                InternalAudioServer.shared.onState = { [weak self] on in
                    guard let self else { return }
                    self.connected = on
                    self.status = on ? "🎧 듣는 중 · 채팅 앱에서 음성 메시지를 재생하세요 (이어폰 OK)"
                                     : "아래 동그란 버튼 → '방송 시작'을 눌러 주세요"
                }
                InternalAudioServer.shared.start()
                status = "아래 동그란 버튼 → '방송 시작'을 눌러 주세요"
            }
            observeInterruptions()
            running = true
            startWatchdog()
        } catch {
            status = "시작하지 못했어요: \(error.localizedDescription)"
            stop()
        }
    }

    /// 다른 앱이 음성을 재생해도 끊기지 않게 섞어서 씀
    private func startMic() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try s.setActive(true)
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { throw NSError(domain: "Morago", code: 1, userInfo: [NSLocalizedDescriptionKey: "마이크를 쓸 수 없어요"]) }
        input.removeTap(onBus: 0)
        let c = collector
        input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { buf, _ in c.feed(buf) }
        engine.prepare()
        try engine.start()
        if configObs == nil {
            // 소리 경로가 바뀌면(이어폰·다른 앱 재생) 엔진이 멈추므로 다시 켬
            configObs = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.revive() }
            }
        }
    }

    /// 멈춘 소리 받기를 다시 켬
    private func revive() {
        guard running else { return }
        if mode == .mic {
            if !engine.isRunning {
                engine.inputNode.removeTap(onBus: 0)
                engine = AVAudioEngine()
                try? startMic()
            }
        } else {
            try? AVAudioSession.sharedInstance().setActive(true)
            if !engine.isRunning { try? engine.start() }
            if !silence.isPlaying { silence.play() }
        }
    }

    /// 2초마다: 엔진이 멈췄으면 다시 켜고, 소리 신호가 들어오는지 표시
    private func startWatchdog() {
        watchdog?.invalidate()
        lastFrames = collector.frames
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.running else { return }
                self.revive()
                let f = self.collector.frames
                self.signal = f > self.lastFrames
                self.lastFrames = f
                self.level = self.collector.peak
            }
        }
    }

    func stop() {
        watchdog?.invalidate(); watchdog = nil
        signal = false
        collector.flush()
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        silence.stop()
        if mode == .broadcast || ExternalAudio.active {
            ExternalAudio.active = false
            ExternalAudio.sink = nil
            InternalAudioServer.shared.onState = nil
            InternalAudioServer.shared.stop()
        }
        connected = false
        hearing = false
        if running { status = "멈췄어요" }
        running = false
    }

    private func startSilence() {
        if !engine.attachedNodes.contains(silence) { engine.attach(silence) }
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        engine.connect(silence, to: engine.mainMixerNode, format: fmt)
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 44100) else { return }
        buf.frameLength = 44100   // 0으로 채워진 1초
        try? engine.start()
        silence.scheduleBuffer(buf, at: nil, options: .loops)
        silence.play()
    }

    private func observeInterruptions() {
        guard interruptObs == nil else { return }
        interruptObs = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
            MainActor.assumeIsolated {
                guard let self, self.running, AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
                try? AVAudioSession.sharedInstance().setActive(true)
                if !self.engine.isRunning { try? self.engine.start() }
                if self.mode == .broadcast { self.silence.play() }
            }
        }
    }

    // MARK: 받아쓰기 + 번역

    private func process(_ samples: [Float], rate: Double) {
        let wav = Self.wav16k(samples, rate: rate)
        status = "번역하는 중…"
        Task {
            let r = await transcribe(wav)
            guard var r, !Self.isEmptyAnswer(r.original) else {
                status = running ? "잘 안 들렸어요 · 다시 재생해 보세요" : status
                return
            }
            let name = r.id.uuidString + ".wav"
            if (try? wav.write(to: Self.folder.appendingPathComponent(name))) != nil { r.file = name }
            items.insert(r, at: 0)
            UIPasteboard.general.string = r.original
            if showNotice { notify(r) }
            if running { status = "✓ 번역했어요 · 원문을 복사해 뒀어요" }
        }
    }

    func transcribe(_ wav: Data) async -> Item? {
        let s = AppSettings.shared
        let e = AudioTranscriber.engine
        // OpenAI · DeepSeek: 받아쓰기 → 아이폰에서 언어 알아내기 → 번역(설정 엔진)
        if let e, e != .gemini {
            if let text = try? await AudioTranscriber.transcribe(wav, with: e), !Self.isEmptyAnswer(text) {
                let src = LanguageDetect.detect(text)
                if src?.id == s.myLang.id { return Item(original: text, translated: text, language: s.myLang.name) }
                let tr = (try? await TranslationService.translate(text, from: src ?? s.theirLang, to: s.myLang,
                                                                  forward: true, detectSource: src == nil)) ?? ""
                return Item(original: text, translated: tr, language: src?.name ?? "")
            }
        }
        if e == .gemini || (e != nil && KeychainStore.hasKey(.gemini)) {
            if var r = try? await gemini(wav, model: s.translateModel(for: .gemini), to: s.myLang) {
                // 번역이 내 언어가 아니면(예: 영어로 옴) 다시 번역
                if let got = LanguageDetect.detect(r.translated), got.id != s.myLang.id {
                    let src = LanguageDetect.detect(r.original) ?? s.theirLang
                    if let t = try? await TranslationService.translate(r.original, from: src, to: s.myLang, forward: true, detectSource: true) {
                        r.translated = t
                    }
                }
                return r
            }
        }
        // 애플: 상대 언어로 받아쓰고 번역
        guard let text = try? await appleRecognize(wav, locale: s.theirLang.speechLocale), !text.isEmpty else { return nil }
        let tr = (try? await TranslationService.translate(text, from: s.theirLang, to: s.myLang, forward: true)) ?? ""
        return Item(original: text, translated: tr, language: s.theirLang.name)
    }

    private func gemini(_ wav: Data, model: String, to: Lang) async throws -> Item? {
        guard let key = KeychainStore.get(Engine.gemini.keychainKey)?.trimmed, !key.isEmpty else { return nil }
        let prompt = """
        This is a voice message from a chat app. Transcribe exactly what is said in its original language, then translate it into \(to.englishName) (\(to.name)). The TR line MUST be written in \(to.englishName).
        Answer in exactly 3 plain lines, no other text:
        LANG: language name in \(to.englishName)
        TEXT: the transcription
        TR: the translation in \(to.englishName)
        If there is no speech, answer only: NONE
        """
        let body: [String: Any] = [
            "contents": [["role": "user", "parts": [
                ["inline_data": ["mime_type": "audio/wav", "data": wav.base64EncodedString()]],
                ["text": prompt],
            ]]],
        ]
        let name = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        var req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(name):generateContent")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 30
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cands = json["candidates"] as? [[String: Any]],
              let content = cands.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else { return nil }
        let out = parts.compactMap { ($0["thought"] as? Bool) == true ? nil : $0["text"] as? String }.joined()
        if out.trimmingCharacters(in: .whitespacesAndNewlines).uppercased().hasPrefix("NONE") { return nil }
        var lang = "", text = "", tr = ""
        for raw in out.split(separator: "\n") {
            let l = raw.trimmingCharacters(in: .whitespaces)
            func val(_ p: String) -> String? {
                l.uppercased().hasPrefix(p) ? String(l.dropFirst(p.count)).trimmingCharacters(in: .whitespaces) : nil
            }
            if let v = val("LANG:") { lang = v } else if let v = val("TEXT:") { text = v } else if let v = val("TR:") { tr = v }
        }
        guard !Self.isEmptyAnswer(text), !Self.isEmptyAnswer(tr) else { return nil }
        return Item(original: text, translated: tr, language: lang)
    }

    /// 말이 없을 때 AI가 보내는 답 (None, 없음, (silence) 등)
    nonisolated static func isEmptyAnswer(_ s: String) -> Bool {
        let t = s.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .。!！?？\"'()[]（）【】-—_*`~").union(.whitespacesAndNewlines))
        if t.isEmpty { return true }
        let empties: Set<String> = ["none", "n/a", "na", "null", "nil", "no speech", "silence", "no audio", "inaudible",
                                    "unintelligible", "music", "noise", "background noise", "없음", "소리 없음", "음성 없음",
                                    "无", "没有", "无语音", "なし", "無音", "sin voz", "nada"]
        return empties.contains(t)
    }

    private func appleRecognize(_ wav: Data, locale: String) async throws -> String {
        if SFSpeechRecognizer.authorizationStatus() != .authorized {
            _ = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
        }
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: locale)), rec.isAvailable else { return "" }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voicemsg-\(UUID().uuidString).wav")
        try wav.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let req = SFSpeechURLRecognitionRequest(url: url)
        req.shouldReportPartialResults = false
        return try await withCheckedThrowingContinuation { c in
            let gate = ResumeGate()
            rec.recognitionTask(with: req) { result, error in
                if let result, result.isFinal {
                    if gate.claim() { c.resume(returning: result.bestTranscription.formattedString) }
                } else if let error {
                    if gate.claim() { c.resume(throwing: error) }
                }
            }
        }
    }

    private func notify(_ r: Item) {
        let c = UNMutableNotificationContent()
        c.title = r.translated.isEmpty ? "🎙 음성 메시지" : r.translated
        c.body = (r.language.isEmpty ? "" : "[\(r.language)] ") + r.original + "\n📋 원문 복사됨 · 키보드에서 답장 추천"
        c.sound = nil
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    // MARK: 소리 → 16 kHz 모노 WAV

    nonisolated static func wav16k(_ x: [Float], rate: Double) -> Data {
        let ratio = rate / 16000
        let n = max(0, Int(Double(x.count) / ratio))
        var pcm = Data(capacity: n * 2)
        for i in 0..<n {
            let p = Double(i) * ratio
            let j = Int(p), f = Float(p - Double(j))
            let a = x[min(j, x.count - 1)], b = x[min(j + 1, x.count - 1)]
            let v = max(-1, min(1, a + (b - a) * f))
            var s = Int16(v * 32767).littleEndian
            withUnsafeBytes(of: &s) { pcm.append(contentsOf: $0) }
        }
        var h = Data()
        func u32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { h.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { h.append(contentsOf: $0) } }
        h.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + pcm.count)); h.append(contentsOf: Array("WAVE".utf8))
        h.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
        h.append(contentsOf: Array("data".utf8)); u32(UInt32(pcm.count))
        return h + pcm
    }
}

/// 소리를 모으다가 말이 끝나면(조용한 1.3초) 한 덩어리로 넘김
final class Collector: @unchecked Sendable {
    var onSegment: (([Float], Double) -> Void)?
    var onLevel: ((Bool) -> Void)?
    private let lock = NSLock()
    private var buf: [Float] = []
    private var pre: [Float] = []
    private var rate: Double = 16000
    private var speaking = false
    private var voiced = 0.0
    private var quiet = 0.0
    private var threshold: Float = 0.01
    /// 한 덩어리 최대 길이(초)와 말이 끝났다고 볼 조용한 시간(초)
    var maxSeconds = 60.0
    var quietSeconds = 1.3
    /// 다시 듣기 중에는 받은 소리를 버림
    var paused: Bool { get { lock.lock(); defer { lock.unlock() }; return _paused } set { lock.lock(); _paused = newValue; lock.unlock() } }
    private var _paused = false
    private var _frames = 0
    private var _peak: Float = 0
    var frames: Int { lock.lock(); defer { lock.unlock() }; return _frames }
    /// 최근 2초 가장 큰 소리 (읽으면 0으로)
    var peak: Float { lock.lock(); defer { lock.unlock() }; let p = _peak; _peak = 0; return p }

    func reset(threshold t: Float) {
        lock.lock(); defer { lock.unlock() }
        buf = []; pre = []; speaking = false; voiced = 0; quiet = 0; threshold = t
    }

    func feed(_ b: AVAudioPCMBuffer) {
        guard let ch = b.floatChannelData else { return }
        let n = Int(b.frameLength), chans = Int(b.format.channelCount)
        guard n > 0 else { return }
        var mono = [Float](repeating: 0, count: n)
        for c in 0..<chans { let p = ch[c]; for i in 0..<n { mono[i] += p[i] / Float(chans) } }
        var sum: Float = 0
        for v in mono { sum += v * v }
        let rms = sqrt(sum / Float(n))
        let dur = Double(n) / b.format.sampleRate

        var out: ([Float], Double)?
        var level: Bool?
        lock.lock()
        if _paused { buf = []; pre = []; speaking = false; voiced = 0; quiet = 0; lock.unlock(); return }
        _frames += n
        _peak = max(_peak, rms)
        rate = b.format.sampleRate
        let loud = rms > threshold
        if speaking {
            buf += mono
            if loud { voiced += dur; quiet = 0 } else { quiet += dur }
            let total = Double(buf.count) / rate
            if quiet >= quietSeconds || total >= maxSeconds {
                if voiced >= 0.6 { out = (buf, rate) }
                buf = []; speaking = false; voiced = 0; quiet = 0
                level = false
            }
        } else {
            // 말 시작 앞 0.3초도 함께 담음
            pre += mono
            let keep = Int(rate * 0.3)
            if pre.count > keep { pre.removeFirst(pre.count - keep) }
            if loud {
                speaking = true; buf = pre; pre = []; voiced = dur; quiet = 0
                level = true
            }
        }
        lock.unlock()
        if let level { onLevel?(level) }
        if let out { onSegment?(out.0, out.1) }
    }

    /// 멈출 때 말하던 중이면 그대로 넘김
    func flush() {
        lock.lock()
        let out: ([Float], Double)? = (speaking && voiced >= 0.6) ? (buf, rate) : nil
        buf = []; pre = []; speaking = false; voiced = 0; quiet = 0
        lock.unlock()
        if let out { onSegment?(out.0, out.1) }
    }
}


final class PlayerDelegate: NSObject, AVAudioPlayerDelegate {
    let done: () -> Void
    init(_ done: @escaping () -> Void) { self.done = done }
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { done() }
}
