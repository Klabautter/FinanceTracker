import Foundation
import PDFKit
import Vision

/// Lokale Texterkennung für Bildseiten. Das Bitmap lebt nur für die Dauer
/// einer Seite. Vision erhält keine übrigen Datei- oder Kontoinformationen.
enum StatementOCR {
    struct Result {
        var words: [PDFStatementConverter.Word] = []
        var uncertain = false
        var blank = false
    }

    static func recognize(_ page: PDFPage) throws -> Result {
        try Task.checkCancellation()
        guard let source = page.pageRef else { throw PDFStatementError.unreadable }
        let bounds = page.bounds(for: .cropBox)
        let rotated = !page.rotation.isMultiple(of: 180)
        let size = rotated ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
        guard size.width.isFinite, size.height.isFinite, min(size.width, size.height) > 0 else {
            throw PDFStatementError.unreadable
        }
        let scale = min(4, 2800 / max(size.width, size.height))
        let width = Int((size.width * scale).rounded())
        let height = Int((size.height * scale).rounded())
        guard width >= 32, height >= 32,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { throw PDFStatementError.unreadable }
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(target)
        context.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
        let pageRect = CGRect(origin: .zero, size: size)
        context.concatenate(source.getDrawingTransform(.cropBox, rect: pageRect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(source)
        if let bytes = context.data?.assumingMemoryBound(to: UInt8.self),
           !UnsafeBufferPointer(start: bytes, count: width * height).contains(where: { $0 < 245 }) {
            return Result(blank: true)
        }
        guard let image = context.makeImage() else { throw PDFStatementError.unreadable }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Keine sprachbasierte Autokorrektur von Beträgen oder Kennungen.
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["de-DE", "en-US"]
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        try Task.checkCancellation()

        var result = Result()
        for observation in request.results ?? [] {
            guard let candidate = observation.topCandidates(1).first else {
                result.uncertain = true
                continue
            }
            if candidate.confidence < 0.75 { result.uncertain = true }
            let text = candidate.string
            for token in text.split(whereSeparator: \.isWhitespace) {
                let box = (try? candidate.boundingBox(for: token.startIndex..<token.endIndex))?.boundingBox
                    ?? observation.boundingBox
                result.words.append(.init(text: String(token), minX: box.minX * size.width,
                                          maxX: box.maxX * size.width, midY: (1 - box.midY) * size.height,
                                          height: box.height * size.height))
            }
        }
        return result
    }
}
