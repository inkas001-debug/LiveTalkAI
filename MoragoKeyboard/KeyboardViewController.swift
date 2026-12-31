import UIKit
import SwiftUI
import NaturalLanguage

/// Morago 키보드: 채팅 입력칸에 한국어로 쓴 글 → 현지 말투로 바꿔 넣기, 복사한 상대 메시지 번역 + 답장 넣기
final class KeyboardViewController: UIInputViewController {
    private var host: UIHostingController<KeyboardView>?
    private let model = KeyboardModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        model.proxy = { [weak self] in self?.textDocumentProxy }
        model.nextKeyboard = { [weak self] in self?.advanceToNextInputMode() }
        model.fullAccess = { [weak self] in self?.hasFullAccess ?? false }
        let h = UIHostingController(rootView: KeyboardView(model: model, needsGlobe: needsInputModeSwitchKey))
        h.view.translatesAutoresizingMaskIntoConstraints = false
        h.view.backgroundColor = .clear
        addChild(h)
        view.addSubview(h.view)
        NSLayoutConstraint.activate([
            h.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            h.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            h.view.topAnchor.constraint(equalTo: view.topAnchor),
            h.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            h.view.heightAnchor.constraint(equalToConstant: 300),
        ])
        h.didMove(toParent: self)
        host = h
    }

    // 클립보드는 '붙여넣기' 버튼을 누를 때만 읽음 (열 때마다 읽으면 '붙여넣기 허용' 창이 떴음)

    override func textDidChange(_ textInput: UITextInput?) {
        model.refreshInput()
    }
}

@MainActor
final class KeyboardModel: ObservableObject {
    enum Screen { case home, local, incoming }
    @Published var screen: Screen = .home
    @Published var busy = false
    @Published var error: String?
    @Published var options: [KeyboardAI.Option] = []
    @Published var translation = ""
    @Published var source = ""
    @Published var inputPreview = ""
    @Published var targetID: String = KeyboardModel.savedTarget()
    @Published var tone: String = SharedStore.tone

    var proxy: () -> UITextDocumentProxy? = { nil }
    var nextKeyboard: () -> Void = {}
    var fullAccess: () -> Bool = { false }

    var target: KLang { KLang.find(targetID) }
    var mine: KLang { KLang.find(SharedStore.myLangID) }

    static func savedTarget() -> String {
        UserDefaults.standard.string(forKey: "kb.target") ?? SharedStore.theirLangID
    }
    func setTarget(_ id: String) { targetID = id; UserDefaults.standard.set(id, forKey: "kb.target") }
    func setTone(_ t: String) { tone = t; SharedStore.tone = t }

