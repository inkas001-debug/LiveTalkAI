import Foundation
import AVFoundation

/// 들리는 말의 언어를 Gemini로 알아내기 (처음 몇 초만 모아서 보냄)
final class SpokenLanguageDetector: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var samples: [Float] = []
    private var rate: Double = 16000
    private var voiced = 0.0
    private var total = 0.0
    /// 모은 소리(샘플, 샘플레이트)를 넘김
    var onReady: (([Float], Double) -> Void)?

    func arm() {
        lock.lock(); armed = true; samples = []; voiced = 0; total = 0; lock.unlock()
    }
    func disarm() { lock.lock(); armed = false; samples = []; lock.unlock() }
    var isArmed: Bool { lock.lock(); defer { lock.unlock() }; return armed }

    func feed(_ b: AVAudioPCMBuffer) {
        lock.lock()
        guard armed, let ch = b.floatChannelData, b.frameLength > 0 else { lock.unlock(); return }
        let n = Int(b.frameLength), chans = Int(b.format.channelCount)
        var sum: Float = 0
        var mono = [Float](repeating: 0, count: n)
        for c in 0..<chans { let p = ch[c]; for i in 0..<n { mono[i] += p[i] / Float(chans) } }
        for v in mono { sum += v * v }
        let dur = Double(n) / b.format.sampleRate
        rate = b.format.sampleRate
        samples += mono
        total += dur
        if sqrt(sum / Float(n)) > 0.008 { voiced += dur }
        var out: ([Float], Double)?
        if voiced >= 3 || (total >= 8 && voiced >= 1.2) {
            out = (samples, rate); armed = false; samples = []
        } else if total >= 20 {
            samples = []; total = 0; voiced = 0   // 조용하면 계속 기다림
        }
        lock.unlock()
        if let out { onReady?(out.0, out.1) }
    }

    /// Gemini에게 언어를 물어봄 → Lang (모르면 nil)
    static func ask(_ samples: [Float], rate: Double) async -> Lang? {
        let wav = VoiceMessage.wav16k(samples, rate: rate)
        // OpenAI · DeepSeek: 받아쓴 글로 아이폰에서 언어 알아내기
        if let e = AudioTranscriber.engine, e != .gemini {
            guard let text = try? await AudioTranscriber.transcribe(wav, with: e) else { return nil }
            return LanguageDetect.detect(text)
        }
        guard let key = KeychainStore.get(Engine.gemini.keychainKey)?.trimmed, !key.isEmpty else { return nil }
        let codes = Lang.all.map { "\($0.id) (\($0.englishName))" }.joined(separator: ", ")
        let prompt = "Which language is spoken in this audio? Answer with exactly one code from this list and nothing else: \(codes). If there is no clear speech, answer: none"
        let model = AppSettings.shared.translateModel(for: .gemini)
        let body: [String: Any] = ["contents": [["role": "user", "parts": [
            ["inline_data": ["mime_type": "audio/wav", "data": wav.base64EncodedString()]],
            ["text": prompt],
        ]]]]
        let name = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(name):generateContent") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cands = json["candidates"] as? [[String: Any]],
              let content = cands.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else { return nil }
        let out = parts.compactMap { ($0["thought"] as? Bool) == true ? nil : $0["text"] as? String }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "`'\". "))
        let code = out.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "(" }).first.map(String.init) ?? ""
        return Lang.all.first { $0.id.lowercased() == code.lowercased() }
    }
}
