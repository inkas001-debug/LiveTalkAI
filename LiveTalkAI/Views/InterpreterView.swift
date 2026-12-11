import SwiftUI
import UIKit
import AVFoundation

// MARK: - 동시통역 화면 로직

@MainActor
final class InterpreterViewModel: ObservableObject {
    struct Line: Identifiable {
        let id = UUID()
        var original: String
        var translated: String
        var mine: Bool
        var failed = false
    }

    struct BigCard: Identifiable {
        let id = UUID()
        let text: String
    }

    @Published var lines: [Line] = []
    @Published var partial = ""
    @Published var partialTranslation = ""
    @Published var isRunning = false
    @Published var myTurn = false
    @Published var routeInfo = ""
    @Published var errorMessage: String?
    @Published var bigCard: BigCard?
    @Published var photoBusy = false

    private let streamer = SpeechStreamer()
    private let settings = AppSettings.shared
    private var routeObserver: NSObjectProtocol?

    // 실시간 미리보기 번역 상태
    private var segmentGen = 0
    private var pendingPartial: String?
    private var partialInFlight = false

    init() {
        streamer.onPartial = { [weak self] text in
            MainActor.assumeIsolated { self?.handlePartial(text) }
        }
        streamer.onFinal = { [weak self] text in
            MainActor.assumeIsolated { self?.handleFinal(text) }
        }
        streamer.onError = { [weak self] msg in
            MainActor.assumeIsolated { self?.errorMessage = msg }
        }
    }

    private var sourceLang: Lang { myTurn ? settings.myLang : settings.theirLang }

    func toggleRunning() {
        if isRunning {
            stop()
        } else {
            Task { await start() }
        }
    }

    func start() async {
        errorMessage = nil
        guard await Permissions.requestMicAndSpeech() else {
            errorMessage = "마이크와 음성인식 권한을 허용해 주세요. (아이폰 설정 → LiveTalk AI)"
            return
        }
        AudioOwner.claim { [weak self] in
            MainActor.assumeIsolated { self?.stop() }
        }
        do {
            routeInfo = try AudioRouteManager.configure(micMode: settings.micMode)
            streamer.silenceInterval = settings.silenceSeconds
            try streamer.start(localeID: sourceLang.speechLocale, onDevice: settings.onDeviceSpeech)
            Speaker.shared.pauseTarget = streamer
            isRunning = true
            UIApplication.shared.isIdleTimerDisabled = true
            observeRouteChanges()
        } catch {
            errorMessage = error.localizedDescription
            streamer.stop()
        }
    }

    func stop() {
        streamer.stop()
        isRunning = false
        partial = ""
        partialTranslation = ""
        pendingPartial = nil
        segmentGen += 1
        UIApplication.shared.isIdleTimerDisabled = false
        if let o = routeObserver {
            NotificationCenter.default.removeObserver(o)
            routeObserver = nil
        }
    }

