// Verbs/OcrVerb.swift - `pdfutil ocr`: recognize text in a PDF (Vision), either
// printed to stdout/-o or embedded as a searchable layer.

import Foundation

private let ocrUsage = """
Usage: pdfutil ocr [options] <in.pdf>

Recognize text with the Vision framework. OCR always rasterizes each page first,
so it works on scanned/image-only PDFs (use 'pdfutil text' to read an existing
text layer). Recognized text is printed in reading order, pages separated by a
form-feed page break.

With --searchable, the document is instead saved with an invisible text layer:
each recognized word is placed over the page where it was seen, so the scan can
be searched, selected and copied while it looks exactly as before. Pages that
already have text are left alone, and -p/--pages, --lang, --fast and --dpi
apply as they do when printing. The rest of the document is saved as it was
read: outline, annotations, links and form fields are kept.

Options:
  -p, --pages RANGE   Only these pages (default: all)
      --lang TAG      Recognition language (BCP-47, e.g. en-US); repeatable.
                      Omitted: Vision auto-detects.
      --fast          Use the fast recognition level instead of accurate
      --dpi N         Rasterization resolution (default 300, clamped 72-600)
      --searchable    Embed a searchable text layer and save (requires -o)
  -o, --output FILE   Output text file, or the output PDF with --searchable
      --password PW   Password for an encrypted PDF
      --force         Overwrite an existing output file
  -h, --help          Show this help

Exit status: 0 success, 1 usage/argument error, 2 processing error.
"""

func runOcr(_ args: [String]) throws {
    var common = CommonOptions()
    var languages: [String] = []
    var fast = false
    var dpi: Double = 300
    var searchable = false
    var scanner = ArgScanner(verb: "ocr", args)

    while let a = scanner.nextToken() {
        switch a {
        case "-h", "--help": printUsage(ocrUsage); return
        case "-p", "--pages": common.pages = try scanner.value(a)
        case "--lang": languages.append(try scanner.value(a))
        case "--fast": fast = true
        case "--dpi":
            dpi = try positiveDouble(try scanner.value(a), option: "--dpi")
        case "--searchable": searchable = true
        case "-o", "--output": common.output = try scanner.value(a)
        case "--password": common.password = try scanner.value(a)
        case "--force": common.force = true
        case "--": scanner.endOptions()
        default: try scanner.addPositional(a)
        }
    }

    guard scanner.positionals.count == 1 else {
        throw PDFUtilError.usage("expected exactly one input PDF")
    }
    let path = scanner.positionals[0]

    // Validated from parsed state alone, BEFORE the input is opened, so a bad
    // command line reports a usage error (exit 1) rather than whatever the file
    // turns out to be (exit 2 for missing or password-protected).
    if searchable && common.output == nil {
        throw PDFUtilError.usage("--searchable requires -o/--output")
    }

    // Clamp to a sane rasterization range (matches the plan's 72-600 bound).
    dpi = min(600, max(72, dpi))

    if searchable, let output = common.output {
        let result = try ocrSearchable(path: path, password: common.password, pages: common.pages,
                                       output: output, force: common.force,
                                       dpi: dpi, languages: languages, fast: fast)
        var note = "ocr: \(result.words) words on \(result.recognized) page\(result.recognized == 1 ? "" : "s")"
        if result.skipped > 0 {
            note += "; \(result.skipped) page\(result.skipped == 1 ? "" : "s") already had text and \(result.skipped == 1 ? "was" : "were") left alone"
        }
        writeErr(note + "\n")
        return
    }

    let doc = try openPDF(path: path, password: common.password)
    let pages = try resolvePages(common.pages, pageCount: doc.pageCount) ?? Array(0..<doc.pageCount)
    let text = try ocrText(doc: doc, pages: pages, dpi: dpi, languages: languages, fast: fast)
    try writeTextOutput(text, to: common.output, force: common.force)
}
