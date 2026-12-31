import Foundation
import CoreBluetooth
import UIKit

/// AI 안경(HK01 GLASS) 연결 · 상태 · AI 사진 — HK01Link(직접 만든 통신 규칙)를 씀
@MainActor
final class GlassesManager: ObservableObject {
    static let shared = GlassesManager()

    struct Found: Identifiable {
        let id: UUID
        let name: String
        let rssi: Int
        let peripheral: CBPeripheral
    }

    @Published private(set) var bluetoothOn = false
    @Published private(set) var scanning = false
    @Published private(set) var found: [Found] = []
    @Published private(set) var connected = false
    @Published private(set) var connecting = false
    @Published private(set) var name = ""
    @Published private(set) var battery: Int?
    @Published private(set) var charging = false
    @Published private(set) var versions = ""
    @Published private(set) var lastImage: UIImage?
    @Published private(set) var log: [String] = []
    @Published private(set) var waitingPhoto = false
    @Published private(set) var progress: Double = 0

    /// AI 사진이 도착하면 (AI 대화에 넣기)
    var onAIImage: ((UIImage) -> Void)?
    /// "Hey Cyan"처럼 안경에서 말을 걸면 (AI 대화가 듣기 시작)
    var onWake: (() -> Void)?

    private var link: HK01Link?
    private var savedID: String? {
        get { UserDefaults.standard.string(forKey: "glasses.id") }
        set { UserDefaults.standard.set(newValue, forKey: "glasses.id") }
    }
    private var photoTimeout: DispatchWorkItem?

    /// 처음 부를 때 블루투스 준비 (블루투스 권한 창이 이때 뜸)
    func setUp() {
        guard link == nil else { return }
        let l = HK01Link()
        link = l
        l.onState = { [weak self] s in
            guard let self else { return }
            self.bluetoothOn = s == "on"
            self.add(s == "on" ? "블루투스 켜짐" : "블루투스 \(s) (꺼짐/권한 없음)")
            if s == "on", !self.connected, let id = self.savedID.flatMap(UUID.init) {
                if l.reconnect(id: id) { self.connecting = true }
            }
        }
        l.onFound = { [weak self] p, rssi in self?.found(p, rssi) }
        l.onConnected = { [weak self] on in
            guard let self else { return }
            self.connected = on; self.connecting = false
            if on { self.versions = "HK01 직접 통신" }
        }
        l.onLog = { [weak self] s in self?.add(s) }
        l.onBattery = { [weak self] b in self?.battery = b }
        l.onProgress = { [weak self] got, total in
            guard let self, total > 0 else { return }
            self.progress = min(1, Double(got) / Double(total))
        }
        l.onPhoto = { [weak self] data in
            guard let self else { return }
            self.photoTimeout?.cancel()
            self.waitingPhoto = false
            self.progress = 0
            guard let img = UIImage(data: data) else { self.add("받은 사진을 열 수 없어요 (\(data.count)바이트)"); return }
            self.lastImage = img
            self.onAIImage?(img)
        }
        l.onVoiceStart = { [weak self] in
            self?.onWake?()
            // 음성은 아이폰(블루투스 마이크)으로 들으므로 안경 쪽 음성 보내기는 곧 끝냄
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self?.link?.endVoice() }
        }
        add("블루투스 준비")
    }

    private func found(_ p: CBPeripheral, _ rssi: Int) {
        let n = p.name ?? "(이름 없음)"
        let f = Found(id: p.identifier, name: n, rssi: rssi, peripheral: p)
        if let i = found.firstIndex(where: { $0.id == f.id }) { found[i] = f } else { found.append(f) }
        found.sort { a, b in
            let ga = a.name.uppercased().contains("GLASS") || a.name.uppercased().hasPrefix("HK")
            let gb = b.name.uppercased().contains("GLASS") || b.name.uppercased().hasPrefix("HK")
            return ga != gb ? ga : a.rssi > b.rssi
        }
        // 예전에 연결한 안경이면 자동 연결
        if !connected, !connecting, savedID == f.id.uuidString { connect(f) }
    }

    func scan() {
        setUp()
        found = []
        scanning = true
        add("안경 찾는 중…")
        link?.scan()
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.scanning else { return }
            self.stopScan(); self.add("찾기 끝 (\(self.found.count)개)")
        }
    }

    func stopScan() {
        link?.stopScan()
        scanning = false
    }

    func connect(_ f: Found) {
        stopScan()
        connecting = true
        name = f.name
        savedID = f.id.uuidString
        link?.connect(f.peripheral)
    }

    func disconnect() {
        link?.disconnect()
        savedID = nil
        connected = false
        connecting = false
        battery = nil
        add("연결 끊음")
    }

    // MARK: 명령

    func refreshInfo() { link?.syncTime(); add("시간 맞춤 · 배터리는 1분마다 자동으로 와요") }

    /// 안경에 사진 찍기 (안경 안에 저장)
    func takePhoto() {
        guard connected else { add("먼저 안경을 연결해 주세요"); return }
        link?.takePhoto()
    }

    /// AI 사진: 안경이 찍어서 블루투스로 바로 보내 줌 → AI 대화에 넣음
    func takeAIPhoto() {
        guard connected else { add("먼저 안경을 연결해 주세요"); return }
        waitingPhoto = true
        progress = 0
        add("🤖 AI 사진 요청")
        link?.capturePhoto()
        photoTimeout?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.waitingPhoto else { return }
            self.waitingPhoto = false
            self.add("AI 사진이 20초 안에 오지 않았어요")
        }
        photoTimeout = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: w)
    }

    func diagnose() {
        add("진단: 연결 \(connected ? "됨" : "안 됨") · 통로 \(link?.ready == true ? "준비됨" : "없음") · 배터리 \(battery.map { "\($0)%" } ?? "-")")
        link?.syncTime()
    }

    func add(_ s: String) {
        let t = Date().formatted(date: .omitted, time: .standard)
        log.insert("\(t)  \(s)", at: 0)
        if log.count > 60 { log.removeLast() }
    }
}
