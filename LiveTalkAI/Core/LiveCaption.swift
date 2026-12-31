import Foundation
import AVFoundation
import UIKit
import UserNotifications

/// 🎧 라이브 자막: 화면 기록으로 받은 다른 앱 소리(헬로톡 라이브·탠덤 파티·유튜브·틱톡)를
/// 문장 단위로 받아쓰고 번역해서 PiP 창에 보여 줌.
/// 꺼지지 않게: ① 소리 없는 재생으로 앱이 잠들지 않게 ② 오류가 나도 창은 그대로 ③ 2초마다 되살리기
/// ④ 자막 그림 멈춤 자동 복구 ⑤ 창이 닫히면 알림 → 누르면 다시 띄움 + 꺼진 이유 기록
@MainActor
final class LiveCaption: ObservableObject {
    static let shared = LiveCaption()

    @Published private(set) var running = false
    @Published private(set) var connected = false
    @Published private(set) var paused = false
    @Published private(set) var log: [String] = UserDefaults.standard.stringArray(forKey: "live.log") ?? []

    /// 받아쓴 문장 (원문, 번역, 언어)
    var onLine: ((String, String, String) -> Void)?
    /// 화면에 보여 줄 안내
    var onHint: ((String) -> Void)?

    private var engine = AVAudioEngine()
    private var silence = AVAudioPlayerNode()
    private let collector = Collector()
    private var watchdog: Timer?
    private var activeObs: NSObjectProtocol?
    private var interruptObs: NSObjectProtocol?
    private var lastFrames = 0
    private var quietTicks = 0
    private var busy = 0
    private var wantPiP = false

    // MARK: 시작 / 멈춤

    func start() {
        stop(reason: nil)
        running = true
        paused = false
        record("시작")
        collector.reset(threshold: 0.0025)
        collector.quietSeconds = 0.8      // 말 사이 잠깐 쉬면 바로 번역
        collector.maxSeconds = 8          // 길게 이어 말해도 8초마다 끊어서 번역
        collector.onSegment = { [weak self] samples, rate in
            Task { @MainActor in self?.process(samples, rate: rate) }
        }
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try s.setActive(true)
        } catch { record("소리 설정 실패: \(error.localizedDescription)") }
        startSilence()

        ExternalAudio.active = true
        let c = collector
        ExternalAudio.sink = { b in c.feed(b) }
        InternalAudioServer.shared.onState = { [weak self] on in
            guard let self, self.running else { return }
            if on != self.connected { self.record(on ? "화면 기록 연결됨" : "화면 기록 끊김") }
            self.connected = on
            if on {
                self.onHint?("🎧 듣는 중 · 이제 헬로톡·탠덤·유튜브·틱톡으로 가세요")
                self.showPiP()
            } else {
                self.onHint?("🎧 화면 기록을 시작해 주세요 (동그란 버튼 → 방송 시작)")
            }
        }
        InternalAudioServer.shared.start()

