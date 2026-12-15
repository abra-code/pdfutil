// Verbs/RebuildVerb.swift - `pdfutil rebuild`: write a PDF as a new document and
// check that nothing was lost.

import Foundation

private let rebuildUsage = """
Usage: pdfutil rebuild [options] <in.pdf>

Write a PDF as a new document holding copies of its pages (with their
annotations, links and form fields), its outline and its document properties,
then compare the saved copy with the original: pages as rendered, text, page
boxes and rotation, annotations and form values, outline targets, document
properties, and the document-level and page-level entries. Nothing is saved
if anything differs, unless --allow-loss is given.

This is the copy `pdfutil encrypt` falls back to: from macOS 27 Apple's writer
encrypts a PDF re-saved as it was read with RC4, but a rebuilt document with AES
(marking it PDF 1.6). Without encryption the PDF version is kept. Content a
rebuild cannot carry includes XMP metadata, tagged structure, layers, page
labels, attachments, scripts and viewer settings. The creation date is always
reset to the time of the save: Apple's writer sets it on every new document.

The report on standard output gives the PDF version before and after and what
was carried over. An encrypted PDF is refused: use `pdfutil decrypt`, which
rebuilds it without encryption.

Options:
      --allow-loss      Save even if the copy lost something (each loss is
                        listed on standard error)
  -o, --output FILE     Output file (default: edit in place)
      --force           Overwrite an existing output file
  -h, --help            Show this help

Exit status: 0 success, 1 usage/argument error, 2 processing error (including
a copy that would lose something).
"""

func runRebuild(_ args: [String]) throws {
    var common = CommonOptions()
    var allowLoss = false
    var scanner = ArgScanner(verb: "rebuild", args)

    while let a = scanner.nextToken() {
        switch a {
        case "-h", "--help": printUsage(rebuildUsage); return
        case "--allow-loss": allowLoss = true
        case "-o", "--output": common.output = try scanner.value(a)
        case "--force": common.force = true
        case "--": scanner.endOptions()
        default: try scanner.addPositional(a)
        }
    }

    guard scanner.positionals.count == 1 else {
        throw PDFUtilError.usage("expected exactly one input PDF")
    }
    let path = scanner.positionals[0]
    let doc = try openPDF(path: path, password: nil)
    // A fresh document carries no encryption, so rebuilding an encrypted PDF would
    // quietly remove its protection. That is decrypt's job, and decrypt says so.
    guard !doc.isEncrypted else {
        throw PDFUtilError.processing("\(path) is encrypted; rebuild would write it without encryption. Use `pdfutil decrypt` for that")
    }
    let report = try saveRebuilt(doc, to: common.output, force: common.force, inPlaceOf: path,
                                 verb: "rebuild", allowLoss: allowLoss)
    writeOut("""
        version: \(report.versionBefore) -> \(report.versionAfter)
        pages: \(report.pages)
        annotations: \(report.annotations)
        outline entries: \(report.outlineEntries)
        document properties: \(report.properties)
        losses: \(report.losses.count)

        """)
}
