;; Helpers for `generate-library` recipes that turn the LPC packs into
;; libraries a program compiles in: image files become byte array literals,
;; and the packs' JSON palettes become color lists. A recipe runs when its
;; library is built and returns the library as syntax, so an image's bytes
;; reach the compiler as they are. A palette comes from bytes its recipe
;; includes; images are still read from paths relative to the repository's
;; root.
(define-library (lpc embed)
  (export
   embed-library
   ramps-library)
  (import
   (snail core base)
   (snail core io)
   (snail shell syntax))
  (begin

    ;; `(define (name (key String)) (→ result) (cond ...))`,
    ;; a function giving each entry's value for its string and `fallback`
    ;; for any other.
    (define (lookup-definitions (name String)
                                (result Syntax)
                                (entries (List (Pair String Syntax)))
                                (fallback Syntax))
      (→ (List Syntax))
      (list (form "define"
                  (list (form name (list (form "key" (list (Symbol-Syntax "String")))))
                        (form "→" (list result))
                        (form "cond"
                              (append (map lookup-clause entries)
                                      (list (form "else" (list fallback)))))))))

    ;; `((string=? key "K") VALUE)`.
    (define (lookup-clause (entry (Pair String Syntax))) (→ Syntax)
      (List-Syntax
       (list (form "string=?" (list (Symbol-Syntax "key") (String-Syntax (● entry first))))
             (● entry second))))

    ;; ---- Images ----

    ;; The library `name` exporting `art`, which gives the image at each path
    ;; of `paths` as a Source keyed from `first-key` on, and None for any
    ;; other path. The paths' files are read now, as bytes.
    (define (embed-library (fs Fs) (name (List String)) (first-key I32) (paths (List String)))
      (→ Syntax)
      (library-syntax name
                      (list "art")
                      (list (list "snail" "core" "base") (list "snail" "shell" "graphics" "atlas"))
                      (append
                       (lookup-definitions "art" (form "Option" (list (Symbol-Syntax "Source")))
                                           (map-indexed
                                            (lambda (index path) (art-entry first-key index path))
                                            paths)
                                           (form "None" (Nil)))
                       (concatenate
                        (map-indexed (lambda (index path) (image-definitions fs index path))
                                     paths)))))

    ;; Path P gives `(Some (new Source (key KEY) (bytes image-I)))`.
    (define (art-entry (first-key I32) (index I64) (path String)) (→ (Pair String Syntax))
      (new Pair (first path)
           (second (form "Some"
                         (list (form "new"
                                     (list (Symbol-Syntax "Source")
                                           (form "key"
                                                 (list (Integer-Syntax (+ (i32->i64 first-key)
                                                                          index))))
                                           (form "bytes" (list (image-name index))))))))))

    (define (image-name (index I64)) (→ Syntax)
      (Symbol-Syntax (string-append "image-" (show index))))

    ;; An image is a thunk of its bytes, so they are copied out of their
    ;; data segment only when the host asks for them.
    (define (image-definitions (fs Fs) (index I64) (path String)) (→ (List Syntax))
      (list (form "define"
                  (list (List-Syntax (list (image-name index)))
                        (form "→" (list (Symbol-Syntax "Bytes")))
                        (Bytes-Syntax (read-bytes fs path))))))

    ;; ---- Palettes ----

    ;; The library `name` exporting `ramp`, which gives the colors, as
    ;; 0xRRGGBB, of each ramp in `json`, a palette file's bytes: an object
    ;; whose keys name lists of "#rrggbbaa" strings, as the LPC packs keep
    ;; their palettes. A missing ramp is empty.
    (define (ramps-library (name (List String)) (json Bytes)) (→ Syntax)
      (library-syntax name (list "ramp") (list (list "snail" "core" "base"))
                      (lookup-definitions "ramp"
                                          (form "List" (list (Symbol-Syntax "I32")))
                                          (map ramp-entry (json-ramps (palette-text json)))
                                          (form "Nil" (Nil)))))

    (define (palette-text (json Bytes)) (→ String)
      (match (utf8->string json)
        ((Ok text) text)
        ((Err _) (panic "the palette file is not UTF-8"))))

    ;; Ramp K gives `(list C ...)`.
    (define (ramp-entry (ramp (Pair String (List I32)))) (→ (Pair String Syntax))
      (new Pair (first (● ramp first))
           (second (form "list"
                         (map (lambda (color) (Integer-Syntax (i32->i64 color)))
                              (● ramp second))))))

    ;; The quoted strings of the file in order: each key is followed by its
    ;; colors, so a string that is not a color starts the next ramp.
    (define (json-ramps (text String)) (→ (List (Pair String (List I32))))
      (reverse
       (fold-left (lambda (ramps word)
                    (match (color-value word)
                      ((Some color) (match ramps
                                      ((Cons (Pair key colors) rest)
                                       (Cons
                                        (new Pair (first key) (second (append colors (list color))))
                                        rest))
                                      ((Nil) ramps)))
                      ((None) (Cons (new Pair (first word) (second (Nil))) ramps))))
                  (Nil)
                  (quoted-strings text))))

    (define (quoted-strings (text String)) (→ (List String))
      (match (string-index text #\")
        ((None) (Nil))
        ((Some open)
         (let ((rest (substring text (+ open 1) (string-length text))))
           (match (string-index rest #\")
             ((None) (Nil))
             ((Some close)
              (Cons (substring rest 0 close)
                    (quoted-strings (substring rest (+ close 1) (string-length rest))))))))))

    ;; "#rrggbb" or "#rrggbbaa", as 0xRRGGBB.
    (define (color-value (word String)) (→ (Option I32))
      (if (and (or (= (string-length word) 7) (= (string-length word) 9))
               (string-prefix? "#" word))
          (fold-left (lambda (value index)
                       (match value
                         ((Some sum) (match (hex-digit (array-ref (string->utf32-array word) index))
                                       ((Some digit) (Some (+ (* sum 16) digit)))
                                       ((None) (None))))
                         ((None) (None))))
                     (Some 0)
                     (list 1 2 3 4 5 6))
          (None)))

    (define (hex-digit (c Char)) (→ (Option I32))
      (let ((code (char->i32 c)))
        (cond ((and (<= 48 code) (<= code 57)) (Some (- code 48)))
              ((and (<= 97 code) (<= code 102)) (Some (- code 87)))
              ((and (<= 65 code) (<= code 70)) (Some (- code 55)))
              (else (None)))))

    ))
