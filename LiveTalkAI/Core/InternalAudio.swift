import Foundation
import AVFoundation
import AVKit
import Network
import UIKit
import SwiftUI
import ReplayKit

/// 🎧 내부 소리: 화면 기록(방송) 확장이 다른 앱 소리를 이 앱으로 보내 줌 (휴대폰 안 네트워크, 127.0.0.1)
enum ExternalAudio {
    /// 켜져 있으면 음성인식이 마이크 대신 받은 소리를 씀
    static var active = false
    /// 음성인식이 소리를 받을 곳 (16 kHz 모노 Float32)
    static var sink: ((AVAudioPCMBuffer) -> Void)?
    static let port: UInt16 = 52960
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
}

/// 방송 확장에서 오는 소리를 받는 곳
final class InternalAudioServer {
    static let shared = InternalAudioServer()
    private var listener: NWListener?
    private var conn: NWConnection?
    private let queue = DispatchQueue(label: "morago.internal.audio")
    private var leftover = Data()
    /// 연결됨 / 끊김 (메인 스레드)
    var onState: ((Bool) -> Void)?
    private(set) var connected = false

    func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: ExternalAudio.port)!)
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.start(queue: queue)
            listener = l
        } catch {
            DispatchQueue.main.async { self.onState?(false) }
        }
    }

    func stop() {
        conn?.cancel(); conn = nil
        listener?.cancel(); listener = nil
        setConnected(false)
    }

    private func setConnected(_ v: Bool) {
        connected = v
        DispatchQueue.main.async { self.onState?(v) }
    }

    private func accept(_ c: NWConnection) {
        conn?.cancel()
        conn = c
        leftover = Data()
        c.stateUpdateHandler = { [weak self] st in
            switch st {
            case .ready: self?.setConnected(true)
            case .failed, .cancelled: self?.setConnected(false)
            default: break
            }
        }
        c.start(queue: queue)
        receive(c)
    }

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 2, maximumLength: 64 * 1024) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data, !data.isEmpty { self.handle(data) }
            if done || err != nil { self.setConnected(false); return }
            self.receive(c)
        }
    }

    /// 16 kHz 모노 Int16 → Float32 버퍼
    private func handle(_ data: Data) {
        var d = leftover + data
        let usable = d.count / 2 * 2
        leftover = d.count > usable ? d.subdata(in: usable..<d.count) : Data()
        d = d.prefix(usable)
        let frames = usable / 2
        guard frames > 0, ExternalAudio.active, let sink = ExternalAudio.sink,
              let buf = AVAudioPCMBuffer(pcmFormat: ExternalAudio.format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        let out = buf.floatChannelData![0]
        d.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { out[i] = Float(Int16(littleEndian: p[i])) / 32768 }
        }
        sink(buf)
    }
}

/// PiP(화면 속 화면) 자막: 다른 앱 위에 떠 있는 작은 창에 자막을 그려서 보여 줌
@MainActor
final class SubtitlePiP: NSObject, AVPictureInPictureSampleBufferPlaybackDelegate, AVPictureInPictureControllerDelegate {
    static let shared = SubtitlePiP()
    let layer = AVSampleBufferDisplayLayer()
    private var controller: AVPictureInPictureController?
    private var timer: Timer?
    private var lastLines: [(String, String)] = []
    private var lastPartial = ""
    private(set) var active = false
    var onActive: ((Bool) -> Void)?
    var onMessage: ((String) -> Void)?
    /// PiP의 ⏯ 버튼
    var onPlayPause: (() -> Void)?
    var paused = false { didSet { controller?.invalidatePlaybackState(); render() } }
    /// ⏪ 로 거슬러 올라간 문장 수 (0 = 최신)
    private var offset = 0
    private var offsetReset: DispatchWorkItem?
    private var possibleObs: NSKeyValueObservation?