    /// 입력칸에 있는 글 (커서 앞 + 뒤)
    var currentInput: String {
        let p = proxy()
        return ((p?.documentContextBeforeInput ?? "") + (p?.documentContextAfterInput ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func refreshInput() { inputPreview = currentInput }

    @Published var engineName = KeyboardAI.engineName
    @Published var notice: String?
    @Published var imported = SharedStore.imported
    /// AI 켜기/끄기 (끄면 AI 버튼을 숨김)
    @Published var aiOn: Bool = (UserDefaults.standard.object(forKey: "kb.aiOn") as? Bool) ?? true
    func setAI(_ on: Bool) { aiOn = on; UserDefaults.standard.set(on, forKey: "kb.aiOn"); screen = .home }

    /// 시스템 '붙여넣기' 버튼으로 받은 글 (묻는 창 없음)
    /// Morago 설정이면 가져오고, 아니면 상대 메시지로 번역 + 답장 추천
    func pasted(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if t.hasPrefix(SharedStore.prefix) {
            if SharedStore.importString(t) {
                targetID = SharedStore.theirLangID; UserDefaults.standard.set(targetID, forKey: "kb.target")
                tone = SharedStore.tone
                engineName = KeyboardAI.engineName
                imported = true
                error = nil
                notice = "✓ Morago 설정을 가져왔어요 (\(engineName))"
            }
            return
        }
        detectLanguage(t)
        translate(t)
    }

    /// 붙여 넣은 상대 메시지의 언어를 알아내서 키보드 언어를 바꿈 (기기 안에서, 인터넷 없이)
    private func detectLanguage(_ t: String) {
        let letters = t.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        guard letters >= 2 else { return }
        let r = NLLanguageRecognizer()
        r.processString(t)
        guard let (lang, p) = r.languageHypotheses(withMaximum: 1).first, p >= 0.6 else { return }
        let raw = lang.rawValue
        let id: String
        if raw == "zh-Hant" { id = "zh-Hant" }
        else if raw.hasPrefix("zh") { id = "zh" }
        else { id = String(raw.prefix(2)) }
        guard id != mine.id, id != targetID, KLang.all.contains(where: { $0.id == id }) else { return }
        setTarget(id)
        notice = "🌐 \(KLang.find(id).name)로 바꿨어요"
    }

    func pickEngine(_ e: String) {
        SharedStore.pickEngine(e)
        engineName = KeyboardAI.engineName
        notice = "✓ \(engineName)로 바꿨어요"
    }

    /// 입력칸에 쓴 글을 현지 말투로
    func makeLocal() {
        error = nil
        let text = currentInput
        guard !text.isEmpty else { error = "먼저 채팅 입력칸에 한국어로 답장을 써 주세요 (다른 키보드로 쓰고 🌐로 돌아오세요)"; return }
        guard fullAccess() || KeyboardAI.appleAvailable else { error = "설정 → 일반 → 키보드 → Morago → '전체 접근 허용'을 켜 주세요"; return }
        source = text; screen = .local; options = []; busy = true
        Task {
            do { options = try await KeyboardAI.localOptions(text, target: target, mine: mine) }
            catch { self.error = error.localizedDescription }
            busy = false
            if options.isEmpty && error == nil { error = "만들지 못했어요. 다시 눌러 주세요" }
        }
    }

    /// 복사한 상대 메시지 번역 + 답장
    func translateClipboard() {
        error = nil
        guard fullAccess() else { error = "복사한 글을 읽으려면 설정 → 일반 → 키보드 → Morago → '전체 접근 허용'을 켜 주세요"; return }
        guard let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !clip.isEmpty else {
            error = "복사한 글이 없어요. 상대 메시지를 길게 눌러 복사해 주세요"; return
        }
        translate(clip)
    }

    private func translate(_ clip: String) {
        error = nil
        source = clip; screen = .incoming; options = []; translation = ""; busy = true
        Task {
            do { let (t, o) = try await KeyboardAI.incoming(clip, target: target, mine: mine); translation = t; options = o }
            catch { self.error = error.localizedDescription }
            busy = false
        }
    }

    /// 고른 글을 입력칸에 넣기 (현지 말투: 쓴 글을 바꿔 넣음 / 답장: 그대로 넣음)
    func insert(_ text: String, replace: Bool) {
        guard let p = proxy() else { return }
        if replace {
            // 한글 키보드에서 아직 조합 중인 글자(밑줄·파란 글자)를 먼저 확정해야 지워짐
            p.unmarkText()
            let after = p.documentContextAfterInput ?? ""
            if !after.isEmpty { p.adjustTextPosition(byCharacterOffset: after.count) }
            // 입력칸의 글을 지움 (앱이 앞 글을 한 번에 다 알려 주지 않을 수 있어서, 남은 글이 줄어드는 동안만 반복)
            var last = Int.max
            var tries = 0
            while tries < 30 {
                let n = (p.documentContextBeforeInput ?? "").count
                if n == 0 || n >= last { break }
                for _ in 0..<n { p.deleteBackward() }
                last = n; tries += 1
            }
        }
        p.insertText(text)
        screen = .home; options = []
        refreshInput()
    }
}

struct KeyboardView: View {
    @ObservedObject var model: KeyboardModel
    let needsGlobe: Bool
    private let purple = Color(red: 0.56, green: 0.27, blue: 0.93)

    var body: some View {
        VStack(spacing: 6) {
            topBar
            Group {
                if !model.aiOn { offView }
                else {
                    switch model.screen {
                    case .home: home
                    case .local, .incoming: results
                    }
                }
            }
            .frame(maxHeight: .infinity)
            bottomRow
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(Color(UIColor.systemGray6))
        .onAppear { model.refreshInput() }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Text("Morago").font(.system(size: 13, weight: .bold)).foregroundStyle(purple)
            Menu {
                ForEach(KLang.all) { l in Button(l.name) { model.setTarget(l.id) } }
            } label: {
                Label(model.target.name, systemImage: "globe").font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Color.white))
            }
            Menu {
                Button("친구처럼") { model.setTone("friend") }
                Button("정중하게") { model.setTone("polite") }
                Button("업무용") { model.setTone("work") }
            } label: {
                Text(["polite": "정중하게", "work": "업무용"][model.tone] ?? "친구처럼").font(.system(size: 13))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Capsule().fill(Color.white))
            }
            Spacer()
            Menu {
                ForEach(KeyboardAI.choices, id: \.id) { c in
                    Button { model.pickEngine(c.id) } label: {
                        if c.name == model.engineName { Label(c.name, systemImage: "checkmark") } else { Text(c.name) }
                    }
                }
            } label: {
                HStack(spacing: 2) {
                    Text(model.engineName).font(.system(size: 11, weight: .semibold))
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                }
                .foregroundStyle(.secondary)
            }
            Button { model.setAI(!model.aiOn) } label: {
                Text(model.aiOn ? "AI 켜짐" : "AI 꺼짐").font(.system(size: 11, weight: .bold))
                    .foregroundStyle(model.aiOn ? .white : .secondary)
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(Capsule().fill(model.aiOn ? purple : Color.white))
            }
        }
    }

