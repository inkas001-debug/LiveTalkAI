import UIKit
import Vision
import CoreImage

/// 사진 속 글자 덩어리 (문단 단위)
struct TextBlock: Identifiable {
    let id = UUID()
    var text: String
    /// 이미지 기준 위치 (0~1, 왼쪽 위 기준)
    var rect: CGRect
    /// 글자 기울기 (라디안, 시계 방향 +)
    var angle: Double
    var lineCount: Int
    var translated: String?
    var background: UIColor = .white
    var darkText = true
}

enum TextScanner {
    private struct Line {
        let text: String
        let rect: CGRect
        let angle: Double
    }

    private static let context = CIContext()

    /// 글자 인식 → 줄을 문단으로 묶기
    static func blocks(in cg: CGImage, fast: Bool) async -> [TextBlock] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: recognize(cg, fast: fast))
            }
        }
    }

    private static func recognize(_ cg: CGImage, fast: Bool) -> [TextBlock] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = fast ? .fast : .accurate
        request.usesLanguageCorrection = !fast
        request.automaticallyDetectsLanguage = true
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        try? handler.perform([request])
        let w = Double(cg.width), h = Double(cg.height)

        var lines: [Line] = []
        for obs in request.results ?? [] {
            guard let cand = obs.topCandidates(1).first else { continue }
            let t = cand.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            let b = obs.boundingBox
            let rect = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
            let dx = Double(obs.topRight.x - obs.topLeft.x) * w
            let dy = Double(obs.topLeft.y - obs.topRight.y) * h
            var angle = atan2(dy, dx)
            if abs(angle) > 0.6 { angle = 0 }
            lines.append(Line(text: t, rect: rect, angle: angle))
        }
        lines.sort { $0.rect.minY < $1.rect.minY }

        // 비슷한 왼쪽 위치·크기로 바로 아래에 이어지는 줄은 한 문단으로
        var groups: [[Line]] = []
        for line in lines {
            if var last = groups.last, let prev = last.last {
                let gap = line.rect.minY - prev.rect.maxY
                let sameLeft = abs(line.rect.minX - prev.rect.minX) < 0.06
                let overlap = min(line.rect.maxX, prev.rect.maxX) - max(line.rect.minX, prev.rect.minX)
                let overlapping = overlap > min(line.rect.width, prev.rect.width) * 0.5
                let ratio = line.rect.height / max(prev.rect.height, 0.0001)
                if gap < prev.rect.height * 0.9 && gap > -prev.rect.height * 0.5
                    && (sameLeft || overlapping) && ratio > 0.6 && ratio < 1.6 {
                    last.append(line)
                    groups[groups.count - 1] = last
                    continue
                }
            }
            groups.append([line])
        }

        return groups.map { g in
            let rect = g.dropFirst().reduce(g[0].rect) { $0.union($1.rect) }
            return TextBlock(text: g.map { $0.text }.joined(separator: " "),
                             rect: rect, angle: g[0].angle, lineCount: g.count)
        }
    }

    /// 글자 자리의 평균 배경색 (번역문을 덮을 때 사용)
    static func applyColors(_ blocks: inout [TextBlock], image cg: CGImage) {
        let ci = CIImage(cgImage: cg)
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        for i in blocks.indices {
            let r = blocks[i].rect
            let extent = CGRect(x: r.minX * W, y: (1 - r.maxY) * H, width: r.width * W, height: r.height * H)
            guard extent.width > 1, extent.height > 1,
                  let filter = CIFilter(name: "CIAreaAverage",
                                        parameters: [kCIInputImageKey: ci, kCIInputExtentKey: CIVector(cgRect: extent)]),
                  let out = filter.outputImage else { continue }
            var px = [UInt8](repeating: 0, count: 4)
            context.render(out, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            // 평균에는 글자색도 섞이므로 조금 밝게(또는 어둡게) 보정
            var rr = CGFloat(px[0]) / 255, gg = CGFloat(px[1]) / 255, bb = CGFloat(px[2]) / 255
            let lum = 0.299 * rr + 0.587 * gg + 0.114 * bb
            let dark = lum > 0.45
            let k: CGFloat = dark ? 0.25 : -0.25
            rr = min(1, max(0, rr + k)); gg = min(1, max(0, gg + k)); bb = min(1, max(0, bb + k))
            blocks[i].background = UIColor(red: rr, green: gg, blue: bb, alpha: 1)
            blocks[i].darkText = dark
        }
    }

    /// 이미지를 화면에 맞출 때의 위치 계산 (fill: 꽉 채우기 / fit: 전체 보이기)
    static func displayFrame(imageSize: CGSize, in view: CGSize, fill: Bool) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let sx = view.width / imageSize.width, sy = view.height / imageSize.height
        let s = fill ? max(sx, sy) : min(sx, sy)
        let w = imageSize.width * s, h = imageSize.height * s
        return CGRect(x: (view.width - w) / 2, y: (view.height - h) / 2, width: w, height: h)
    }

    static func viewRect(_ norm: CGRect, frame: CGRect) -> CGRect {
        CGRect(x: frame.minX + norm.minX * frame.width, y: frame.minY + norm.minY * frame.height,
               width: norm.width * frame.width, height: norm.height * frame.height)
    }
}
