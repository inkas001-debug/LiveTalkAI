import Foundation
import CoreBluetooth
import UIKit

/// AI 안경(HeyCyan 계열, 예: HK01 GLASS) 연결 · 상태 · AI 사진
/// SDK: QCSDK (블루투스 저전력으로 촬영 명령, 배터리, 기기 정보, AI 사진 받기)
@MainActor
final class GlassesManager: NSObject, ObservableObject {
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

    /// AI 사진이 도착하면 (AI 대화에 넣기)
    var onAIImage: ((UIImage) -> Void)?

    private var central: QCCentralManager { QCCentralManager.shared() }
    private var savedID: String? {
        get { UserDefaults.standard.string(forKey: "glasses.id") }
        set { UserDefaults.standard.set(newValue, forKey: "glasses.id") }
    }

    private var started = false

    /// 처음 부를 때 블루투스 준비 (블루투스 권한 창이 이때 뜸)
    func setUp() {
        guard !started else { return }
        started = true
        QCSDKManager.shareInstance().debug = true
        central.delegate = self
        QCSDKManager.shareInstance().delegate = self
        add("블루투스 준비")
    }

    func scan() {
        setUp()
        found = []
        scanning = true
        add("안경 찾는 중…")
        central.scan(withTimeout: 15)
    }

    func stopScan() {
        central.stopScan()
        scanning = false
    }

    func connect(_ f: Found) {
        stopScan()
        connecting = true
        name = f.name
        savedID = f.id.uuidString
        add("\(f.name) 연결 시도")
        // 3 = 안경 (QCDeviceTypeGlasses)
        central.connect(f.peripheral, timeout: 8, deviceType: QCDeviceType(rawValue: 3)!)
    }

    func disconnect() {
        central.remove()
        savedID = nil
        connected = false
        connecting = false
        battery = nil
        add("연결 끊음")
    }

    // MARK: 명령

    func refreshInfo() {
        QCSDKCmdCreator.getDeviceBattery({ [weak self] level, charging in
            Task { @MainActor in self?.battery = level; self?.charging = charging }
        }, fail: { [weak self] in Task { @MainActor in self?.add("배터리 읽기 실패") } })
        QCSDKCmdCreator.getDeviceVersionInfoSuccess({ [weak self] hw, fw, a, b in
            Task { @MainActor in
                self?.versions = "하드웨어 \(hw) · 펌웨어 \(fw)" + ([a, b].filter { !$0.isEmpty }.isEmpty ? "" : " · \(a) \(b)")
                self?.add("기기 정보: \(hw) / \(fw)")
            }
        }, fail: { [weak self] in Task { @MainActor in self?.add("기기 정보 읽기 실패") } })
        QCSDKCmdCreator.setupDeviceDateTime { _, _ in }
    }

    /// 안경에 사진 찍기 (안경 안에 저장)
    func takePhoto() {
        guard connected else { add("먼저 안경을 연결해 주세요"); return }
        QCSDKCmdCreator.setDeviceMode(QCOperatorDeviceMode(rawValue: 1)!, success: { [weak self] in
            Task { @MainActor in self?.add("📷 사진 찍음 (안경에 저장)") }
        }, fail: { [weak self] mode in
            Task { @MainActor in self?.add("사진 실패 (안경 상태 \(mode))") }
        })
    }

