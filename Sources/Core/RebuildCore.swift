// Core/RebuildCore.swift - copy a document into a fresh PDFDocument, and check that
// nothing observable was lost on the way.
//
// Why a rebuild: on macOS 27, PDFKit saves a document that was opened from a file
// through a writer that encrypts with RC4 (whatever the file's PDF version) and drops
// an outline set after opening; a document built in memory is written as PDF 1.6 and
// encrypted with AES-128. A fresh document, however, carries only what PDFKit models:
// the pages (with their annotations), the outline and the Info attributes. Everything
// else in the source's catalog - XMP metadata, tagged structure, layers, page labels,
// attachments, scripts, viewer settings - is not written.
//
// So every rebuild is checked after the fact: the written file is reopened and compared
// with the source on everything this file can observe (catalog entries, Info entries,
// page dictionaries, boxes, rotation, text, annotations, outline and each page's
// rendering). A difference refuses the save unless the caller allows loss.
//
// The rendering comparison tolerates small differences: a rebuilt page draws a few
// pixels up to about 10 levels (of 255) apart from the original where a plain re-save
// matches exactly (measured on macOS 27.2 over the system's own PDFs), while the real
// losses seen there - a changed glyph, a dropped form tree, a dropped transparency
// group - moved pixels by 50 to 64 levels.

import Foundation
import PDFKit

// MARK: - Rebuild

/// A fresh document holding copies of `src`'s pages, its outline (pointing at the
/// copies) and its Info attributes. Links and outline entries that pointed at a page of
/// `src` are pointed at the same page of the copy.
func rebuiltCopy(of src: PDFDocument) throws -> PDFDocument {
    let out = PDFDocument()
    for i in 0..<src.pageCount {
        try autoreleasepool {
            guard let page = src.page(at: i)?.copy() as? PDFPage else {
                throw PDFUtilError.processing("cannot copy page \(i + 1)")
            }
            out.insert(page, at: out.pageCount)
        }
    }
    for i in 0..<out.pageCount {
        for annotation in out.page(at: i)?.annotations ?? [] {
            if let dest = annotation.destination, let moved = remapped(dest, from: src, to: out) {
                annotation.destination = moved
            }
            if let goTo = annotation.action as? PDFActionGoTo, let moved = remapped(goTo.destination, from: src, to: out) {
                annotation.action = PDFActionGoTo(destination: moved)
            }
        }
    }
    if let root = src.outlineRoot {
        out.outlineRoot = copiedOutline(root, from: src, to: out)
    }
    if let attrs = src.documentAttributes {
        out.documentAttributes = attrs
    }
    return out
}

/// The same place on the copy's page with the same index, or nil when `dest` does not
/// point at a page of `src`.
private func remapped(_ dest: PDFDestination, from src: PDFDocument, to out: PDFDocument) -> PDFDestination? {
    guard let page = dest.page, page.document === src else { return nil }
    let index = src.index(for: page)
    guard index >= 0, let target = out.page(at: index) else { return nil }
    let moved = PDFDestination(page: target, at: dest.point)
    moved.zoom = dest.zoom
    return moved
}

private func copiedOutline(_ node: PDFOutline, from src: PDFDocument, to out: PDFDocument) -> PDFOutline {
    let copy = PDFOutline()
    copy.label = node.label
    copy.isOpen = node.isOpen
    if let dest = node.destination {
        copy.destination = remapped(dest, from: src, to: out) ?? dest
    } else if let goTo = node.action as? PDFActionGoTo {
        copy.action = PDFActionGoTo(destination: remapped(goTo.destination, from: src, to: out) ?? goTo.destination)
    } else if let action = node.action {
        copy.action = action
    }
    for i in 0..<node.numberOfChildren {
        if let child = node.child(at: i) {
            copy.insertChild(copiedOutline(child, from: src, to: out), at: copy.numberOfChildren)
        }
    }
    return copy
}

/// What a rebuild carried over, for the verb's report.
struct RebuildReport {
    var versionBefore: String
    var versionAfter: String
    var pages: Int
    var outlineEntries: Int
    var annotations: Int
    var properties: Int
    var losses: [String]
    var scheme: EncryptionScheme
}