        let pip = SubtitlePiP.shared
        pip.onMessage = { [weak self] m in self?.onHint?(m) }
        pip.onActive = { [weak self] on in self?.pipChanged(on) }
        pip.onPlayPause = { [weak self] in self?.togglePause() }
        pip.prepare()

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        observe()
        startWatchdog()
        onHint?("🎧 화면 기록을 시작해 주세요 (동그란 버튼 → 방송 시작)")
    }

    func stop(reason: String? = "사용자가 멈춤") {
        guard running else { return }
        if let reason { record(reason) }
        running = false
        wantPiP = false
        watchdog?.invalidate(); watchdog = nil
        collector.onSegment = nil
        if engine.isRunning { engine.stop() }
        silence.stop()
        ExternalAudio.active = false
        ExternalAudio.sink = nil
        InternalAudioServer.shared.onState = nil
        InternalAudioServer.shared.stop()
        SubtitlePiP.shared.onActive = nil
        SubtitlePiP.shared.onPlayPause = nil
        SubtitlePiP.shared.stop()
        connected = false
    }

    // MARK: PiP

    func showPiP() {
        wantPiP = true
        guard UIApplication.shared.applicationState == .active else { return }
        if !SubtitlePiP.shared.active { SubtitlePiP.shared.start() }
    }

    private func pipChanged(_ on: Bool) {
        guard running else { return }
        record(on ? "자막 창 열림" : "자막 창 닫힘")
        if !on && wantPiP {
            // 닫혔으면 알림 → 누르면 Morago가 열리면서 다시 띄움
            let c = UNMutableNotificationContent()
            c.title = "자막 창이 닫혔어요"
            c.body = "눌러서 다시 띄우기 · 통역은 계속 듣고 있어요"
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "live.pip", content: c, trigger: nil))
        }
    }

    private func togglePause() {
        paused.toggle()
        collector.paused = paused
        SubtitlePiP.shared.paused = paused
        record(paused ? "일시정지" : "다시 듣기")
    }

    // MARK: 꺼지지 않게

    private func startSilence() {
        engine = AVAudioEngine()
        silence = AVAudioPlayerNode()
        engine.attach(silence)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        engine.connect(silence, to: engine.mainMixerNode, format: fmt)
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 44100) else { return }
        buf.frameLength = 44100
        do { try engine.start() } catch { record("유지용 재생 실패: \(error.localizedDescription)") }
        silence.scheduleBuffer(buf, at: nil, options: .loops)
        silence.play()
    }

    private func revive() {
        guard running else { return }
        let s = AVAudioSession.sharedInstance()
        if !engine.isRunning || !silence.isPlaying {
            try? s.setActive(true)
            if !engine.isRunning { try? engine.start() }
            if !silence.isPlaying { silence.play() }
            if !engine.isRunning { record("유지용 재생 다시 켜기 실패 → 새로 시작"); startSilence() }
        }
        SubtitlePiP.shared.repairIfNeeded()
    }

    private func startWatchdog() {
        watchdog?.invalidate()
        lastFrames = collector.frames
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.running else { return }
                self.revive()
                let f = self.collector.frames
                if self.connected && f == self.lastFrames {
                    self.quietTicks += 1
                    if self.quietTicks == 5 { self.record("10초 동안 소리 신호 없음") }
                } else { self.quietTicks = 0 }
                self.lastFrames = f
            }
        }
    }

    private func observe() {
        if activeObs == nil {
            // 알림을 누르거나 Morago로 돌아오면 닫힌 자막 창을 다시 띄움
            activeObs = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.running, self.connected, self.wantPiP, !SubtitlePiP.shared.active else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { SubtitlePiP.shared.start() }
                }
            }
        }
        if interruptObs == nil {
            interruptObs = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
                MainActor.assumeIsolated {
                    guard let self, self.running else { return }
                    let began = AVAudioSession.InterruptionType(rawValue: raw) == .began
                    self.record(began ? "다른 앱이 소리를 가져감" : "소리 돌려받음")
                    if !began { self.revive() }
                }
            }
        }
    }

    // MARK: 받아쓰기 + 번역 (실패해도 창은 그대로)

    private func process(_ samples: [Float], rate: Double) {
        guard running, !paused else { return }
        if busy >= 3 { record("번역이 밀려서 한 문장 건너뜀"); return }
        busy += 1
        let wav = VoiceMessage.wav16k(samples, rate: rate)
        Task {
            defer { busy -= 1 }
            guard let r = await VoiceMessage.shared.transcribe(wav), running else { return }
            onLine?(r.original, r.translated, r.language)
        }
    }

    // MARK: 기록

    func record(_ s: String) {
        let t = Date().formatted(date: .omitted, time: .standard)
        log.insert("\(t)  \(s)", at: 0)
        if log.count > 60 { log.removeLast(log.count - 60) }
        UserDefaults.standard.set(log, forKey: "live.log")
    }

    func clearLog() { log = []; UserDefaults.standard.removeObject(forKey: "live.log") }
}