    /// AI 사진: 안경이 찍어서 블루투스로 바로 보내 줌 → AI 대화에 넣음
    func takeAIPhoto() {
        guard connected else { add("먼저 안경을 연결해 주세요"); return }
        waitingPhoto = true
        add("🤖 AI 사진 요청")
        // 6 = AI 사진 (QCOperatorDeviceModeAIPhoto)
        QCSDKCmdCreator.setDeviceMode(QCOperatorDeviceMode(rawValue: 6)!, success: { [weak self] in
            Task { @MainActor in self?.add("AI 사진 찍는 중… (사진이 오면 대화에 들어가요)") }
        }, fail: { [weak self] mode in
            Task { @MainActor in self?.waitingPhoto = false; self?.add("AI 사진 실패 (안경 상태 \(mode))") }
        })
        // 20초 안에 안 오면 알려 줌
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.waitingPhoto else { return }
            self.waitingPhoto = false
            self.add("AI 사진이 오지 않았어요 (이 안경이 블루투스 사진 전송을 지원하지 않을 수 있어요)")
        }
    }

    /// 진단: 안경이 가진 블루투스 서비스와, 명령에 대한 응답을 기록에 남김
    func diagnose() {
        let p: CBPeripheral? = central.connectedPeripheral
        guard let p else { add("진단: 연결된 안경 없음"); return }
        add("진단 시작 · 상태 \(p.state.rawValue) · 명령 가능 \(QCSDKCmdCreator.isPeripheralFreeNow() ? "예" : "아니오(바쁨)")")
        for s in p.services ?? [] {
            let ch = (s.characteristics ?? []).map { $0.uuid.uuidString.suffix(4) }.joined(separator: ",")
            add("서비스 \(s.uuid.uuidString) [\(ch)]")
        }
        add("SDK가 찾는 서비스: \(QCSDKSERVERUUID1) / \(QCSDKSERVERUUID2)")
        QCSDKCmdCreator.getDeviceMacAddressSuccess({ [weak self] mac in
            Task { @MainActor in self?.add("MAC 응답: \(mac ?? "-")") }
        }, fail: { [weak self] in Task { @MainActor in self?.add("MAC 응답 없음") } })
        QCSDKCmdCreator.getDeviceVersionInfoSuccess({ [weak self] hw, fw, a, b in
            Task { @MainActor in self?.add("버전 응답: \(hw) / \(fw) / \(a) / \(b)") }
        }, fail: { [weak self] in Task { @MainActor in self?.add("버전 응답 없음") } })
        QCSDKCmdCreator.getDeviceBattery({ [weak self] b, c in
            Task { @MainActor in self?.add("배터리 응답: \(b)% \(c ? "충전 중" : "")") }
        }, fail: { [weak self] in Task { @MainActor in self?.add("배터리 응답 없음") } })
        QCSDKCmdCreator.getDeviceMedia({ [weak self] ph, vi, au, size in
            Task { @MainActor in self?.add("미디어 응답: 사진 \(ph) · 영상 \(vi) · 녹음 \(au)") }
        }, fail: { [weak self] in Task { @MainActor in self?.add("미디어 응답 없음") } })
    }

    func add(_ s: String) {
        let t = Date().formatted(date: .omitted, time: .standard)
        log.insert("\(t)  \(s)", at: 0)
        if log.count > 40 { log.removeLast() }
    }
}

extension GlassesManager: QCCentralManagerDelegate {
    nonisolated func didBluetoothState(_ state: QCBluetoothState) {
        let on = state.rawValue == 5   // PoweredOn
        Task { @MainActor in
            self.bluetoothOn = on
            self.add(on ? "블루투스 켜짐" : "블루투스 상태 \(state.rawValue) (꺼짐/권한 없음)")
        }
    }

    nonisolated func didScanPeripherals(_ peripheralArr: [QCBlePeripheral]) {
        let list = peripheralArr.map { p in
            Found(id: p.peripheral.identifier, name: p.peripheral.name ?? "(이름 없음)", rssi: (p.value(forKey: "RSSI") as? NSNumber)?.intValue ?? 0, peripheral: p.peripheral)
        }
        Task { @MainActor in
            // 안경으로 보이는 것을 위로
            self.found = list.sorted { a, b in
                let ga = a.name.uppercased().contains("GLASS") || a.name.uppercased().hasPrefix("HK")
                let gb = b.name.uppercased().contains("GLASS") || b.name.uppercased().hasPrefix("HK")
                return ga != gb ? ga : a.rssi > b.rssi
            }
            // 예전에 연결한 안경이면 자동 연결
            if !self.connected, !self.connecting, let id = self.savedID, let f = self.found.first(where: { $0.id.uuidString == id }) {
                self.connect(f)
            }
        }
    }

    nonisolated func scanPeripheralFinish() {
        Task { @MainActor in self.scanning = false; self.add("찾기 끝 (\(self.found.count)개)") }
    }

    nonisolated func didState(_ state: QCState) {
        Task { @MainActor in
            switch state.rawValue {
            case 3:   // Connected
                self.connected = true; self.connecting = false
                self.add("✓ 연결됨")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.refreshInfo() }
            case 2:
                self.connecting = true
            case 5, 1:
                if self.connected { self.add("연결 끊김") }
                self.connected = false; self.connecting = false
            default: break
            }
        }
    }

    nonisolated func didFailConnected(_ peripheral: CBPeripheral, error: Error?) {
        let msg = error?.localizedDescription ?? ""
        Task { @MainActor in self.connecting = false; self.add("연결 실패 \(msg)") }
    }
}

extension GlassesManager: QCSDKManagerDelegate {
    nonisolated func didUpdateBatteryLevel(_ battery: Int, charging: Bool) {
        Task { @MainActor in self.battery = battery; self.charging = charging }
    }

    nonisolated func didReceiveAIChatImageData(_ imageData: Data) {
        Task { @MainActor in
            self.waitingPhoto = false
            guard let img = UIImage(data: imageData) else { self.add("받은 사진을 열 수 없어요 (\(imageData.count)바이트)"); return }
            self.lastImage = img
            self.add("🖼 AI 사진 받음 \(Int(img.size.width))×\(Int(img.size.height))")
            self.onAIImage?(img)
        }
    }
}
