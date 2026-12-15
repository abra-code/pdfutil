# encrypt / decrypt verbs - password round-trip and permission flags.

# Encrypt with a user password; the output cannot be read without it.
expect_ok "$PDFUTIL" encrypt --user-password secret -o "$TMP/enc.pdf" "$FIX/text.pdf"
expect_code 2 "$PDFUTIL" text "$TMP/enc.pdf"
expect_grep "PAGE-1-MARKER" "$PDFUTIL" text --password secret "$TMP/enc.pdf"

# Decrypt restores an openable file.
expect_ok "$PDFUTIL" decrypt --password secret -o "$TMP/dec.pdf" "$TMP/enc.pdf"
expect_grep "PAGE-1-MARKER" "$PDFUTIL" text "$TMP/dec.pdf"

# Structural check on the raw bytes: the encryption dictionary is required to be
# unencrypted and outside any object stream, so a byte grep sees it without
# needing any crypto support. This is the primary assertion - it always runs.
assert_encrypted() {
    if ! LC_ALL=C grep -aqE '/Encrypt[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+R' "$1"; then
        fail "$1: trailer carries no /Encrypt reference"
    fi
    if ! LC_ALL=C grep -aqE '/Filter[[:space:]]*/Standard' "$1"; then
        fail "$1: no standard security handler dictionary"
    fi
    # AES only: encrypt refuses an RC4 result, which PDFKit writes for a document
    # re-saved as it was read (macOS 27).
    if ! LC_ALL=C grep -aqE '/(AESV2|AESV3)' "$1"; then
        fail "$1: encryption dictionary names no AES crypt filter"
    fi
}
assert_not_encrypted() {
    if LC_ALL=C grep -aqE '/Encrypt[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+R' "$1"; then
        fail "$1: still carries an /Encrypt reference"
    fi
}
assert_encrypted "$TMP/enc.pdf"
assert_not_encrypted "$TMP/dec.pdf"

# qpdf cross-checks the same two files (guarded on qpdf's presence). Reporting a
# file as unencrypted needs no crypto, but opening one does: encrypt writes V4/R4
# (AES-128), whose key derivation runs RC4, which lives in OpenSSL's legacy
# provider. qpdf builds that cannot load that provider refuse R<=4 files
# outright, so treat that as a skip rather than a failure.
if [ -x "$QPDF" ]; then
    "$QPDF" --show-encryption "$TMP/dec.pdf" 2>/dev/null | grep -qi "not encrypted" \
        || fail "decrypt output is still encrypted"
    qenc=$("$QPDF" --show-encryption --password=secret "$TMP/enc.pdf" 2>&1 || true)
    case "$qenc" in
        *"legacy provider"*)
            echo "  (skipping qpdf encryption check: no openssl legacy provider)" ;;
        *)
            printf '%s\n' "$qenc" | grep -qiE "R = |bits" \
                || fail "encrypt output does not report an encryption scheme" ;;
    esac
fi

# The outline and form values survive, by the plain save or the rebuilt copy.
expect_ok "$PDFUTIL" encrypt --user-password s -o "$TMP/enco.pdf" "$FIX/outline.pdf"
expect_grep "Chapter 2  p3" "$PDFUTIL" outline --password s "$TMP/enco.pdf"
assert_encrypted "$TMP/enco.pdf"
expect_ok "$PDFUTIL" encrypt --user-password s -o "$TMP/encf.pdf" "$FIX/form-filled.pdf"
expect_grep "Alice" "$PDFUTIL" forms --password s "$TMP/encf.pdf"

# A rebuilt copy that would lose something is refused and nothing is written;
# --allow-loss saves it and lists the loss on stderr. A pdfa output carries XMP
# metadata and an output intent, which a rebuilt document cannot hold. Where the
# writer encrypts the plain save with AES (macOS 26) there is no rebuild: the save
# keeps everything and succeeds.
expect_ok "$PDFUTIL" pdfa -o "$TMP/enc-a.pdf" "$FIX/text.pdf"
enc_status=0
"$PDFUTIL" encrypt --user-password s -o "$TMP/enc-lossy.pdf" "$TMP/enc-a.pdf" >/dev/null 2>&1 || enc_status=$?
if [ "$enc_status" = 0 ]; then
    assert_encrypted "$TMP/enc-lossy.pdf"