/// Rebuild `src` into a fresh document and save it under the overwrite policy. The
/// written file is reopened (with the owner password when the write options encrypt it)
/// and compared with `src`; any difference refuses the save unless `allowLoss`. When
/// the write options set a password, a file that is not AES-encrypted is refused too.
@discardableResult
func saveRebuilt(_ src: PDFDocument,
                 to output: String?,
                 writeOptions: [PDFDocumentWriteOption: Any] = [:],
                 force: Bool,
                 inPlaceOf inputPath: String,
                 verb: String,
                 allowLoss: Bool) throws -> RebuildReport {
    let before = try snapshot(of: src)
    let copy = try rebuiltCopy(of: src)
    let encrypting = writeOptions[.userPasswordOption] != nil || writeOptions[.ownerPasswordOption] != nil
    let unlockWith = (writeOptions[.ownerPasswordOption] as? String) ?? (writeOptions[.userPasswordOption] as? String)
    var report = RebuildReport(versionBefore: pdfVersion(src.documentRef), versionAfter: "?",
                               pages: before.pages.count, outlineEntries: before.outline.count,
                               annotations: before.pages.reduce(0) { $0 + $1.annotations.count },
                               properties: before.info.count, losses: [], scheme: .none)

    try savePDF(copy, to: output, writeOptions: writeOptions, force: force,
                inPlaceOf: inputPath, password: nil) { url in
        try autoreleasepool {
            guard let written = PDFDocument(url: url) else {
                throw PDFUtilError.processing("the rebuilt copy does not open")
            }
            if written.isLocked || written.isEncrypted, let unlockWith {
                _ = written.unlock(withPassword: unlockWith)
            }
            guard !written.isLocked else {
                throw PDFUtilError.processing("the rebuilt copy does not open with its own password")
            }
            if encrypting && !written.isEncrypted {
                throw PDFUtilError.processing("PDFKit wrote the copy without encryption; nothing was saved")
            }
            report.versionAfter = pdfVersion(written.documentRef)
            report.losses = differences(from: before, to: try snapshot(of: written))
                + (try renderingDifferences(src, written))
        }
        report.scheme = try encryptionScheme(at: url)
        if encrypting && report.scheme != .aes128 && report.scheme != .aes256 {
            throw PDFUtilError.processing("PDFKit wrote \(report.scheme.rawValue) encryption instead of AES; nothing was saved")
        }
        try settleLosses(report.losses, verb: verb, allowLoss: allowLoss)
    }
    return report
}

private func pdfVersion(_ doc: CGPDFDocument?) -> String {
    guard let doc else { return "?" }
    var major: Int32 = 0, minor: Int32 = 0
    doc.getVersion(majorVersion: &major, minorVersion: &minor)
    return "\(major).\(minor)"
}

// MARK: - What can be compared

/// Everything about a document that a rebuild is checked against.
struct DocumentSnapshot {
    var catalogKeys: Set<String>
    var info: [String: String]
    var outline: [String]
    var pages: [PageSnapshot]
}

struct PageSnapshot {
    var keys: Set<String>
    var boxes: String
    var rotation: Int
    var text: String
    var annotations: [String]
}

/// Catalog entries a fresh document writes itself, or that are compared another way
/// (Outlines: through the outline tree). /Version only raises the header's version.
private let regeneratedCatalogKeys: Set<String> = ["Type", "Pages", "Outlines", "Version"]

/// Page entries the writer regenerates: the tree link, the type, and the content and
/// resource objects (compared through the rendering). The others are compared by what
/// they mean, since the writer may drop an entry that states the default (a crop box
/// equal to the media box): /Annots through the annotations, the boxes through their
/// effective rectangles, /Rotate through the rotation.
private let regeneratedPageKeys: Set<String> = [
    "Type", "Parent", "Contents", "Resources", "Annots",
    "MediaBox", "CropBox", "BleedBox", "TrimBox", "ArtBox", "Rotate",
]

/// Info entries the writer sets on every save. A fresh document is also given the
/// save time as its CreationDate whatever its attributes say (macOS 27.2: neither the
/// documentAttributes nor a write option changes that), so the original creation date
/// cannot be carried; the verbs' help states it instead of the comparison refusing it.
private let regeneratedInfoKeys: Set<String> = ["Producer", "ModDate", "CreationDate"]

