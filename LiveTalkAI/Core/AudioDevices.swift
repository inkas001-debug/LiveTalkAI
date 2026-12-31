import Foundation
import AVFoundation

/// AI 대화의 마이크·스피커 고르기: 폰 / 안경 / 블루투스 이어폰
enum AudioChoice: String, CaseIterable, Identifiable {
    case phone, glasses, earbuds
    var id: String { rawValue }
    var micTitle: String { ["phone": "폰 마이크", "glasses": "안경 마이크", "earbuds": "이어폰 마이크"][rawValue]! }
    var speakerTitle: String { ["phone": "폰 스피커", "glasses": "안경 스피커", "earbuds": "블루투스 이어폰"][rawValue]! }
    var icon: String { ["phone": "iphone", "glasses": "eyeglasses", "earbuds": "earbuds"][rawValue]! }
}

enum AudioDevices {
    static func isGlasses(_ name: String) -> Bool {
        let n = name.uppercased()
        return n.contains("GLASS") || n.hasPrefix("HK0")
    }

    private static let btTypes: [AVAudioSession.Port] = [.bluetoothHFP, .bluetoothLE, .bluetoothA2DP]

    /// 고른 기기에 맞는 블루투스 입력 (HFP)
    static func btInput(for c: AudioChoice) -> AVAudioSessionPortDescription? {
        let inputs = AVAudioSession.sharedInstance().availableInputs ?? []
        return inputs.first { p in
            (p.portType == .bluetoothHFP || p.portType == .bluetoothLE) && (isGlasses(p.portName) == (c == .glasses))
        }
    }

    /// 지금 연결된 블루투스 기기 이름들 (안경 / 이어폰 구분)
    static func connectedNames() -> (glasses: String?, earbuds: String?) {
        let s = AVAudioSession.sharedInstance()
        var names = (s.availableInputs ?? []).filter { btTypes.contains($0.portType) }.map(\.portName)
        names += s.currentRoute.outputs.filter { btTypes.contains($0.portType) }.map(\.portName)
        return (names.first(where: isGlasses), names.first(where: { !isGlasses($0) }))
    }

    /// 듣기 전에: 고른 마이크로 바꿈
    static func applyMic(_ c: AudioChoice) -> String {
        let s = AVAudioSession.sharedInstance()
        if c == .phone {
            if let mic = s.availableInputs?.first(where: { $0.portType == .builtInMic }) { try? s.setPreferredInput(mic) }
        } else if let bt = btInput(for: c) {
            try? s.setPreferredInput(bt)
        } else {
            return "\(c.micTitle)가 연결돼 있지 않아요 · 폰 마이크로 들어요"
        }
        return AudioRouteManager.routeDescription()
    }

    /// 읽어 주기 전에: 고른 스피커로 소리가 나가게 준비
    @discardableResult
    static func prepareOutput(_ c: AudioChoice) -> String {
        let s = AVAudioSession.sharedInstance()
        if c == .phone {
            try? s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try? s.setActive(true)
            try? s.overrideOutputAudioPort(.speaker)
            return "폰 스피커"
        }
        // 1) 고음질(A2DP)로 지금 나가는 기기가 고른 기기면 그대로
        try? s.setCategory(.playback, mode: .spokenAudio, options: [])
        try? s.setActive(true)
        try? s.overrideOutputAudioPort(.none)
        if let out = s.currentRoute.outputs.first, btTypes.contains(out.portType), isGlasses(out.portName) == (c == .glasses) {
            return out.portName
        }
        // 2) 아니면 통화 방식(HFP)으로 그 기기를 골라서 보냄 (입력과 출력이 같은 기기로 감)
        try? s.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth])
        try? s.setActive(true)
        if let bt = btInput(for: c) {
            try? s.setPreferredInput(bt)
            return bt.portName
        }
        return "\(c.speakerTitle) 연결 안 됨 · 지금 기기로 읽어요"
    }
}