else
    [ "$enc_status" = 2 ] || fail "expected exit 0 or 2 from encrypt of a pdfa copy, got $enc_status"
    [ -e "$TMP/enc-lossy.pdf" ] && fail "a refused encrypt left an output file"
    expect_grep "XMP metadata" sh -c '"$1" encrypt --user-password s --allow-loss -o "$2" "$3" 2>&1' _ "$PDFUTIL" "$TMP/enc-lossy.pdf" "$TMP/enc-a.pdf"
    assert_encrypted "$TMP/enc-lossy.pdf"
fi

# Only the encryption dictionary decides AES: a name /AESV2 kept from the source in
# a catalog or page entry must not let an RC4 save through. On macOS 27 the plain
# save is RC4 and the rebuild drops the entries (refused without --allow-loss).
printf '%s\n' '%PDF-1.4' \
    '1 0 obj << /Type /Catalog /Pages 2 0 R /Foo /AESV2 >> endobj' \
    '2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj' \
    '3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Bar /AESV2 >> endobj' \
    'trailer << /Size 4 /Root 1 0 R >>' '%%EOF' > "$TMP/enc-name.pdf"
"$PDFUTIL" encrypt --user-password s --allow-loss -o "$TMP/enc-name-out.pdf" "$TMP/enc-name.pdf" >/dev/null 2>&1 || true
[ -e "$TMP/enc-name-out.pdf" ] || fail "encrypt of a PDF naming /AESV2 wrote nothing"
LC_ALL=C grep -aqE '/V[[:space:]]+[45]' "$TMP/enc-name-out.pdf" \
    || fail "encrypt of a PDF naming /AESV2 wrote RC4 (no /V 4 or 5)"

# Permissions: a user-password reader is limited to --allow; the owner is not.
expect_ok "$PDFUTIL" encrypt --user-password u --owner-password o --allow printing \
    -o "$TMP/encp.pdf" "$FIX/text.pdf"
expect_grep "permissions: printing" "$PDFUTIL" info --password u "$TMP/encp.pdf"
expect_nogrep "copying" "$PDFUTIL" info --password u "$TMP/encp.pdf"

# Passwords may be read from stdin instead of argv (the -stdin family).
printf 'pipepw' | expect_ok "$PDFUTIL" encrypt --user-password-stdin -o "$TMP/encs.pdf" "$FIX/text.pdf"
expect_grep "PAGE-1-MARKER" "$PDFUTIL" text --password pipepw "$TMP/encs.pdf"
printf 'pipepw' | expect_ok "$PDFUTIL" decrypt --password-stdin -o "$TMP/decs.pdf" "$TMP/encs.pdf"
expect_grep "PAGE-1-MARKER" "$PDFUTIL" text "$TMP/decs.pdf"

# A flag and its -stdin form are mutually exclusive; only one stdin password.
printf 'x' | expect_code 1 "$PDFUTIL" encrypt --user-password u --user-password-stdin -o "$TMP/x.pdf" "$FIX/text.pdf"
printf 'x' | expect_code 1 "$PDFUTIL" encrypt --user-password-stdin --owner-password-stdin -o "$TMP/x.pdf" "$FIX/text.pdf"
printf 'x' | expect_code 1 "$PDFUTIL" decrypt --password p --password-stdin "$TMP/encs.pdf"
# An empty stdin password is a usage error, not a silent empty password.
printf '' | expect_code 1 "$PDFUTIL" decrypt --password-stdin "$TMP/encs.pdf"

# Argument errors.
expect_code 1 "$PDFUTIL" encrypt -o "$TMP/x.pdf" "$FIX/text.pdf"
expect_code 1 "$PDFUTIL" encrypt --user-password p --allow bogus -o "$TMP/x.pdf" "$FIX/text.pdf"
# No password for a PDF that needs one is a processing error naming the fix,
# like every other verb; a PDF that opens without one needs none (restrictions.sh).
expect_code 2 "$PDFUTIL" decrypt -o "$TMP/x.pdf" "$TMP/enc.pdf"
expect_grep "password-protected (use --password)" sh -c '"$1" decrypt -o "$2" "$3" 2>&1' _ "$PDFUTIL" "$TMP/x.pdf" "$TMP/enc.pdf"

expect_ok "$PDFUTIL" encrypt --help
expect_ok "$PDFUTIL" decrypt --help
