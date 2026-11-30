;; Unicode character properties, case mapping and grapheme clusters, as ICU4X computes them in
;; the runtime (crates/snail-scheme-support/src/text.rs). A program that
;; imports this library is linked with the runtime's `unicode` feature
;; ((snail shell project build), "Programs").
(define-library (snail shell text)
  (export
   char-upcase
   char-downcase
   char-foldcase
   char-unicode-alphabetic?
   char-unicode-numeric?
   char-unicode-whitespace?
   char-lower-case?
   char-upper-case?
   char-digit-value
   string-upcase
   string-downcase
   string-foldcase
   string->grapheme-cluster-array)
  (import
   (snail core base))
  (begin

    ;; ---- The runtime's services ----

    (extern char-upcase "snail.core.support" "snail:text/simple-upper" (Fn Char → Char ! IO))
    (extern char-downcase "snail.core.support" "snail:text/simple-lower" (Fn Char → Char ! IO))
    (extern char-foldcase "snail.core.support" "snail:text/simple-fold" (Fn Char → Char ! IO))
    (extern properties "snail.core.support" "snail:text/properties" (Fn Char → I32 ! IO))
    (extern digit-value "snail.core.support" "snail:text/digit-value" (Fn Char → I32 ! IO))
    (extern upcase "snail.core.support" "snail:text/upcase" (Fn String → I32 ! IO))
    (extern downcase "snail.core.support" "snail:text/downcase" (Fn String → I32 ! IO))
    (extern foldcase "snail.core.support" "snail:text/foldcase" (Fn String → I32 ! IO))
    (extern reply-byte "snail.core.support" "snail:io/reply-byte" (Fn I32 → U8 ! IO))
    (extern grapheme-clusters
            "snail.core.support"
            "snail:text/grapheme-clusters"
            (Fn String → I32 ! IO))
    (extern grapheme-end "snail.core.support" "snail:text/grapheme-end" (Fn I32 → I32 ! IO))

    ;; ---- Properties ----

    ;; The binary properties are bits of one answer: 1 Alphabetic,
    ;; 2 White_Space, 4 Lowercase and 8 Uppercase.

    (define (property? (char Char) (bit I32)) (→ Bool) (! IO)
      (not (= (i32-and (properties char) bit) 0)))

    (define (char-unicode-alphabetic? (char Char)) (→ Bool) (! IO)
      (property? char 1))

    (define (char-unicode-whitespace? (char Char)) (→ Bool) (! IO)
      (property? char 2))

    (define (char-lower-case? (char Char)) (→ Bool) (! IO)
      (property? char 4))

    (define (char-upper-case? (char Char)) (→ Bool) (! IO)
      (property? char 8))

    ;; A decimal digit's value in any script, or nothing for anything else.

    (define (char-digit-value (char Char)) (→ (Option I64)) (! IO)
      (let ((value (digit-value char)))
        (if (< value 0) (None) (Some (i32->i64 value)))))

    (define (char-unicode-numeric? (char Char)) (→ Bool) (! IO)
      (match (char-digit-value char)
        ((Some _) #t)
        ((None) #f)))

    ;; ---- Strings ----

    ;; Full case mapping, which may expand one scalar into several, as "ß"
    ;; into "SS"; folded strings compare equal ignoring case. The runtime
    ;; answers a mapping's length and holds its UTF-8 until the next.

    (define (string-upcase (text String)) (→ String) (! IO)
      (reply (upcase text)))

    (define (string-downcase (text String)) (→ String) (! IO)
      (reply (downcase text)))

    (define (string-foldcase (text String)) (→ String) (! IO)
      (reply (foldcase text)))

    ;; ---- Grapheme clusters ----

    ;; The text's extended grapheme clusters, what a reader takes for its
    ;; characters: a letter with its combining marks, a flag, an emoji
    ;; sequence. The runtime answers where each ends, and they hold their
    ;; text's bytes between.

    (define (string->grapheme-cluster-array (text String)) (→ (Array String)) (! IO)
      (let ((count (grapheme-clusters text)))
        (let loop ((index 0) (start 0) (clusters (Nil)))
          (if (= index count)
              (list->array (reverse clusters))
              (let ((end (i32->i64 (grapheme-end index))))
                (loop (+ index 1) end (Cons (substring text start end) clusters)))))))

    (define (reply (count I32)) (→ String) (! IO)
      (match (utf8->string (array-generate (i32->i64 count)
                                           (lambda (index) (reply-byte (i64->i32 index)))))
        ((Ok text) text)
        ((Err _) (panic "the runtime's text is not UTF-8"))))

    ))