/// What a catalog entry holds, for the refusal message.
private let catalogKeyMeaning: [String: String] = [
    "Metadata": "XMP metadata",
    "StructTreeRoot": "tagged structure (accessibility)",
    "MarkInfo": "the tagged-PDF marker",
    "OCProperties": "layers (optional content)",
    "AcroForm": "the form's field tree and settings",
    "Names": "named destinations, attachments or scripts",
    "Dests": "named destinations",
    "PageLabels": "page labels",
    "OpenAction": "the action run on opening",
    "AA": "document actions",
    "ViewerPreferences": "viewer preferences",
    "PageLayout": "the initial page layout",
    "PageMode": "the initial panel (outline, thumbnails...)",
    "Lang": "the document language",
    "Threads": "article threads",
    "URI": "the base URI",
    "OutputIntents": "the output intent (PDF/A or print color profile)",
    "Collection": "the portfolio",
    "AF": "associated files",
    "Perms": "permission signatures",
    "Legal": "the legal attestation",
    "Requirements": "viewer requirements",
    "Extensions": "the developer extensions",
    "PieceInfo": "application data",
    "SpiderInfo": "web capture data",
]

/// A snapshot of `doc` as it stands (for a written file: as reopened and unlocked).
func snapshot(of doc: PDFDocument) throws -> DocumentSnapshot {
    let cgDoc = doc.documentRef
    var pages: [PageSnapshot] = []
    for i in 0..<doc.pageCount {
        try autoreleasepool {
            guard let page = doc.page(at: i) else {
                throw PDFUtilError.processing("cannot read page \(i + 1)")
            }
            let boxes = [PDFDisplayBox.mediaBox, .cropBox, .bleedBox, .trimBox, .artBox]
                .map { rectText(page.bounds(for: $0)) }.joined(separator: " ")
            pages.append(PageSnapshot(
                keys: dictionaryKeys(page.pageRef?.dictionary).subtracting(regeneratedPageKeys),
                boxes: boxes,
                rotation: page.rotation,
                text: collapsedWhitespace(page.string ?? ""),
                annotations: page.annotations.map { describe($0, in: doc) }))
        }
    }
    var outline: [String] = []
    if let root = doc.outlineRoot { flatten(root, depth: 0, in: doc, into: &outline) }
    return DocumentSnapshot(
        catalogKeys: dictionaryKeys(cgDoc?.catalog).subtracting(regeneratedCatalogKeys),
        info: infoEntries(cgDoc?.info).filter { !regeneratedInfoKeys.contains($0.key) },
        outline: outline,
        pages: pages)
}

/// Each way `after` differs from `before`, in words, empty when they match.
func differences(from before: DocumentSnapshot, to after: DocumentSnapshot) -> [String] {
    var found: [String] = []
    for key in before.catalogKeys.subtracting(after.catalogKeys).sorted() {
        found.append("\(catalogKeyMeaning[key].map { "\($0) (/\(key))" } ?? "the catalog entry /\(key)")")
    }
    for key in before.info.keys.sorted() where before.info[key] != after.info[key] {
        found.append(after.info[key] == nil ? "the document property \(key)" : "the document property \(key) changed")
    }
    if before.outline != after.outline {
        found.append("the outline (\(before.outline.count) entries became \(after.outline.count), or they point elsewhere)")
    }
    if before.pages.count != after.pages.count {
        found.append("pages (\(before.pages.count) became \(after.pages.count))")
        return found
    }
    for (i, (a, b)) in zip(before.pages, after.pages).enumerated() {
        let n = i + 1
        for key in a.keys.subtracting(b.keys).sorted() { found.append("page \(n): the page entry /\(key)") }
        if a.boxes != b.boxes { found.append("page \(n): page boxes changed") }
        if a.rotation != b.rotation { found.append("page \(n): rotation changed") }
        if a.text != b.text { found.append("page \(n): text changed") }
        if a.annotations != b.annotations {
            found.append("page \(n): annotations changed (\(a.annotations.count) became \(b.annotations.count), or their targets, fields or values differ)")
        }
    }
    return found
}

/// Turn the differences of a rebuild into the verb's outcome: nothing when there are
/// none, a refusal naming each loss when loss is not allowed, else a warning per loss.
func settleLosses(_ losses: [String], verb: String, allowLoss: Bool) throws {
    guard !losses.isEmpty else { return }
    let list = losses.map { "  - \($0)" }.joined(separator: "\n")
    if !allowLoss {
        throw PDFUtilError.processing("""
            the copy PDFKit can write would lose:
            \(list)
            Nothing was saved. Pass --allow-loss to save it without these.
            """)
    }
    writeErr("pdfutil \(verb): saved without:\n\(list)\n")
}

