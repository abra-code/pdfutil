# rebuild verb - write a PDF as a new document and refuse any loss.

# A plain document rebuilds with nothing lost; the report says what was carried.
expect_grep "losses: 0" "$PDFUTIL" rebuild -o "$TMP/rb-text.pdf" "$FIX/text.pdf"
expect_grep "pages: 5" "$PDFUTIL" info "$TMP/rb-text.pdf"
expect_grep "needle" "$PDFUTIL" text -p 3 "$TMP/rb-text.pdf"

# Outline (pointing at the copied pages), form values and rotation survive.
expect_grep "outline entries: 3" "$PDFUTIL" rebuild -o "$TMP/rb-outline.pdf" "$FIX/outline.pdf"
expect_grep "Chapter 3  p5" "$PDFUTIL" outline "$TMP/rb-outline.pdf"
expect_ok "$PDFUTIL" rebuild -o "$TMP/rb-form.pdf" "$FIX/form-filled.pdf"
expect_grep "name (text) = Alice" "$PDFUTIL" forms "$TMP/rb-form.pdf"
expect_ok "$PDFUTIL" rebuild -o "$TMP/rb-rotated.pdf" "$FIX/rotated.pdf"
expect_grep "page 1: 612x792 pt, rotation 90" "$PDFUTIL" info "$TMP/rb-rotated.pdf"

# Losses: refused with each one named, nothing written; --allow-loss saves.
expect_ok "$PDFUTIL" pdfa -o "$TMP/rb-a.pdf" "$FIX/text.pdf"
expect_code 2 "$PDFUTIL" rebuild -o "$TMP/rb-lossy.pdf" "$TMP/rb-a.pdf"
[ -e "$TMP/rb-lossy.pdf" ] && fail "a refused rebuild left an output file"
expect_grep "XMP metadata (/Metadata)" sh -c '"$1" rebuild -o "$2" "$3" 2>&1' _ "$PDFUTIL" "$TMP/rb-lossy.pdf" "$TMP/rb-a.pdf"
expect_ok "$PDFUTIL" rebuild --allow-loss -o "$TMP/rb-lossy.pdf" "$TMP/rb-a.pdf"
expect_grep "losses: 2" "$PDFUTIL" rebuild --allow-loss --force -o "$TMP/rb-lossy.pdf" "$TMP/rb-a.pdf"

# An encrypted PDF is refused: rebuilding would drop its protection.
expect_code 2 "$PDFUTIL" rebuild -o "$TMP/rb-x.pdf" "$FIX/restricted.pdf"
expect_code 2 "$PDFUTIL" rebuild -o "$TMP/rb-x.pdf" "$FIX/locked.pdf"

# Overwrite policy and arguments.
expect_fail "$PDFUTIL" rebuild -o "$TMP/rb-text.pdf" "$FIX/text.pdf"
expect_ok   "$PDFUTIL" rebuild --force -o "$TMP/rb-text.pdf" "$FIX/text.pdf"
expect_code 1 "$PDFUTIL" rebuild
expect_code 1 "$PDFUTIL" rebuild --bogus "$FIX/text.pdf"
expect_ok "$PDFUTIL" rebuild --help
