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
    /// 안경이 AI 대화 중 (이때만 AI 사진을 받아 줌)
    @Published private(set) var sessionActive = false
    private var photoWaiter: ((UIImage?) -> Void)?

    /// AI 대화 중 사진을 찍어 받아 옴 (대화 질문에 사진이 필요할 때)
    func captureForChat(_ done: @escaping (UIImage?) -> Void) {
        guard connected, sessionActive else { done(nil); return }
        photoWaiter = done
        waitingPhoto = true
        add("🤖 질문에 맞춰 AI 사진 찍기")
        link?.captureInSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, let w = self.photoWaiter else { return }
            self.photoWaiter = nil; self.waitingPhoto = false
            self.add("사진이 오지 않아서 글만 보냈어요"); w(nil)
        }
    }

    private var answerDelay: Double = 0
    func endSession() { link?.endSession(after: answerDelay); answerDelay = 0 }
    func sendUserText(_ t: String) { guard !t.isEmpty else { return }; link?.sendText(t, user: true) }
    /// AI 답변을 안경으로도 보냄 (안경 쪽 대화 상태를 HeyCyan과 같게 맞춤)
    func sendAnswer(_ t: String) {
        guard connected, sessionActive, !t.isEmpty else { return }
        let n = HK01Link.utf8Chunks(t, max: 180).count
        answerDelay = 0.08 * Double(n + 2) + 0.1
        link?.sendText(t, user: false)
    }

    // MARK: 안경 사진 보관함

    struct Photo: Identifiable, Hashable { let id: String; let url: URL; let date: Date }
    @Published private(set) var photos: [Photo] = []

    private static var photoFolder: URL {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("glasses", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    func loadPhotos() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: Self.photoFolder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        photos = files.filter { $0.pathExtension.lowercased() == "jpg" }.map { u in
            let d = (try? u.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date.distantPast
            return Photo(id: u.lastPathComponent, url: u, date: d)
        }.sorted { $0.date > $1.date }
    }

    private func savePhoto(_ data: Data) {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let url = Self.photoFolder.appendingPathComponent("glasses-\(f.string(from: Date())).jpg")
        try? data.write(to: url)
        loadPhotos()
    }

    func deletePhoto(_ p: Photo) { try? FileManager.default.removeItem(at: p.url); loadPhotos() }

    func usePhotoInChat(_ p: Photo) {
        guard let img = UIImage(contentsOfFile: p.url.path) else { return }
        onAIImage?(img)
    }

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
            self.savePhoto(data)
            self.lastImage = img
            if let w = self.photoWaiter { self.photoWaiter = nil; w(img) } else { self.onAIImage?(img) }
        }
        l.onVoiceStart = { [weak self] in self?.onWake?() }
        l.onSession = { [weak self] on in self?.sessionActive = on }
        add("블루투스 준비")
        loadPhotos()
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
        progress = 0
        add("🤖 AI 사진 요청")
        link?.capturePhoto()
        guard sessionActive else { return }   // 대화가 아니면 Hey Cyan을 기다림
        waitingPhoto = true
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
