# ocr verb - Vision recognition, printed or embedded as an invisible text layer.

# (a) OCR of the image-only scan recovers its text.
expect_grep "OCRTEST" "$PDFUTIL" ocr -p 1 "$FIX/image.pdf"
expect_grep "12345"   "$PDFUTIL" ocr -p 1 "$FIX/image.pdf"

# (b) --searchable embeds a text layer that the text verb can then extract,
# word by word (spaces between words, not one run).
expect_ok "$PDFUTIL" ocr --searchable -o "$TMP/searchable.pdf" "$FIX/image.pdf"
expect_grep "OCRTEST HELLO 12345" "$PDFUTIL" text "$TMP/searchable.pdf"
expect_grep "SECOND PAGE SCAN" "$PDFUTIL" text "$TMP/searchable.pdf"

# The layer follows the page's rotation: on a page turned by /Rotate the words
# still extract in order (a layer drawn the wrong way reads one word per line,
# reversed, or not at all).
for deg in 90 180 270; do
    expect_ok "$PDFUTIL" rotate "$deg" -o "$TMP/ocr-rot$deg.pdf" "$FIX/image.pdf"
    expect_ok "$PDFUTIL" ocr --searchable -o "$TMP/ocr-rot$deg-s.pdf" "$TMP/ocr-rot$deg.pdf"
    expect_grep "OCRTEST HELLO 12345" "$PDFUTIL" text "$TMP/ocr-rot$deg-s.pdf"
done

# -p limits the layer to those pages.
expect_ok "$PDFUTIL" ocr --searchable -p 2 -o "$TMP/ocr-p2.pdf" "$FIX/image.pdf"
expect_grep "SECOND PAGE SCAN" "$PDFUTIL" text -p 2 "$TMP/ocr-p2.pdf"
expect_nogrep "OCRTEST" "$PDFUTIL" text -p 1 "$TMP/ocr-p2.pdf"

# Pages that already have text are left alone (no doubled text), and the rest of
# the document - here its outline - is kept.
expect_grep "already had text" sh -c '"$1" ocr --searchable -o "$2" "$3" 2>&1' _ "$PDFUTIL" "$TMP/ocr-outline.pdf" "$FIX/outline.pdf"
expect_grep "Chapter 2  p3" "$PDFUTIL" outline "$TMP/ocr-outline.pdf"
[ "$("$PDFUTIL" text -p 1 "$TMP/ocr-outline.pdf" | grep -c PAGE-1-MARKER)" = "1" ] \
    || fail "ocr --searchable doubled the text of a page that already had some"

# ocr always rasterizes, so it also recognizes a real-text page's rendering.
expect_grep "PAGE-3-MARKER" "$PDFUTIL" ocr -p 3 "$FIX/text.pdf"

# A recognition language is accepted.
expect_ok "$PDFUTIL" ocr -p 1 --lang en-US "$FIX/image.pdf"

# --searchable requires -o; overwrite policy applies to the output.
expect_code 1 "$PDFUTIL" ocr --searchable "$FIX/image.pdf"
expect_fail "$PDFUTIL" ocr --searchable -o "$TMP/searchable.pdf" "$FIX/image.pdf"
expect_ok   "$PDFUTIL" ocr --searchable -o "$TMP/searchable.pdf" --force "$FIX/image.pdf"

# The recognition controls apply to --searchable as they do when printing, and
# an out-of-range -p is a usage error there too.
expect_ok "$PDFUTIL" ocr --searchable -p 1 --lang en-US --fast --dpi 200 -o "$TMP/x.pdf" --force "$FIX/image.pdf"
expect_grep "OCRTEST" "$PDFUTIL" text "$TMP/x.pdf"
expect_code 1 "$PDFUTIL" ocr --searchable -p 99 -o "$TMP/x.pdf" --force "$FIX/image.pdf"
expect_ok "$PDFUTIL" ocr -p 1 --lang en-US --fast --dpi 200 "$FIX/image.pdf"
# A missing -o is found before the input is opened, so it is exit 1 (usage)
# whatever the file turns out to be.
expect_code 1 "$PDFUTIL" ocr --searchable "$TMP/no-such-file.pdf"

expect_ok "$PDFUTIL" ocr --help
