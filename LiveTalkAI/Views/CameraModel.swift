import SwiftUI
import UIKit
import AVFoundation
import CoreImage

/// 사진 번역용 카메라: 실시간 미리보기 + 1초마다 글자 인식·번역
final class CameraModel: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    @Published var liveBlocks: [TextBlock] = []
    @Published var liveImageSize: CGSize = .zero
    @Published var permissionDenied = false
    @Published var liveEnabled = true

    private let queue = DispatchQueue(label: "morago.camera")
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var configured = false
    private var loopTask: Task<Void, Never>?
    private var cache: [String: String] = [:]
    private let context = CIContext()

    func start() {
        Task {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard granted else {
                await MainActor.run { self.permissionDenied = true }
                return
            }
            queue.async {
                self.configureIfNeeded()
                if !self.session.isRunning { self.session.startRunning() }
            }
            await MainActor.run { self.startLoop() }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    /// 화면 방향에 맞춰 카메라 영상 회전 (뒤 카메라 기준 각도)
    @Published var rotationAngle: CGFloat = 90

    @MainActor
    func updateRotation() {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let angle: CGFloat
        switch scene?.effectiveGeometry.interfaceOrientation ?? .portrait {
        case .landscapeRight: angle = 0
        case .landscapeLeft: angle = 180
        case .portraitUpsideDown: angle = 270
        default: angle = 90
        }
        guard angle != rotationAngle else { return }
        rotationAngle = angle
        liveBlocks = []
        queue.async { self.applyRotation(angle) }
    }

    private func applyRotation(_ angle: CGFloat) {
        for output in session.outputs {
            if let c = output.connection(with: .video), c.isVideoRotationAngleSupported(angle) {
                c.videoRotationAngle = angle
            }
        }
    }

    func clearCache() {
        cache.removeAll()
        liveBlocks = []
    }

    private func configureIfNeeded() {
        guard !configured else { return }
        session.beginConfiguration()
        if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            return
        }
        session.addInput(input)
        if (try? device.lockForConfiguration()) != nil {
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            device.unlockForConfiguration()
        }
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        let angle = rotationAngle
        if let c = output.connection(with: .video), c.isVideoRotationAngleSupported(angle) {
            c.videoRotationAngle = angle
        }
        session.commitConfiguration()
        configured = true
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.withLock { latest = pb }
    }

    /// 지금 화면 (영상은 이미 화면 방향으로 회전되어 들어옴)
    func currentFrame() -> CGImage? {
        guard let pb = lock.withLock({ latest }) else { return nil }
        let ci = CIImage(cvPixelBuffer: pb)
        return context.createCGImage(ci, from: ci.extent)
    }

    @MainActor
    private func startLoop() {
        loopTask?.cancel()
        loopTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard liveEnabled, let cg = currentFrame() else { continue }
                let size = CGSize(width: cg.width, height: cg.height)
                var blocks = await TextScanner.blocks(in: cg, fast: true)
                    .filter { LanguageDetect.letterCount($0.text) >= 2 }
                let s = AppSettings.shared
                let target = s.photoTargetLang
                // 원문 언어: 직접 고른 언어, 또는 화면 글자로 알아냄 (모르면 이번엔 건너뜀)
                let source = s.photoSourceLang
                    ?? LanguageDetect.detect(blocks.map { $0.text }.joined(separator: " "), minConfidence: 0.6)
                if s.photoSourceLang == nil, let source, s.photoDetectedLangID != source.id {
                    s.photoDetectedLangID = source.id
                }
                var ready = false
                if let source, source.id != target.id {
                    // 언어팩 안내는 언어 쌍마다 한 번만, 없으면 이번 화면은 번역하지 않음
                    ready = await AppleTranslator.photo.ensurePhotoLanguages(source: source.translationCode,
                                                                             target: target.translationCode)
                }
                if let source, ready {
                    // 번역은 무료 애플 번역만 (실시간이라 AI 요금이 들지 않게)
                    for i in blocks.indices.prefix(10) {
                        let key = blocks[i].text
                        if let own = LanguageDetect.detect(key, minConfidence: 0.8), own.id == target.id { continue }
                        if cache[key] == nil {
                            cache[key] = try? await TranslationService.translatePhoto(
                                key, source: source, target: target, allowAI: false)
                        }
                        blocks[i].translated = cache[key]
                    }
                } else {
                    blocks = []
                }
                if Task.isCancelled { break }
                liveImageSize = size
                liveBlocks = blocks
            }
        }
    }
}

/// 카메라 미리보기 화면
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var angle: CGFloat = 90

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspectFill
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        if let c = uiView.previewLayer.connection, c.isVideoRotationAngleSupported(angle), c.videoRotationAngle != angle {
            c.videoRotationAngle = angle
        }
    }
}