// MARK: - Helpers

private func dictionaryKeys(_ dict: CGPDFDictionaryRef?) -> Set<String> {
    guard let dict else { return [] }
    var keys: Set<String> = []
    CGPDFDictionaryApplyBlock(dict, { key, _, _ in
        keys.insert(String(cString: key))
        return true
    }, nil)
    return keys
}

/// The Info dictionary's entries, each value as text (strings decoded; other kinds by
/// type). Empty values are left out: the writer drops an empty string or array, and
/// nothing is lost with it.
private func infoEntries(_ dict: CGPDFDictionaryRef?) -> [String: String] {
    guard let dict else { return [:] }
    var entries: [String: String] = [:]
    CGPDFDictionaryApplyBlock(dict, { key, object, _ in
        let text = objectText(object)
        if !text.isEmpty && text != "(array of 0)" { entries[String(cString: key)] = text }
        return true
    }, nil)
    return entries
}

private func objectText(_ object: CGPDFObjectRef) -> String {
    switch CGPDFObjectGetType(object) {
    case .string:
        var value: CGPDFStringRef?
        if CGPDFObjectGetValue(object, .string, &value), let value, let text = CGPDFStringCopyTextString(value) {
            return text as String
        }
        return "(string)"
    case .name:
        var value: UnsafePointer<CChar>?
        if CGPDFObjectGetValue(object, .name, &value), let value { return "/" + String(cString: value) }
        return "(name)"
    case .integer:
        var value: CGPDFInteger = 0
        return CGPDFObjectGetValue(object, .integer, &value) ? String(value) : "(integer)"
    case .real:
        var value: CGPDFReal = 0
        return CGPDFObjectGetValue(object, .real, &value) ? String(Double(value)) : "(real)"
    case .boolean:
        var value: CGPDFBoolean = 0
        return CGPDFObjectGetValue(object, .boolean, &value) ? (value != 0 ? "true" : "false") : "(boolean)"
    case .null: return "null"
    case .array:
        var value: CGPDFArrayRef?
        return CGPDFObjectGetValue(object, .array, &value) && value != nil ? "(array of \(CGPDFArrayGetCount(value!)))" : "(array)"
    case .dictionary: return "(dictionary)"
    case .stream: return "(stream)"
    @unknown default: return "(unknown)"
    }
}

