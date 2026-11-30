;; A browser build's installable web-app manifest and the page's links to
;; it: `web-app-manifest` is the default manifest, and `with-web-app`
;; inserts into a page the manifest's link and the name of the program's
;; module, keeping the rest of the page byte for byte. The default identity
;; is the resolved start_url; an explicit id would resolve against the
;; origin, not this directory. A project's own public/manifest.webmanifest
;; replaces this default whole.
(define-library (snail shell project web-app)
  (export web-app-manifest with-web-app
          Page-Metadata
          Web-Manifest
          Module-Map
          insert-metadata)
  (import
   (snail core base)
   (snail shell json))
  (begin

    ;; ---- Manifest ----

    (define (web-app-manifest (name String)) (→ Json)
      (Json-Object
       (append (map (lambda (field)
                      (new Pair (first (● field first)) (second (Json-String (● field second)))))
                    (list (new Pair (first "name") (second name))
                          (new Pair (first "short_name") (second name))
                          (new Pair (first "start_url") (second "./"))
                          (new Pair (first "scope") (second "./"))
                          (new Pair (first "display") (second "standalone"))
                          (new Pair (first "background_color") (second "#24282f"))
                          (new Pair (first "theme_color") (second "#24282f"))))
               (list (new Pair (first "icons") (second (Json-Array (map icon (list 192 512)))))))))

    (define (icon (size I64)) (→ Json)
      (Json-Object
       (list (new Pair
               (first "src")
               (second (Json-String (string-append "./snail-icon-" (show size) ".png"))))
             (new Pair
               (first "sizes")
               (second (Json-String (string-append (show size) "x" (show size)))))
             (new Pair (first "type") (second (Json-String "image/png"))))))

    ;; ---- Page metadata ----

    ;; The only markup the packager adds: the web-app manifest's link and the
    ;; program module's name. Callers describe elements; this renderer owns
    ;; quoting and HTML encoding, so a path containing </script> cannot
    ;; terminate an element.
    (enum Page-Metadata
      (Web-Manifest ((url String)))
      (Module-Map ((url String))))

    (define (attribute-text (text String)) (→ String)
      (string-concatenate
       (map (lambda (char)
              (case char ((#\&) "&amp;") ((#\") "&quot;") ((#\<) "&lt;") ((#\return) "&#13;")
                    (else (make-string 1 char))))
            (string->list text))))

    (define (element-start (name String) (attributes (List (Pair String String)))) (→ String)
      (string-append "<" name
                     (string-concatenate
                      (map (lambda (attribute)
                             (string-append " " (● attribute first) "=\""
                                            (attribute-text (● attribute second)) "\""))
                           attributes))
                     ">"))

    (define (metadata-text (item Page-Metadata)) (→ String)
      (match item
        ((Web-Manifest url)
         (element-start "link" (list (new Pair (first "id") (second "snail-web-app"))
                                     (new Pair (first "rel") (second "manifest"))
                                     (new Pair (first "href") (second url)))))
        ((Module-Map url)
         (element-start "meta"
                        (list (new Pair (first "name") (second "snail-modules"))
                              (new Pair (first "content") (second url)))))))

    ;; Keep user HTML byte-for-byte around one parsed insertion boundary.
    ;; Existing head attributes stay on their element. Missing heads are
    ;; opened explicitly, and close where the original HTML closes them.
    ;; A doctype/preamble stays before the generated head.

    (define (insert-metadata (text String) (items (List Page-Metadata))) (→ String)
      (let* ((chars (string->utf32-array text))
             (head (head-boundary chars))
             (at (● head first))
             (added (string-concatenate (map metadata-text items))))
        (string-append (utf32-array->string (subarray chars 0 at))
                       (if (● head second) added (string-append "<head>" added))
                       (utf32-array->string (subarray chars at (array-length chars))))))

    ;; A page links its web-app manifest and names the program's module,
    ;; beside it, which the browser host loads the program from.

    (define (with-web-app (text String) (program String)) (→ String)
      (insert-metadata text (list (Web-Manifest "./manifest.webmanifest")
                                  (Module-Map (string-append "./" program)))))

    ;; ---- Document prefix ----

    ;; The page is scanned as its scalars, and an offset counts them. The
    ;; offset is after an existing <head>, or where one should be inserted.
    ;; The Bool proves which representation the offset describes.

    (define (head-boundary (text (Array Char))) (→ (Pair I64 Bool))
      (let* ((before (preamble-end text (doctype-end text)))
             (html (tag-after text before "html"))
             (at (preamble-end text (match html ((Some end) end) ((None) before)))))
        (match (tag-after text at "head")
          ((Some end) (new Pair (first end) (second #t)))
          ((None) (new Pair (first at) (second #f))))))

    ;; Tag and doctype names are ASCII, so only ASCII letters are lowered.

    (define (ascii-downcase (char Char)) (→ Char)
      (if (and (>= char #\A) (<= char #\Z)) (integer->char (+ (char->integer char) 32)) char))

    ;; Whether `wanted` is at `at`, its ASCII letters in either case.

    (define (text-at? (text (Array Char)) (at I64) (wanted String)) (→ Bool)
      (let ((chars (string->utf32-array wanted)))
        (and (<= (+ at (array-length chars)) (array-length text))
             (every? (lambda (i) (= (ascii-downcase (array-ref text (+ at i))) (array-ref chars i)))
                     (iota (array-length chars))))))

    (define (tag-after (text (Array Char)) (at I64) (name String)) (→ (Option I64))
      (let ((end (+ (+ at 1) (string-length name))))
        (if (and (< end (array-length text))
                 (text-at? text at (string-append "<" name))
                 (or (char-whitespace? (array-ref text end)) (char=? (array-ref text end) #\>)))
            (Some (declaration-end text end (None)))
            (None))))

    ;; A page may begin with a BOM, whitespace and comments before its
    ;; doctype. Keep that prefix before injected metadata, preserving standards
    ;; mode. A quoted public/system identifier may itself contain `>`.

    (define (doctype-end (text (Array Char))) (→ I64)
      (let ((start (preamble-end text 0)))
        (if (text-at? text start "<!doctype")
            (declaration-end text (+ start 9) (None))
            start)))

    (define (preamble-end (text (Array Char)) (at I64)) (→ I64)
      (cond ((>= at (array-length text)) at)
            ((or (char-whitespace? (array-ref text at))
                 (char=? (array-ref text at) (i32->char 65279)))
             (preamble-end text (+ at 1)))
            ((text-at? text at "<!--")
             (match (comment-end text (+ at 4))
               ((Some end) (preamble-end text end))
               ((None) at)))
            (else at)))

    (define (comment-end (text (Array Char)) (at I64)) (→ (Option I64))
      (cond ((> (+ at 3) (array-length text)) (None))
            ((text-at? text at "-->") (Some (+ at 3)))
            (else (comment-end text (+ at 1)))))

    (define (declaration-end (text (Array Char)) (at I64) (quote (Option Char))) (→ I64)
      (if (>= at (array-length text)) at
          (let ((char (array-ref text at)))
            (match quote
              ((Some delimiter)
               (declaration-end text (+ at 1) (if (char=? char delimiter) (None) quote)))
              ((None)
               (cond ((char=? char #\>) (+ at 1))
                     ((or (char=? char #\") (char=? char #\'))
                      (declaration-end text (+ at 1) (Some char)))
                     (else (declaration-end text (+ at 1) (None)))))))))))
