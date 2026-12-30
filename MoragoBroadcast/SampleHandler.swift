import ReplayKit
import Network
import CoreMedia

/// 화면 기록(방송) 확장: 다른 앱이 내는 소리만 골라서 Morago 앱으로 보냄 (16 kHz 모노 Int16, 127.0.0.1)
/// 메모리가 아주 작아서(약 50MB) 소리를 바꿔 보내기만 하고, 받아 적기·번역은 Morago 앱이 함
final class SampleHandler: RPBroadcastSampleHandler {
    private var conn: NWConnection?
    private let queue = DispatchQueue(label: "morago.broadcast")
    private var ready = false
    private var acc: Double = 0
    private var accSum: Double = 0
    private var accN = 0

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        connect()
        // Morago 앱이 내부 소리를 켜 두지 않았으면 알려 주고 끝냄
        queue.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, !self.ready else { return }
            self.finishBroadcastWithError(NSError(domain: "Morago", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Morago 앱에서 번역 버튼을 길게 눌러 '🎧 내부 소리'로 시작한 뒤 다시 방송을 시작해 주세요."]))
        }
    }

    private func connect() {
        let c = NWConnection(host: "127.0.0.1", port: 52960, using: .tcp)
        c.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready: self.ready = true
            case .failed, .cancelled:
                let wasReady = self.ready
                self.ready = false
                if wasReady {
                    // Morago에서 멈추면 방송도 끝냄
                    self.finishBroadcastWithError(NSError(domain: "Morago", code: 2, userInfo: [NSLocalizedDescriptionKey: "Morago 자막을 멈췄어요."]))
                }
            default: break
            }
        }
        c.start(queue: queue)
        conn = c
    }

    override func broadcastFinished() {
        conn?.cancel(); conn = nil
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .audioApp, ready, let conn else { return }
        guard let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { return }
        let asbd = asbdPtr.pointee
        var blockBuffer: CMBlockBuffer?
        var abl = AudioBufferList()
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sampleBuffer, bufferListSizeNeededOut: nil,
            bufferListOut: &abl, bufferListSize: MemoryLayout<AudioBufferList>.size, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &blockBuffer)
        guard status == noErr, let data = abl.mBuffers.mData else { return }
        let bytes = Int(abl.mBuffers.mDataByteSize)
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bigEndian = asbd.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        let bits = Int(asbd.mBitsPerChannel)
        let rate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 44100
        let step = rate / 16000
        var out = [Int16]()
        out.reserveCapacity(Int(Double(bytes) / Double(max(1, bits / 8 * channels)) / step) + 4)

        func sample(_ i: Int) -> Double {
            // 채널 평균 (모노로)
            var s = 0.0
            for ch in 0..<channels {
                let idx = i * channels + ch
                if isFloat && bits == 32 {
                    s += Double(data.load(fromByteOffset: idx * 4, as: Float32.self))
                } else if bits == 16 {
                    var v = data.load(fromByteOffset: idx * 2, as: Int16.self)
                    v = bigEndian ? Int16(bigEndian: v) : Int16(littleEndian: v)
                    s += Double(v) / 32768
                } else if bits == 32 {
                    var v = data.load(fromByteOffset: idx * 4, as: Int32.self)
                    v = bigEndian ? Int32(bigEndian: v) : Int32(littleEndian: v)
                    s += Double(v) / 2147483648
                }
            }
            return s / Double(channels)
        }
        let frames = bytes / max(1, bits / 8 * channels)
        // 16 kHz로 줄이기 (구간 평균)
        for i in 0..<frames {
            accSum += sample(i); accN += 1; acc += 1
            if acc >= step {
                let v = max(-1, min(1, accSum / Double(accN)))
                out.append(Int16(v * 32767).littleEndian)
                acc -= step; accSum = 0; accN = 0
            }
        }
        guard !out.isEmpty else { return }
        let payload = out.withUnsafeBufferPointer { Data(buffer: $0) }
        conn.send(content: payload, completion: .contentProcessed { _ in })
    }
}