/// `text` with each run of whitespace made one space. PDFKit infers line breaks and
/// spaces from where the glyphs sit, and a rebuilt page can come out with a line break
/// where the original had a space, so only the characters themselves are compared.
private func collapsedWhitespace(_ text: String) -> String {
    text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

private func rectText(_ r: CGRect) -> String {
    String(format: "%.2f,%.2f,%.2f,%.2f", r.origin.x, r.origin.y, r.width, r.height)
}

private func pageNumber(_ page: PDFPage?, in doc: PDFDocument) -> String {
    guard let page, page.document === doc else { return "elsewhere" }
    return "p\(doc.index(for: page) + 1)"
}

private func describe(_ a: PDFAnnotation, in doc: PDFDocument) -> String {
    var parts = [a.type ?? "?", rectText(a.bounds)]
    if let name = a.fieldName { parts.append("field=\(name)") }
    if let value = a.widgetStringValue { parts.append("value=\(value)") }
    if a.widgetFieldType == .button { parts.append("state=\(a.buttonWidgetState.rawValue)") }
    if let contents = a.contents, !contents.isEmpty { parts.append("contents=\(contents)") }
    if let url = a.url { parts.append("url=\(url.absoluteString)") }
    if let dest = a.destination { parts.append("dest=\(pageNumber(dest.page, in: doc))") }
    if let goTo = a.action as? PDFActionGoTo { parts.append("goto=\(pageNumber(goTo.destination.page, in: doc))") }
    if let url = (a.action as? PDFActionURL)?.url { parts.append("action-url=\(url.absoluteString)") }
    return parts.joined(separator: " ")
}

private func flatten(_ node: PDFOutline, depth: Int, in doc: PDFDocument, into out: inout [String]) {
    for i in 0..<node.numberOfChildren {
        guard let child = node.child(at: i) else { continue }
        let target = child.destination?.page ?? (child.action as? PDFActionGoTo)?.destination.page
        out.append("\(depth) \(child.label ?? "") \(pageNumber(target, in: doc))")
        flatten(child, depth: depth + 1, in: doc, into: &out)
    }
}

/// Pages of `b` that do not draw like the same page of `a`: rendered at 72 dpi, some
/// pixel differs by more than `renderTolerance` levels in a color channel. Page by page,
/// so no more than two renderings are held at a time.
func renderingDifferences(_ a: PDFDocument, _ b: PDFDocument) throws -> [String] {
    var found: [String] = []
    for i in 0..<min(a.pageCount, b.pageCount) {
        try autoreleasepool {
            guard let pa = a.page(at: i), let pb = b.page(at: i) else { return }
            let ia: CGImage, ib: CGImage
            do {
                ia = try renderPageToImage(pa, dpi: 72, transparent: false)
                ib = try renderPageToImage(pb, dpi: 72, transparent: false)
            } catch PDFUtilError.processing(let reason) {
                throw PDFUtilError.processing("page \(i + 1) cannot be rendered to compare the copy with the original (\(reason)); nothing was saved")
            }
            if !imagesMatch(ia, ib) { found.append("page \(i + 1): the page renders differently") }
        }
    }
    return found
}

private let renderTolerance = 16

private func imagesMatch(_ a: CGImage, _ b: CGImage) -> Bool {
    guard a.width == b.width, a.height == b.height, a.bytesPerRow == b.bytesPerRow,
          let da = a.dataProvider?.data as Data?, let db = b.dataProvider?.data as Data?,
          da.count == db.count else { return false }
    return da.withUnsafeBytes { pa in
        db.withUnsafeBytes { pb in
            for i in 0..<da.count where abs(Int(pa[i]) - Int(pb[i])) > renderTolerance { return false }
            return true
        }
    }
}

// MARK: - Encryption scheme

enum EncryptionScheme: String {
    case none = "no encryption"
    case rc4 = "RC4"
    case aes128 = "AES-128"
    case aes256 = "AES-256"
}

/// The scheme named by the file's encryption dictionary. That dictionary is never itself
/// encrypted and never inside an object stream, so the raw bytes show it. Only that
/// dictionary is searched: names are not encrypted either, so a name such as /AESV2 kept
/// from the source in a page or catalog entry also shows in an RC4 file. A dictionary
/// that cannot be found reads as RC4, so it is never taken for AES.
func encryptionScheme(at url: URL) throws -> EncryptionScheme {
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    // The trailer is written last, so the last /Encrypt is its entry.
    guard let key = data.range(of: Data("/Encrypt".utf8), options: .backwards) else { return .none }
    guard let dict = encryptionDictionary(in: data, after: key.upperBound) else { return .rc4 }
    func has(_ token: String) -> Bool { dict.range(of: Data(token.utf8)) != nil }
    if has("/AESV3") { return .aes256 }
    if has("/AESV2") { return .aes128 }
    return .rc4
}

/// The bytes of the encryption dictionary that the trailer's /Encrypt entry, ending at
/// `start`, names: the object "N G obj ... endobj" for a reference, or the rest of the
/// trailer for a direct dictionary. Nil when neither is found.
private func encryptionDictionary(in data: Data, after start: Data.Index) -> Data? {
    func isSpace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 || b == 0x0C || b == 0x00 }
    var i = start
    func skipSpace() { while i < data.endIndex && isSpace(data[i]) { i += 1 } }
    func number() -> Int? {
        let first = i
        while i < data.endIndex && data[i] >= 0x30 && data[i] <= 0x39 { i += 1 }
        return i > first && i - first < 11 ? Int(String(decoding: data[first..<i], as: UTF8.self)) : nil
    }
    skipSpace()
    if data[i...].starts(with: Data("<<".utf8)) { return data[i...] }
    guard let object = number() else { return nil }
    skipSpace()
    guard let generation = number() else { return nil }
    skipSpace()
    guard i < data.endIndex && data[i] == UInt8(ascii: "R") else { return nil }
    // The object's definition, taken from its last occurrence as a reader would.
    let header = Data("\(object) \(generation) obj".utf8)
    var searchEnd = data.endIndex
    while let found = data.range(of: header, options: .backwards, in: data.startIndex..<searchEnd) {
        if found.lowerBound == data.startIndex || isSpace(data[found.lowerBound - 1]) {
            guard let end = data.range(of: Data("endobj".utf8), in: found.upperBound..<data.endIndex) else { return nil }
            return data[found.upperBound..<end.lowerBound]
        }
        searchEnd = found.lowerBound
    }
    return nil
}
