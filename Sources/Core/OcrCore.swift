// Core/OcrCore.swift - optical character recognition via the Vision framework.
// Every page is rasterized (OCR always works on pixels; the `text` verb is the
// text-layer reader) and recognized text is returned in reading order. The
// --searchable path instead draws each recognized word, invisibly, over the page.

import Foundation
import PDFKit
import Vision
import CoreGraphics
import CoreText

// Recognize text on one rendered page image, returned as lines in reading order:
// top to bottom (boundingBox.midY descending), then left to right (midX
// ascending) for observations sharing a line (midY within 0.01 normalized).
func recognizeText(in image: CGImage, languages: [String], fast: Bool) throws -> [String] {
    let observations = try recognize(image, languages: languages, fast: fast)
    // Reading order: quantize midY into ~0.01-tall row bands, then sort by band
    // (top first) and midX (left first). Quantizing up front keeps the comparator
    // a strict weak ordering (transitive), so the output order is deterministic;
    // a raw abs-tolerance compare is not transitive across a band boundary.
    func band(_ o: VNRecognizedTextObservation) -> Int { Int((o.boundingBox.midY / 0.01).rounded()) }
    let ordered = observations.sorted { a, b in
        let ba = band(a), bb = band(b)
        if ba != bb { return ba > bb }
        return a.boundingBox.midX < b.boundingBox.midX
    }
    return ordered.compactMap { $0.topCandidates(1).first?.string }
}

private func recognize(_ image: CGImage, languages: [String], fast: Bool) throws -> [VNRecognizedTextObservation] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = fast ? .fast : .accurate
    request.usesLanguageCorrection = true
    if !languages.isEmpty {
        request.recognitionLanguages = languages
    }

    // Vision is handed a pixel buffer, not the CGImage: measured on macOS 27.2,
    // each perform on a CGImage (or a CIImage) keeps about one image's worth of
    // memory (34 MB for a letter page at 300 dpi) for the life of the process,
    // so a long scan grew by that much per page. A CVPixelBuffer does not.
    let handler = VNImageRequestHandler(cvPixelBuffer: try pixelBuffer(from: image), options: [:])
    do {
        try handler.perform([request])
    } catch {
        throw PDFUtilError.processing("text recognition failed: \(error.localizedDescription)")
    }

    return request.results ?? []
}

// A copy of `image` in a 32-bit BGRA pixel buffer, rows top first as Vision expects.
private func pixelBuffer(from image: CGImage) throws -> CVPixelBuffer {
    var created: CVPixelBuffer?
    let status = CVPixelBufferCreate(kCFAllocatorDefault, image.width, image.height,
                                     kCVPixelFormatType_32BGRA, nil, &created)
    guard status == kCVReturnSuccess, let buffer = created else {
        throw PDFUtilError.processing("cannot create a \(image.width)x\(image.height) pixel buffer for text recognition")
    }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height,
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
        throw PDFUtilError.processing("cannot prepare a page image for text recognition")
    }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return buffer
}

// OCR the selected pages (0-based) and join them. Pages are separated by a
// form-feed page break (always on, so multi-page output is unambiguous).
func ocrText(doc: PDFDocument, pages: [Int], dpi: Double,
             languages: [String], fast: Bool) throws -> String {
    var parts: [String] = []
    parts.reserveCapacity(pages.count)

    for idx in pages {
        let pageText = try autoreleasepool { () throws -> String in
            guard let page = doc.page(at: idx) else {
                throw PDFUtilError.processing("cannot read page \(idx + 1)")
            }
            let image = try renderPageToImage(page, dpi: dpi, transparent: false)
            return try recognizeText(in: image, languages: languages, fast: fast)
                .joined(separator: "\n")
        }
        parts.append(pageText)
    }
    return parts.joined(separator: "\u{0C}\n")
}

