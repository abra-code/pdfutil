// Core/ProtectCore.swift - the encrypt and decrypt verbs.
// encrypt saves the document as it was read when PDFKit writes that with AES, and
// otherwise a checked rebuilt copy (see encryptDocument). decrypt always writes a
// fresh PDFDocument holding copies of the pages, with the outline and Info
// attributes reattached. Annotations, links, outline, and form fields survive.

import Foundation
import PDFKit

// Map an --allow FLAGS spec to the OR'd PDFAccessPermissions raw value. The flag
// names are the same short names the info verb prints (kPermissionFlags). With no
// spec (nil), every permission is allowed.
func accessPermissionRaw(fromAllow spec: String?) throws -> UInt {
    guard let spec = spec else {
        return kPermissionFlags.reduce(0) { $0 | $1.0.rawValue }
    }
    let names = spec.split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        .filter { !$0.isEmpty }
    guard !names.isEmpty else {
        throw PDFUtilError.usage("--allow expects a comma-separated flag list")
    }
    var raw: UInt = 0
    for name in names {
        guard let entry = kPermissionFlags.first(where: { $0.1 == name }) else {
            let valid = kPermissionFlags.map { $0.1 }.joined(separator: ", ")
            throw PDFUtilError.usage("unknown permission '\(name)' (valid: \(valid))")
        }
        raw |= entry.0.rawValue
    }
    return raw
}

// Encrypt: at least one of the two passwords is required. When only one kind is
// given it is used for both write options (so the file always has an owner and a
// user password). Permissions restrict what a user-password holder may do; an
// owner-password holder is unrestricted (this is standard PDF behavior).
//
// The document is first saved as it was read, which keeps everything. On macOS 26
// (measured on 26.7.3) PDFKit writes that with AES-128 (as PDF 1.6). On macOS 27
// (27.2.1 and 27.3) it writes RC4 for a document opened from a file, whatever its
// version, and AES only for a fresh document; so when the plain save is not AES, or
// does not lock as asked, it is discarded and the document is rebuilt instead (see
// RebuildCore.swift). A source that is already encrypted goes straight to the
// rebuild: re-saving one is where PDFKit keeps stale /O and /U entries (see savePDF). The rebuild is compared with
// the source and refused on any loss unless `allowLoss`. A result that is not
// AES-encrypted is never saved. Deciding from the written file rather than from the
// macOS version keeps this right if a later release changes the writer again.
func encryptDocument(path: String, output: String?, force: Bool,
                     userPassword: String?, ownerPassword: String?, allow: String?,
                     allowLoss: Bool) throws {
    guard userPassword != nil || ownerPassword != nil else {
        throw PDFUtilError.usage("at least one of --user-password / --owner-password is required")
    }
    let doc = try openPDF(path: path, password: nil)
    let user = userPassword ?? ownerPassword!
    let owner = ownerPassword ?? userPassword!
    let raw = try accessPermissionRaw(fromAllow: allow)

    let options: [PDFDocumentWriteOption: Any] = [
        .userPasswordOption: user,
        .ownerPasswordOption: owner,
        .accessPermissionsOption: NSNumber(value: raw),
    ]
    // The write options set new passwords, and savePDF checks the result
    // against the user password among them.
    do {
        guard !doc.isEncrypted else { throw PlainSaveNotAES() }
        try savePDF(doc, to: output, writeOptions: options, force: force, inPlaceOf: path,
                    password: nil) { url in
            let scheme = try encryptionScheme(at: url)
            guard scheme == .aes128 || scheme == .aes256 else { throw PlainSaveNotAES() }
            // The new passwords must be the ones in force: locked when there is a
            // user password, and full access only with the owner password.
            try autoreleasepool {
                guard let written = PDFDocument(url: url), written.isEncrypted,
                      written.isLocked == !user.isEmpty,
                      written.unlock(withPassword: owner), written.permissionsStatus == .owner else {
                    throw PlainSaveNotAES()
                }
            }
        }
    } catch is PlainSaveNotAES {
        try saveRebuilt(doc, to: output, writeOptions: options, force: force, inPlaceOf: path,
                        verb: "encrypt", allowLoss: allowLoss)
    }
}

/// The plain save of an opened document was not AES-encrypted with the new
/// passwords (macOS 27), or was not tried (an already-encrypted source).
private struct PlainSaveNotAES: Error {}

// Decrypt: open with the password and write out an unencrypted copy.
//
// A plain re-save is not enough: PDFKit keeps the opened document's encryption
// dictionary and the output stays encrypted (verified with qpdf). We instead
// rebuild a fresh PDFDocument from page copies - a new document carries no
// encryption - and reattach the outline and Info attributes. Page-level
// annotations (including form widgets) travel with the page copies; a
// document-level AcroForm dictionary, if any, is not carried over.
func decryptDocument(path: String, output: String?, force: Bool, password: String?) throws {
    let src = try openPDF(path: path, password: password)
    let out = PDFDocument()
    for i in 0..<src.pageCount {
        try autoreleasepool {
            guard let page = src.page(at: i)?.copy() as? PDFPage else {
                throw PDFUtilError.processing("cannot copy page \(i + 1) of \(path)")
            }
            out.insert(page, at: out.pageCount)
        }
    }
    if let root = src.outlineRoot { out.outlineRoot = root }
    if let attrs = src.documentAttributes { out.documentAttributes = attrs }
    try savePDF(out, to: output, writeOptions: [:], force: force, inPlaceOf: path, password: nil)
}
