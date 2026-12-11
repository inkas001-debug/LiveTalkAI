import UIKit
import Vision

enum ImageTools {
    /// 크기를 줄이고 다시 그려서 위치정보(GPS) 등 메타데이터를 제거
    static func normalized(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let scale = min(1, maxSide / max(size.width, size.height))
        let newSize = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    /// AI 전송용 JPEG (긴 변 1568px)
    static func jpegForAI(_ image: UIImage) -> Data? {
        normalized(image, maxSide: 1568).jpegData(compressionQuality: 0.8)
    }

    /// 사진 속 글자 인식 (기기 내, 무료)
    static func recognizeText(in image: UIImage) async -> String {
        guard let cg = normalized(image, maxSide: 2400).cgImage else { return "" }
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.automaticallyDetectsLanguage = true
                let handler = VNImageRequestHandler(cgImage: cg, options: [:])
                try? handler.perform([request])
                let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                cont.resume(returning: lines.joined(separator: "\n"))
            }
        }
    }
}