// MARK: - Searchable layer
//
// PDFKit's own OCR-embed (the saveTextFromOCROption write option) writes no text
// layer at all on macOS 27, so the layer is drawn here: each page is recognized
// like the print path does, and every recognized word is drawn in the invisible
// text mode over the page, sized and turned to fill the word's box. Readers find,
// select and copy that text; nothing changes in how the page looks.
//
// The words are drawn by a PDFPage subclass (OcrLayerPage) whose draw(with:to:)
// adds them after the page's own content. PDFKit uses that drawing when it writes
// the document, and the document is otherwise saved as it was read, so the
// outline, annotations, links and form fields stay as they were.
//
// Two facts measured on macOS 27.2 shape the drawing. While PDFKit writes, it
// calls draw(with:to:) in page space (the page's own coordinates, before its
// rotation) and transform(for:) returns the identity there, so the mapping from
// the rendered image back to page space is worked out before the save. And
// Vision gives each word's corners, so a word is drawn along its own baseline:
// that covers pages whose /Rotate turns the text, and slightly skewed scans.

/// A recognized word, by its corners in the page's display space: the crop box as
/// shown (rotation applied), in points, origin bottom-left.
struct RecognizedWord {
    let text: String
    let bottomLeft: CGPoint
    let bottomRight: CGPoint
    let topLeft: CGPoint
}

final class OcrTextLayer {
    let words: [RecognizedWord]
    let displayToPage: CGAffineTransform
    init(words: [RecognizedWord], displayToPage: CGAffineTransform) {
        self.words = words
        self.displayToPage = displayToPage
    }
}

final class OcrLayerPage: PDFPage {
    // PDFKit creates pages through an Objective-C initializer that does not run
    // Swift's stored-property defaults, so a stored property starts as zeroed
    // memory. An optional class reference reads that as nil; most other types
    // (an array, a struct) would crash on first use.
    var textLayer: OcrTextLayer?

    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        super.draw(with: box, to: context)
        guard let layer = textLayer, !layer.words.isEmpty else { return }
        context.saveGState()
        context.concatenate(layer.displayToPage)
        context.setTextDrawingMode(.invisible)
        for word in layer.words { drawInvisible(word, in: context) }
        context.restoreGState()
    }
}

private final class OcrLayerDelegate: NSObject, PDFDocumentDelegate {
    func classForPage() -> AnyClass { OcrLayerPage.self }
}

private func drawInvisible(_ word: RecognizedWord, in context: CGContext) {
    let along = hypot(word.bottomRight.x - word.bottomLeft.x, word.bottomRight.y - word.bottomLeft.y)
    let across = hypot(word.topLeft.x - word.bottomLeft.x, word.topLeft.y - word.bottomLeft.y)
    guard along > 0, across > 0 else { return }
    let font = CTFontCreateWithName("Helvetica" as CFString, across, nil)
    let bare = CTLineCreateWithAttributedString(NSAttributedString(string: word.text, attributes: [.font: font]))
    let natural = CTLineGetTypographicBounds(bare, nil, nil, nil)
    guard natural > 0 else { return }
    // The trailing space is what makes extractors see a word break: separately
    // placed words with no space between them are read as one word.
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: word.text + " ", attributes: [.font: font]))
    context.saveGState()
    context.translateBy(x: word.bottomLeft.x, y: word.bottomLeft.y)
    context.rotate(by: atan2(word.bottomRight.y - word.bottomLeft.y, word.bottomRight.x - word.bottomLeft.x))
    context.scaleBy(x: along / natural, y: 1)
    // The box spans ascender to descender; put the baseline a fifth of the way up.
    context.textPosition = CGPoint(x: 0, y: across * 0.2)
    CTLineDraw(line, context)
    context.restoreGState()
}

/// The words on `page`, recognized from a rendering at `dpi`.
private func recognizeWords(on page: PDFPage, dpi: Double, languages: [String], fast: Bool) throws -> [RecognizedWord] {
    let image = try renderPageToImage(page, dpi: dpi, transparent: false)
    let width = CGFloat(image.width) * 72 / CGFloat(dpi)
    let height = CGFloat(image.height) * 72 / CGFloat(dpi)
    func point(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * width, y: p.y * height) }
    var words: [RecognizedWord] = []
    for observation in try recognize(image, languages: languages, fast: fast) {
        guard let candidate = observation.topCandidates(1).first else { continue }
        let text = candidate.string
        var index = text.startIndex
        while let start = text[index...].firstIndex(where: { !$0.isWhitespace }) {
            let end = text[start...].firstIndex(where: { $0.isWhitespace }) ?? text.endIndex
            let box: VNRectangleObservation = (try? candidate.boundingBox(for: start..<end)) ?? observation
            words.append(RecognizedWord(text: String(text[start..<end]), bottomLeft: point(box.bottomLeft),
                                        bottomRight: point(box.bottomRight), topLeft: point(box.topLeft)))
            index = end
        }
    }
    return words
}

