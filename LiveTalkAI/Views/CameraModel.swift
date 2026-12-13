import SwiftUI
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
        if let c = output.connection(with: .video), c.isVideoRotationAngleSupported(90) {
            c.videoRotationAngle = 90
        }
        session.commitConfiguration()
        configured = true
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.withLock { latest = pb }
    }

    /// 지금 화면(세로 방향)
    func currentFrame() -> CGImage? {
        guard let pb = lock.withLock({ latest }) else { return nil }
        var ci = CIImage(cvPixelBuffer: pb)
        if CVPixelBufferGetWidth(pb) > CVPixelBufferGetHeight(pb) { ci = ci.oriented(.right) }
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
                let s = AppSettings.shared
                // 번역은 무료 애플 번역만 (실시간이라 AI 요금이 들지 않게)
                for i in blocks.indices.prefix(10) {
                    let key = blocks[i].text
                    if cache[key] == nil {
                        cache[key] = try? await TranslationService.translatePhoto(
                            key, source: s.photoSourceLang, target: s.photoTargetLang, allowAI: false)
                    }
                    blocks[i].translated = cache[key]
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

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