    private var home: some View {
        VStack(spacing: 8) {
            if let n = model.notice { Text(n).font(.system(size: 12)).foregroundStyle(purple) }
            if let e = model.error { Text(e).font(.system(size: 12)).foregroundStyle(.red).multilineTextAlignment(.center) }
            Text(model.inputPreview.isEmpty ? "입력칸이 비어 있어요 · 다른 키보드로 한국어를 쓰고 🌐로 돌아오세요" : "입력칸: \(model.inputPreview)")
                .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            Button { model.makeLocal() } label: {
                Label("현지 말로 바꾸기 (\(model.target.name))", systemImage: "sparkles")
                    .font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(RoundedRectangle(cornerRadius: 12).fill(purple))
            }
            // 시스템 붙여넣기 버튼: 누를 때 '붙여넣기 허용' 창이 뜨지 않음
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("복사한 상대 메시지 번역 · 답장 추천").font(.system(size: 13, weight: .semibold)).foregroundStyle(purple)
                    Text(model.imported ? "상대 메시지를 복사하고 옆 버튼을 누르세요" : "Morago 앱에서 '키보드에 설정 보내기' 후 옆 버튼을 누르면 설정도 가져와요")
                        .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 4)
                PasteButtonView { model.pasted($0) }.frame(width: 110, height: 40)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.white))
        }
    }

    private var offView: some View {
        VStack(spacing: 8) {
            Text("Morago AI가 꺼져 있어요").font(.system(size: 14, weight: .semibold))
            Text("다른 키보드로 바꾸려면 🌐를 누르세요. AI를 쓰려면 오른쪽 위 'AI 꺼짐'을 누르세요.")
                .font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button { model.screen = .home; model.error = nil } label: { Label("뒤로", systemImage: "chevron.left").font(.system(size: 13)) }
                Spacer()
                Text(model.screen == .local ? "골라서 누르면 입력칸의 글이 바뀌어요" : "답장을 누르면 입력칸에 들어가요")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if let n = model.notice { Text(n).font(.system(size: 11, weight: .semibold)).foregroundStyle(purple) }
                    Text(model.source).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(3)
                    if model.screen == .incoming && !model.translation.isEmpty {
                        Text(model.translation).font(.system(size: 15, weight: .semibold))
                            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color(red: 0.94, green: 0.91, blue: 1)))
                    }
                    if model.busy { HStack { ProgressView(); Text("\(KeyboardAI.engineName)로 만드는 중…").font(.system(size: 12)) } }
                    if let e = model.error { Text(e).font(.system(size: 12)).foregroundStyle(.red) }
                    ForEach(Array(model.options.enumerated()), id: \.offset) { _, o in
                        Button { model.insert(o.text, replace: model.screen == .local) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(o.text).font(.system(size: 15, weight: .medium)).foregroundStyle(.primary).multilineTextAlignment(.leading)
                                let sub = [o.style, o.meaning].filter { !$0.isEmpty }.joined(separator: " · ")
                                if !sub.isEmpty { Text(sub).font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.leading) }
                            }
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white))
                        }
                    }
                }
            }
        }
    }

    private var bottomRow: some View {
        HStack(spacing: 6) {
            if needsGlobe {
                key(Image(systemName: "globe")) { model.nextKeyboard() }
            }
            key(Text("띄어쓰기").font(.system(size: 14)), wide: true) { model.proxy()?.insertText(" "); model.refreshInput() }
            key(Image(systemName: "delete.left")) { model.proxy()?.deleteBackward(); model.refreshInput() }
            key(Image(systemName: "return")) { model.proxy()?.insertText("\n") }
        }
        .frame(height: 40)
    }

    private func key<V: View>(_ label: V, wide: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            label.foregroundStyle(.primary)
                .frame(maxWidth: wide ? .infinity : 52, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.white).shadow(color: .black.opacity(0.15), radius: 0, y: 1))
        }
    }
}


/// 애플 시스템 붙여넣기 버튼 (사용자가 직접 누르므로 '붙여넣기 허용' 창이 뜨지 않음)
struct PasteButtonView: UIViewRepresentable {
    let onPaste: (String) -> Void
    func makeUIView(context: Context) -> PasteHost { PasteHost(onPaste: onPaste) }
    func updateUIView(_ v: PasteHost, context: Context) { v.onPaste = onPaste }
}

final class PasteHost: UIView {
    var onPaste: (String) -> Void
    init(onPaste: @escaping (String) -> Void) {
        self.onPaste = onPaste
        super.init(frame: .zero)
        let cfg = UIPasteControl.Configuration()
        cfg.displayMode = .iconAndLabel
        cfg.cornerStyle = .capsule
        cfg.baseBackgroundColor = UIColor(red: 0.56, green: 0.27, blue: 0.93, alpha: 1)
        cfg.baseForegroundColor = .white
        let c = UIPasteControl(configuration: cfg)
        c.target = self
        c.translatesAutoresizingMaskIntoConstraints = false
        addSubview(c)
        NSLayoutConstraint.activate([
            c.leadingAnchor.constraint(equalTo: leadingAnchor), c.trailingAnchor.constraint(equalTo: trailingAnchor),
            c.topAnchor.constraint(equalTo: topAnchor), c.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: ["public.plain-text", "public.text", "public.utf8-plain-text"])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool { true }
    override func paste(itemProviders: [NSItemProvider]) {
        guard let p = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return }
        _ = p.loadObject(ofClass: NSString.self) { obj, _ in
            guard let s = obj as? String else { return }
            DispatchQueue.main.async { self.onPaste(s) }
        }
    }
}