    /// PiP 창 모양: 보여 줄 줄 수(1~3쌍)와 글자 배율 — 그림 비율이 바뀌면 PiP 창 크기도 따라 바뀜
    var pairs: Int = max(1, min(3, UserDefaults.standard.object(forKey: "pip.pairs") as? Int ?? 2)) {
        didSet { UserDefaults.standard.set(pairs, forKey: "pip.pairs"); resized() }
    }
    var scale: CGFloat = CGFloat(UserDefaults.standard.object(forKey: "pip.scale") as? Double ?? 1.0) {
        didSet { UserDefaults.standard.set(Double(scale), forKey: "pip.scale"); resized() }
    }
    private var size: CGSize {
        let line = 40 * scale
        return CGSize(width: 960, height: max(160, CGFloat(pairs) * (line * 2 + 20) + 50))
    }
    private func resized() { layer.flush(); render() }

    func prepare() {
        guard controller == nil, AVPictureInPictureController.isPictureInPictureSupported() else { return }
        layer.videoGravity = .resizeAspect
        let src = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let c = AVPictureInPictureController(contentSource: src)
        c.canStartPictureInPictureAutomaticallyFromInline = true
        c.requiresLinearPlayback = false   // ⏪ ⏩ 버튼을 '이전/다음 문장'으로 씀
        c.delegate = self
        controller = c
        possibleObs = c.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] c, _ in
            let ok = c.isPictureInPicturePossible
            Task { @MainActor in if ok { self?.onMessage?("✓ PiP 준비됨 · 유튜브로 가면 자막 창이 떠요") } }
        }
        render()
        timer?.invalidate()
        // 화면이 멈춘 것으로 보이지 않게 1초마다 다시 그림
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.render() }
        }
    }

    /// 바로 시작하지 못하면 잠시 기다렸다 다시 시도 (층이 화면에 붙고 첫 그림이 들어가야 가능)
    func start(tries: Int = 6) {
        prepare()
        render()
        guard let c = controller else { onMessage?("이 기기는 PiP를 지원하지 않아요"); return }
        if c.isPictureInPicturePossible { c.startPictureInPicture(); return }
        if tries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.start(tries: tries - 1) }
        } else {
            onMessage?("PiP를 시작할 수 없어요 · 다른 앱의 PiP(유튜브 작은 창 등)를 닫고 다시 눌러 주세요")
        }
    }
    func stop() {
        controller?.stopPictureInPicture()
        timer?.invalidate(); timer = nil
        possibleObs = nil
        controller = nil
        active = false
    }

    func update(lines: [(String, String)], partial: String) {
        lastLines = Array(lines.suffix(100)); lastPartial = partial
        render()
    }

    /// 앱을 오가다 그림이 멈추면 다시 시작
    func repairIfNeeded() {
        if layer.status == .failed || layer.requiresFlushToResumeDecoding {
            layer.flush()
            render()
        }
    }

    /// ⏪(-1) ⏩(+1): 이전/다음 문장. 8초 뒤 최신으로 돌아옴
    func step(_ d: Int) {
        let maxOff = max(0, lastLines.count - 1)
        offset = d < 0 ? min(offset + 1, maxOff) : max(0, offset - 1)
        offsetReset?.cancel()
        if offset > 0 {
            let w = DispatchWorkItem { [weak self] in self?.offset = 0; self?.render() }
            offsetReset = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: w)
        }
        render()
    }

    private func render() {
        let size = self.size
        let end = max(0, lastLines.count - offset)
        let live = offset == 0 ? lastPartial : ""
        let shown = Array(lastLines[0..<end].suffix(live.isEmpty ? pairs : max(0, pairs - 1)))
        let header: String? = paused ? "⏸ 일시정지 · ⏯ 누르면 다시 들어요" : (offset > 0 ? "⏪ \(offset)문장 전 · ⏩ 최신으로" : nil)
        let big = 34 * scale, small = 28 * scale
        let img = UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor(white: 0.08, alpha: 1).setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            var y: CGFloat = 24
            func draw(_ t: String, _ font: UIFont, _ color: UIColor) {
                let r = (t as NSString).boundingRect(with: CGSize(width: size.width - 48, height: 400), options: [.usesLineFragmentOrigin],
                                                     attributes: [.font: font], context: nil)
                (t as NSString).draw(with: CGRect(x: 24, y: y, width: size.width - 48, height: r.height), options: [.usesLineFragmentOrigin],
                                     attributes: [.font: font, .foregroundColor: color], context: nil)
                y += r.height + 6
            }
            if let header { draw(header, .systemFont(ofSize: small * 0.85, weight: .semibold), UIColor(red: 0.75, green: 0.6, blue: 1, alpha: 1)) }
            if shown.isEmpty && live.isEmpty {
                draw("📺 Morago 자막 · 소리를 기다리는 중…", .systemFont(ofSize: big, weight: .medium), .lightGray)
            }
            for (i, l) in shown.enumerated() {
                let now = i == shown.count - 1 && live.isEmpty && offset == 0
                draw(l.0, .systemFont(ofSize: now ? big : small, weight: now ? .bold : .regular),
                     now ? UIColor(red: 1, green: 0.88, blue: 0.4, alpha: 1) : .gray)
                draw(l.1, .systemFont(ofSize: now ? big : small, weight: now ? .bold : .regular), now ? .white : .lightGray)
                y += 8
            }
            if !live.isEmpty { draw(live, .systemFont(ofSize: big, weight: .bold), UIColor(red: 1, green: 0.88, blue: 0.4, alpha: 1)) }
        }
        guard let pb = pixelBuffer(from: img, size: size), let sb = sampleBuffer(pb) else { return }
        if layer.status == .failed || layer.requiresFlushToResumeDecoding { layer.flush() }
        layer.enqueue(sb)
    }

    private func pixelBuffer(from img: UIImage, size: CGSize) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                     kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(kCFAllocatorDefault, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, attrs, &pb)
        guard let pb, let cg = img.cgImage else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(origin: .zero, size: size))
        return pb
    }

    private func sampleBuffer(_ pb: CVPixelBuffer) -> CMSampleBuffer? {
        var fmt: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fmt)
        guard let fmt else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescription: fmt,
                                                 sampleTiming: &timing, sampleBufferOut: &sb)
        if let sb, let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary] {
            arr.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return sb
    }

    // MARK: 재생 대리자 (실시간이라 멈춤·건너뛰기 없음)
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {
        Task { @MainActor in self.onPlayPause?() }
    }
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        // 유한한 범위여야 ⏪ ⏩ 버튼이 보임
        CMTimeRange(start: .zero, duration: CMTime(seconds: 86_400, preferredTimescale: 1))
    }
    // '재생 중'으로 알리면 아이폰이 다른 영상(유튜브)을 멈추고, 유튜브가 다시 틀면 이 PiP를 닫았음.
    // 자막은 영상이 아니므로 '멈춤' 상태로 두고 그림만 계속 바꿈.
    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { true }
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval skipInterval: CMTime) async {
        let back = skipInterval.seconds < 0
        await MainActor.run { self.step(back ? -1 : 1) }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in self.active = true; self.onActive?(true) }
    }
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        let msg = error.localizedDescription
        Task { @MainActor in self.onMessage?("PiP 시작 실패: \(msg)") }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in self.active = false; self.onActive?(false) }
    }
}

/// PiP 자막이 그려지는 층을 화면에 붙여 둠 (PiP는 화면에 있는 층에서만 시작할 수 있음)
/// 크기가 정해질 때마다 층 크기를 맞춤 (처음엔 크기가 0이라 층이 안 보였음)
final class PiPHostView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        layer.addSublayer(SubtitlePiP.shared.layer)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        let l = SubtitlePiP.shared.layer
        if l.superlayer !== layer { layer.addSublayer(l) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        l.frame = bounds
        CATransaction.commit()
    }
}

struct PiPLayerView: UIViewRepresentable {
    func makeUIView(context: Context) -> PiPHostView { PiPHostView(frame: CGRect(x: 0, y: 0, width: 128, height: 56)) }
    func updateUIView(_ v: PiPHostView, context: Context) { v.setNeedsLayout() }
}

/// 아이폰 '화면 기록(방송)' 시작 버튼 (Morago 방송 확장이 골라진 상태)
struct BroadcastPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let p = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 60, height: 60))
        p.preferredExtension = "com.inkas001.livetalkai.broadcast"
        p.showsMicrophoneButton = false
        return p
    }
    func updateUIView(_ v: RPSystemBroadcastPickerView, context: Context) {}
}