private func hasText(_ page: PDFPage) -> Bool {
    !(page.string ?? "").allSatisfy { $0.isWhitespace }
}

/// What --searchable did, for the verb's note on stderr.
struct SearchableResult {
    var recognized = 0
    var skipped = 0
    var words = 0
}

/// Recognize the selected pages (all when `pages` is nil) and save the document
/// with an invisible text layer over each. Pages that already have text are
/// left alone. The written file is checked before it replaces anything: each
/// layered page must have text, and a sample word must sit where it was seen.
func ocrSearchable(path: String, password: String?, pages: String?, output: String, force: Bool,
                   dpi: Double, languages: [String], fast: Bool) throws -> SearchableResult {
    let delegate = OcrLayerDelegate()
    let doc = try openPDF(path: path, password: password, delegate: delegate)
    let indices = try resolvePages(pages, pageCount: doc.pageCount) ?? Array(0..<doc.pageCount)
    var result = SearchableResult()
    var samples: [(index: Int, word: String, rect: CGRect)] = []

    for index in indices {
        try autoreleasepool {
            guard let page = doc.page(at: index) as? OcrLayerPage else {
                throw PDFUtilError.processing("cannot prepare page \(index + 1) for a text layer")
            }
            if hasText(page) { result.skipped += 1; return }
            // Recognize and redraw the page's own content only. With annotations
            // displayed, super.draw paints their appearances into the content
            // PDFKit writes for this page, while the annotations are also kept:
            // a widget's value then stays in the page as text after the field
            // changes, and a deleted annotation stays visible.
            page.displaysAnnotations = false
            let words = try recognizeWords(on: page, dpi: dpi, languages: languages, fast: fast)
            result.recognized += 1
            guard !words.isEmpty else { return }
            let toPage = page.transform(for: .cropBox).inverted()
            page.textLayer = OcrTextLayer(words: words, displayToPage: toPage)
            result.words += words.count
            if let sample = words.max(by: { $0.text.count < $1.text.count }), sample.text.count >= 3 {
                let corners = [sample.bottomLeft, sample.bottomRight, sample.topLeft]
                let xs = corners.map(\.x), ys = corners.map(\.y)
                let rect = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
                samples.append((index, sample.text, rect.applying(toPage)))
            }
        }
    }

    try savePDF(doc, to: output, force: force, inPlaceOf: path, password: password) { url in
        try autoreleasepool {
            guard let written = PDFDocument(url: url) else {
                throw PDFUtilError.processing("the written PDF does not open")
            }
            if written.isLocked, let password { _ = written.unlock(withPassword: password) }
            for index in indices {
                guard let before = doc.page(at: index) as? OcrLayerPage, before.textLayer != nil else { continue }
                guard let page = written.page(at: index), hasText(page) else {
                    throw PDFUtilError.processing("PDFKit wrote page \(index + 1) without the text layer; nothing was saved")
                }
            }
            for sample in samples {
                guard let page = written.page(at: sample.index) else { continue }
                if !wordSits(sample.word, on: page, near: sample.rect) {
                    throw PDFUtilError.processing("the text layer on page \(sample.index + 1) is not where the text is (\"\(sample.word)\"); nothing was saved")
                }
            }
        }
    }
    // PDFDocument holds its delegate weakly; keep it alive through the save.
    withExtendedLifetime(delegate) {}
    return result
}

/// Whether some occurrence of `word` on `page` overlaps `rect` (page space, grown
/// by a few points for rounding).
private func wordSits(_ word: String, on page: PDFPage, near rect: CGRect) -> Bool {
    let text = (page.string ?? "") as NSString
    let target = rect.insetBy(dx: -4, dy: -4)
    var range = text.range(of: word)
    while range.location != NSNotFound {
        if let bounds = page.selection(for: range)?.bounds(for: page), bounds.intersects(target) { return true }
        let next = range.location + range.length
        range = text.range(of: word, range: NSRange(location: next, length: text.length - next))
    }
    return false
}