    func toggleMyTurn() {
        guard isRunning else {
            myTurn.toggle()
            return
        }
        streamer.flush()          // 지금까지 들은 말은 이전 방향으로 번역
        myTurn.toggle()
        do {
            try streamer.switchLanguage(localeID: sourceLang.speechLocale)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func clear() {
        lines.removeAll()
        partial = ""
        partialTranslation = ""
    }

    // MARK: 말하는 중 실시간 번역 (애플 내장, 무료)

    private func handlePartial(_ text: String) {
        partial = text
        guard !text.isEmpty else {
            pendingPartial = nil
            return
        }
        guard settings.livePartial, settings.theirLangID != settings.myLangID else { return }
        pendingPartial = text
        guard !partialInFlight else { return }
        partialInFlight = true
        Task {
            while let t = pendingPartial {
                pendingPartial = nil
                let gen = segmentGen
                let translator = myTurn ? AppleTranslator.reverse : AppleTranslator.forward
                if let r = try? await translator.translate(t), gen == segmentGen, !partial.isEmpty {
                    partialTranslation = r
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            partialInFlight = false
        }
    }

    // 이어폰 연결/해제 시 다시 설정
    private func observeRouteChanges() {
        guard routeObserver == nil else { return }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue)
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                if reason == .newDeviceAvailable || reason == .oldDeviceUnavailable {
                    self.restart()
                } else {
                    self.routeInfo = AudioRouteManager.routeDescription()
                }
            }
        }
    }

    private func restart() {
        streamer.stop()
        do {
            routeInfo = try AudioRouteManager.configure(micMode: settings.micMode)
            try streamer.start(localeID: sourceLang.speechLocale, onDevice: settings.onDeviceSpeech)
        } catch {
            errorMessage = error.localizedDescription
            stop()
        }
    }

    private func handleFinal(_ text: String) {
        let preview = partialTranslation
        segmentGen += 1
        pendingPartial = nil
        partial = ""
        partialTranslation = ""
        let mine = myTurn
        let from = mine ? settings.myLang : settings.theirLang
        let to = mine ? settings.theirLang : settings.myLang
        let line = Line(original: text, translated: preview.isEmpty ? "번역 중…" : preview + " …", mine: mine)
        lines.append(line)
        let id = line.id
        Task {
            do {
                let result = try await TranslationService.translate(text, from: from, to: to, forward: !mine)
                update(id) { $0.translated = result }
                if mine {
                    if settings.showCardForMine { bigCard = BigCard(text: result) }
                    if settings.speakMine {
                        Speaker.shared.speak(result, lang: to.ttsCode, rate: settings.speechRate, toSpeaker: settings.mineToSpeaker)
                    }
                } else if settings.speakTranslation {
                    Speaker.shared.speak(result, lang: to.ttsCode, rate: settings.speechRate)
                }
            } catch {
                update(id) {
                    $0.translated = "⚠️ " + error.localizedDescription
                    $0.failed = true
                }
            }
        }
    }

    /// 메뉴판·표지판 사진 → 글자 인식 → 내 언어로 번역
    func translatePhotos(_ images: [UIImage]) {
        photoBusy = true
        Task {
            for img in images {
                let text = await ImageTools.recognizeText(in: img)
                guard !text.trimmed.isEmpty else {
                    lines.append(Line(original: "📷 사진", translated: "사진에서 글자를 찾지 못했습니다.", mine: false, failed: true))
                    continue
                }
                let line = Line(original: "📷 " + text, translated: "번역 중…", mine: false)
                lines.append(line)
                do {
                    let result = try await TranslationService.translate(
                        text, from: settings.theirLang, to: settings.myLang, forward: true, detectSource: true)
                    update(line.id) { $0.translated = result }
                } catch {
                    update(line.id) {
                        $0.translated = "⚠️ " + error.localizedDescription
                        $0.failed = true
                    }
                }
            }
            photoBusy = false
        }
    }

    private func update(_ id: UUID, _ change: (inout Line) -> Void) {
        if let i = lines.firstIndex(where: { $0.id == id }) {
            change(&lines[i])
        }
    }
}

// MARK: - 동시통역 화면

struct InterpreterView: View {
    @EnvironmentObject var settings: AppSettings
    @StateObject private var vm = InterpreterViewModel()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                Divider()
                transcript
                Divider()
                controls
            }
            .navigationTitle("동시통역")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        vm.clear()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(vm.lines.isEmpty)
                }
            }
            .fullScreenCover(item: $vm.bigCard) { card in
                BigCardView(text: card.text)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(vm.myTurn ? settings.myLang.name : settings.theirLang.name).bold()
                Image(systemName: "arrow.right")
                Text(vm.myTurn ? settings.theirLang.name : settings.myLang.name).bold()
                Button {
                    settings.swapLanguages()
                } label: {
                    Image(systemName: "arrow.left.arrow.right.circle")
                }
                .disabled(vm.isRunning)
                Spacer()
                Text(settings.translateEngine.shortTitle)
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.blue.opacity(0.15)))
            }
            if !vm.routeInfo.isEmpty {
                Text(vm.routeInfo)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let e = vm.errorMessage {
                Text(e)
                    .font(.caption)
                    .foregroundStyle(Color.red)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if vm.lines.isEmpty && vm.partial.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "waveform.circle")
                                .font(.system(size: 48))
                                .foregroundStyle(.secondary)
                            Text("'통역 시작'을 누르고 아이폰을 말하는 사람이나 TV 쪽으로 두세요.")
                            Text("'내가 말하기'를 누르면 내 말을 상대 언어로 바꿔 보여 줍니다.")
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                    }
                    ForEach(vm.lines) { line in
                        LineCard(line: line)
                    }
                    if !vm.partial.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(vm.partial)
                                .font(.footnote)
                                .italic()
                                .foregroundStyle(.secondary)
                            if !vm.partialTranslation.isEmpty {
                                Text(vm.partialTranslation)
                                    .font(.title3)
                                    .fontWeight(.semibold)
                                    .foregroundStyle(Color.blue)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 14)
                                .strokeBorder(Color.blue.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [5]))
                        )
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding()
            }
            .onChange(of: vm.lines.count) {
                withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: vm.partial) {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: vm.partialTranslation) {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 28) {
            AttachButton(onImages: { vm.translatePhotos($0) }) {
                VStack(spacing: 4) {
                    Image(systemName: vm.photoBusy ? "hourglass" : "camera.viewfinder")
                        .font(.title2)
                    Text("사진 번역").font(.caption2)
                }
                .frame(width: 64, height: 64)
                .background(Circle().fill(Color(.secondarySystemBackground)))
            }

            Button {
                vm.toggleRunning()
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: vm.isRunning ? "stop.fill" : "mic.fill")
                        .font(.title)
                    Text(vm.isRunning ? "중지" : "통역 시작").font(.caption)
                }
                .frame(width: 96, height: 96)
                .background(Circle().fill(vm.isRunning ? Color.red : Color.blue))
                .foregroundStyle(Color.white)
            }

            Button {
                vm.toggleMyTurn()
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "person.wave.2.fill")
                        .font(.title2)
                    Text(vm.myTurn ? "내 말 중" : "내가 말하기").font(.caption2)
                }
                .frame(width: 64, height: 64)
                .background(Circle().fill(vm.myTurn ? Color.orange : Color(.secondarySystemBackground)))
                .foregroundStyle(vm.myTurn ? Color.white : Color.primary)
            }
        }
        .padding(.vertical, 14)
    }
}

struct LineCard: View {
    let line: InterpreterViewModel.Line

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(line.original)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text(line.translated)
                .font(.title3)
                .fontWeight(.semibold)
                .foregroundStyle(line.failed ? Color.red : Color.primary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(line.mine ? Color.orange.opacity(0.15) : Color(.secondarySystemBackground))
        )
        .textSelection(.enabled)
    }
}

/// 상대방에게 보여 주는 큰 글씨 화면
struct BigCardView: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Text(text)
                .font(.system(size: 40, weight: .bold))
                .foregroundStyle(Color.white)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.3)
                .padding(24)
        }
        .overlay(alignment: .bottom) {
            Text("화면을 누르면 닫힙니다")
                .font(.footnote)
                .foregroundStyle(Color.gray)
                .padding(.bottom, 30)
        }
        .contentShape(Rectangle())
        .onTapGesture { dismiss() }
    }
}
