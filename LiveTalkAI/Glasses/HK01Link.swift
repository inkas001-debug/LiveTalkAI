import Foundation
import CoreBluetooth
import UIKit

/// HK01 GLASS(HeyCyan 계열, KM02G 칩) 블루투스 통신 — 안드로이드 HeyCyan 앱 기록을 분석해서 만든 규칙
///
/// 통로(서비스)
/// - 명령: 6E400001 서비스 · 쓰기 6E400002 · 알림 6E400003
/// - 데이터: 6E400011 서비스 · 쓰기 6E400012 · 알림 6E400013 (사진·음성 조각, 안경 기록 글)
///
/// 명령 형식: [ea 또는 ab] 00 [길이] [내용…]
/// - AI 사진(바로 받기): ea 00 06 | 00 3c 04 00 01 01
/// - 사진 찍기(안경에 저장): ea 00 05 | 00 34 11 00 01
/// - 시간 맞추기: ab 00 0b | ff 93 80 00 [연(2)] 월 일 시 분 초
/// 데이터 형식 (6E400013 알림)
/// - a2 [종류2][번호2][형식2][?2][크기4]  : 보낼 것이 있음 (형식 0002 = 사진 JPEG, 0001 = 음성)
/// - 앱이 a3 [종류2][번호2] 01 로 받겠다고 답함
/// - a4 [종류2][번호2][순서2][끝표시1][데이터…] 조각이 이어서 옴
/// - e0 5b … : 안경 기록 글 (예: "[take photo]req", "[bat]… pct=92")
final class HK01Link: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let cmdService = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let cmdWrite = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let cmdNotify = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")
    static let dataService = CBUUID(string: "6E400011-B5A3-F393-E0A9-E50E24DCCA9E")
    static let dataWrite = CBUUID(string: "6E400012-B5A3-F393-E0A9-E50E24DCCA9E")
    static let dataNotify = CBUUID(string: "6E400013-B5A3-F393-E0A9-E50E24DCCA9E")

    // 화면에 알릴 것 (모두 메인 스레드)
    var onState: ((String) -> Void)?
    var onFound: ((CBPeripheral, Int) -> Void)?
    var onConnected: ((Bool) -> Void)?
    var onLog: ((String) -> Void)?
    var onBattery: ((Int) -> Void)?
    var onPhoto: ((Data) -> Void)?
    var onProgress: ((Int, Int) -> Void)?
    /// "Hey Cyan" 등으로 안경이 음성을 보내기 시작함
    var onVoiceStart: (() -> Void)?

    private var central: CBCentralManager!
    private(set) var peripheral: CBPeripheral?
    private var cmdW: CBCharacteristic?
    private var dataW: CBCharacteristic?
    private var rxBuf = Data()
    private var wantScan = false

    // 받는 중인 파일
    private var fileKey: Data?
    private var fileSize = 0
    private var fileData = Data()
    private var fileIsPhoto = false
    private var voiceKey: Data?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    var ready: Bool { cmdW != nil }

    // MARK: 찾기 · 연결

    func scan() {
        wantScan = true
        guard central.state == .poweredOn else { return }
        // 이미 아이폰에 연결된 안경(소리용)도 찾아봄
        for p in central.retrieveConnectedPeripherals(withServices: [Self.cmdService, Self.dataService]) {
            onFound?(p, 0)
        }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func stopScan() { wantScan = false; central.stopScan() }

    func connect(_ p: CBPeripheral) {
        stopScan()
        peripheral = p
        p.delegate = self
        central.connect(p, options: nil)
        log("연결 시도: \(p.name ?? "?")")
    }

    func reconnect(id: UUID) -> Bool {
        guard let p = central.retrievePeripherals(withIdentifiers: [id]).first else { return false }
        connect(p); return true
    }

    func disconnect() {
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil; cmdW = nil; dataW = nil
    }

    // MARK: 명령

    /// AI 대화 중인지 (안경이 Hey Cyan·버튼으로 시작, 끝나면 안경이 3c 01 00을 보냄)
    private(set) var sessionActive = false
    var onSession: ((Bool) -> Void)?
    /// 대화가 시작되면 바로 AI 사진을 찍을지
    var pendingCapture = false

    /// AI 사진: 안경은 'AI 대화 중'일 때만 받아 줌 (기록으로 확인).
    /// 대화 중이면 바로 찍고, 아니면 다음 "Hey Cyan" 때 찍음
    func capturePhoto() {
        if sessionActive { captureInSession() } else {
            pendingCapture = true
            log("안경에 \"Hey Cyan\"이라고 말하면 바로 찍어요")
        }
    }

    /// 대화 중 사진: 듣기 끝 → 음성 받기 끝 → 사진 찍어 보내기 (HeyCyan 앱과 같은 순서)
    func captureInSession() {
        pendingCapture = false
        send(magic: 0xea, [0x00, 0x3c, 0x02, 0x00])
        if let k = voiceKey { dataWrite(Data([0xa3]) + k + Data([0x03])) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.send(magic: 0xea, [0x00, 0x3c, 0x04, 0x00, 0x01, 0x01])
        }
    }

    /// 글을 안경으로 보냄 (HeyCyan 앱과 같은 방식)
    /// - 사용자 질문: 3c 06 01 01 + 글  · AI 답: 3c 08 01 → 3c 06 00 00 + 글(조각) … → 3c 06 00 01
    func sendText(_ text: String, user: Bool) {
        guard sessionActive || !user else { return }
        let parts = Self.utf8Chunks(text, max: 180)
        if user {
            for p in parts { send(magic: 0xea, [0x00, 0x3c, 0x06, 0x01, 0x01] + p) }
        } else {
            send(magic: 0xea, [0x00, 0x3c, 0x08, 0x01])
            for (i, p) in parts.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08 * Double(i + 1)) { [weak self] in
                    self?.send(magic: 0xea, [0x00, 0x3c, 0x06, 0x00, 0x00] + p)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08 * Double(parts.count + 1)) { [weak self] in
                self?.send(magic: 0xea, [0x00, 0x3c, 0x06, 0x00, 0x01])
            }
        }
    }

    /// 글자가 잘리지 않게 UTF-8 바이트로 나눔
    static func utf8Chunks(_ s: String, max: Int) -> [[UInt8]] {
        var out: [[UInt8]] = [], cur: [UInt8] = []
        for ch in s {
            let b = Array(String(ch).utf8)
            if cur.count + b.count > max { out.append(cur); cur = [] }
            cur += b
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    /// 대화 끝내기 (답을 다 한 뒤)
    func endSession(after delay: Double = 0) {
        guard sessionActive else { return }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.endSession() }
            return
        }
        send(magic: 0xea, [0x00, 0x3c, 0x08, 0x02])
        send(magic: 0xea, [0x00, 0x3c, 0x02, 0x01])
        if let k = voiceKey { dataWrite(Data([0xa3]) + k + Data([0x06])) }
        voiceKey = nil
    }

    /// 사진 찍기 (안경 안에 저장)
    func takePhoto() { send(magic: 0xea, [0x00, 0x34, 0x11, 0x00, 0x01]) }

    /// 시간 맞추기
    func syncTime() {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date())
        let y = c.year ?? 2026
        send(magic: 0xab, [0xff, 0x93, 0x80, 0x00, UInt8(y >> 8), UInt8(y & 0xff),
                           UInt8(c.month ?? 1), UInt8(c.day ?? 1), UInt8(c.hour ?? 0), UInt8(c.minute ?? 0), UInt8(c.second ?? 0)])
    }

    /// 음성 받기를 끝냄 (안경이 기다리지 않게)
    func endVoice() {
        guard let k = voiceKey else { return }
        dataWrite(Data([0xa3]) + k + Data([0x03]))
        voiceKey = nil
    }

    private func send(magic: UInt8, _ payload: [UInt8]) {
        guard let p = peripheral, let w = cmdW else { log("명령 통로가 아직 준비되지 않았어요"); return }
        var d = Data([magic, 0x00, UInt8(payload.count)])
        d.append(contentsOf: payload)
        p.writeValue(d, for: w, type: .withoutResponse)
        log("→ \(d.hex)")
    }

    private func dataWrite(_ d: Data) {
        guard let p = peripheral, let w = dataW else { return }
        p.writeValue(d, for: w, type: .withoutResponse)
    }

    // MARK: CoreBluetooth

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        onState?(c.state == .poweredOn ? "on" : "off(\(c.state.rawValue))")
        if c.state == .poweredOn && wantScan { scan() }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        let name = p.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        guard !name.isEmpty else { return }
        onFound?(p, rssi.intValue)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        log("블루투스 연결됨 · 통로 찾는 중")
        p.discoverServices([Self.cmdService, Self.dataService])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        log("연결 실패 \(error?.localizedDescription ?? "")")
        onConnected?(false)
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        cmdW = nil; dataW = nil
        log("연결 끊김")
        onConnected?(false)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        for s in p.services ?? [] { p.discoverCharacteristics(nil, for: s) }
        if (p.services ?? []).isEmpty { log("이 기기에는 HK01 통로가 없어요") }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] {
            switch ch.uuid {
            case Self.cmdWrite: cmdW = ch
            case Self.dataWrite: dataW = ch
            case Self.cmdNotify, Self.dataNotify: p.setNotifyValue(true, for: ch)
            default: break
            }
        }
        if cmdW != nil && dataW != nil {
            log("✓ 명령·데이터 통로 준비됨")
            // HeyCyan 앱이 처음에 보내는 인사와 시간 맞추기
            send(magic: 0xab, [0xff, 0x20, 0x80, 0x01, 0x02])
            syncTime()
            onConnected?(true)
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let v = ch.value, !v.isEmpty else { return }
        if ch.uuid == Self.dataNotify { handleData(v) } else if ch.uuid == Self.cmdNotify { handleCmd(v) }
    }

    // MARK: 받은 것 해석

    private func handleCmd(_ v: Data) {
        rxBuf.append(v)
        while rxBuf.count >= 3 {
            let b = [UInt8](rxBuf)
            guard b[0] == 0xea || b[0] == 0xab else { rxBuf.removeAll(); return }
            let n = Int(b[2]) + 3
            guard rxBuf.count >= n else { return }
            let frame = Data(b[0..<n])
            rxBuf.removeFirst(n)
            let f = [UInt8](frame)
            // 배터리: ab 00 05 ff 91 80 [퍼센트]
            if f.count >= 7, f[0] == 0xab, f[3] == 0xff, f[4] == 0x91, f[5] == 0x80 { onBattery?(Int(f[6])) }
            // AI 사진 응답 등은 기록으로만
            log("← \(frame.hex)")
            // 안경이 AI 대화를 시작함(Hey Cyan·버튼): ea 00 04 00 3c 01 01 → 앱이 3c 01 00 으로 답함
            if f.count >= 7, f[0] == 0xea, f[3] == 0x00, f[4] == 0x3c, f[5] == 0x01 {
                if f[6] == 0x01 {
                    sessionActive = true
                    onSession?(true)
                    log("🟣 AI 대화 시작")
                    send(magic: 0xea, [0x00, 0x3c, 0x01, 0x00])
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                        self?.send(magic: 0xea, [0x00, 0x3c, 0x05, 0x01])
                    }
                    if pendingCapture {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.captureInSession() }
                    } else {
                        onVoiceStart?()
                    }
                } else if f[6] == 0x00 && sessionActive {
                    sessionActive = false
                    onSession?(false)
                    log("AI 대화 끝 (안경)")
                }
            }
        }
    }

    private func handleData(_ v: Data) {
        let b = [UInt8](v)
        switch b[0] {
        case 0xe0 where b.count > 2:
            let text = String(decoding: v.dropFirst(1), as: UTF8.self).replacingOccurrences(of: "\n", with: " ")
            if text.hasPrefix("[bat]"), let r = text.range(of: "pct=") {
                let n = text[r.upperBound...].prefix { $0.isNumber }
                if let p = Int(n) { onBattery?(p) }
            }
            if !text.hasPrefix("S") { log("안경: \(text.prefix(80))") }
        case 0xa2 where b.count >= 13:
            // 보낼 것이 있음
            let key = Data(b[1..<5])
            let kind = Int(b[5]) << 8 | Int(b[6])
            let size = Int(b[9]) << 24 | Int(b[10]) << 16 | Int(b[11]) << 8 | Int(b[12])
            dataWrite(Data([0xa3]) + key + Data([0x01]))
            if kind == 0x0002 {
                fileKey = key; fileSize = size; fileData = Data(); fileIsPhoto = true
                log("📷 사진 받는 중 (\(size / 1024)KB)")
                onProgress?(0, size)
            } else {
                voiceKey = key
                log("🎙 안경이 음성을 보내기 시작함")
            }
        case 0xa4 where b.count > 8:
            let key = Data(b[1..<5])
            guard key == fileKey else { return }   // 음성 조각은 버림 (아이폰 쪽 마이크로 들음)
            fileData.append(v.dropFirst(8))
            onProgress?(fileData.count, fileSize)
            let last = b[7] == 0x01
            if last || (fileSize > 0 && fileData.count >= fileSize) {
                let img = fileSize > 0 ? fileData.prefix(fileSize) : fileData
                fileKey = nil
                log("✓ 사진 받음 \(img.count / 1024)KB")
                onPhoto?(Data(img))
            }
        default: break
        }
    }

    private func log(_ s: String) { onLog?(s) }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
