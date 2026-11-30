;; Unicode properties, case mapping and grapheme clusters from (snail
;; shell text)'s tables: simple mappings, flags, digits in other scripts,
;; full folds that expand one scalar into several, and clusters of several
;; scalars.
(import
 (snail core base)
 (snail core io)
 (snail shell text))

(define (yes (flag Bool)) (→ String)
  (if flag "#t" "#f"))

(define (digit (char Char)) (→ String) (! IO)
  (match (char-digit-value char)
    ((Some value) (repr value))
    ((None) "none")))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (list->string (map char-upcase (string->list "λßᾳa")))))
                (_ (write-line out (list->string (map char-downcase (string->list "İΛA")))))
                ;; U+017F, the long s, is written by number: the editors' grammar does not
                ;; yet read it in a string (#781).
                (_ (write-line out
                               (list->string
                                (map char-foldcase (list #\ς (integer->char 383) #\İ #\ᾼ)))))
                (_ (write-line out (string-join (map yes (list (char-lower-case? #\λ)
                                                               (char-lower-case? #\Λ)
                                                               (char-lower-case? #\😀)
                                                               (char-upper-case? #\Λ)
                                                               (char-unicode-alphabetic? #\λ)
                                                               (char-unicode-alphabetic? #\3)
                                                               (char-unicode-whitespace?
                                                                (integer->char 12288))
                                                               (char-unicode-whitespace? #\x)
                                                               (char-unicode-numeric? #\٣)))
                                                " ")))
                (_ (write-line out (string-join (map digit (string->list "٣9Ⅷ²x")) " ")))
                (_ (write-line out (string-foldcase "StraßeΣςİ")))
                (_ (write-line out
                               (string-join
                                (map (lambda (char)
                                       (repr
                                        (array-length (string->utf32-array
                                                       (string-foldcase (make-string 1 char))))))
                                     (string->list "ßΐİﬃᎠ"))
                                " ")))
                (_ (write-line out
                               (repr (string-length
                                      (string-foldcase (make-string 1 (integer->char 0)))))))
                ;; Grapheme clusters as Intl.Segmenter finds them: e with a combining
                ;; acute, a flag, a family joined by zero-width joiners, and a letter.
                (_ (let ((clusters (array->list (string->grapheme-cluster-array
                                                 (string-append "e"
                                                                (string (integer->char 769))
                                                                "🇫🇷👨"
                                                                (string (integer->char 8205)) "👩"
                                                                (string (integer->char 8205))
                                                                "👧x")))))
                     (result-let* ((_ (write-line out (string-join clusters "|"))))
                       (write-line out
                                   (string-join
                                    (map (lambda (cluster) (repr (string-length cluster))) clusters)
                                    " "))))))
    (write-line out (repr (array-length (string->grapheme-cluster-array ""))))))
