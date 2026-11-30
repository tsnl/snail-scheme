;; JSON values and their compact text, written as JavaScript's
;; `JSON.stringify` writes the same value. This is a writer only: a program
;; that emits JSON builds a `Json` and writes it.
(define-library (snail shell json)
  (export
   Json
   Json-Null
   Json-Bool
   Json-Integer
   Json-Number
   Json-String
   Json-Array
   Json-Object
   json->string)
  (import
   (snail core base))
  (begin

    ;; ---- Values ----

    ;; Numbers are integers, which ids, sizes, counts and exit codes are,
    ;; or finite floats, such as a color's channels, written as
    ;; `f64->string` writes them, which JSON reads as the same double. An object is its members in order, so
    ;; its text is the same on every run; a name given twice is written
    ;; twice. JavaScript reads an integer beyond 2^53 to the nearest double,
    ;; so one that must survive exactly goes as a string. A JavaScript
    ;; object puts names such as "0" and "42" first, in numeric order, so
    ;; an object keyed by numbers is written as an array of records.
    (enum Json
      (Json-Null)
      (Json-Bool ((value Bool)))
      (Json-Integer ((value I64)))
      (Json-Number ((value F64)))
      (Json-String ((value String)))
      (Json-Array ((items (List Json))))
      (Json-Object ((members (List (Pair String Json))))))

    ;; ---- Strings ----

    (define (hex4 (code I32)) (→ String)
      (string-generate 4
                       (lambda (index)
                         (string-ref "0123456789abcdef"
                                     (i32->i64 (i32-and (i32-shift-right/logical code
                                                                                 (i64->i32 (* 4
                                                                                              (- 3
                                                                                                 index))))
                                                        15))))))

    ;; `JSON.stringify`'s escapes: the quote and the backslash, the five
    ;; controls with short forms, and every other control as \u and four
    ;; lowercase hex digits. A surrogate escapes the same way: a `snail-scheme`
    ;; String holds scalars, so a surrogate Char, which only `i32->char`
    ;; makes, is always alone, and JavaScript escapes a lone surrogate.
    ;; Everything else, DEL, U+2028 and U+2029 among it, is written as it is.

    (define (escape (char Char)) (→ (Option String))
      (let ((code (char->i32 char)))
        (cond ((= code 34) (Some "\\\""))
              ((= code 92) (Some "\\\\"))
              ((= code 8) (Some "\\b"))
              ((= code 9) (Some "\\t"))
              ((= code 10) (Some "\\n"))
              ((= code 12) (Some "\\f"))
              ((= code 13) (Some "\\r"))
              ((or (< code 32) (and (>= code 55296) (<= code 57343)))
               (Some (string-append "\\u" (hex4 code))))
              (else (None)))))

    ;; Each run of characters between escapes is copied as one substring,
    ;; so a long text with few escapes, a file's contents, is a few pieces.

    (define (string-pieces (text String) (pieces (List String))) (→ (List String))
      (let loop ((start 0) (index 0) (pieces (Cons "\"" pieces)))
        (if (= index (string-length text))
            (Cons "\"" (Cons (substring text start index) pieces))
            (match (escape (string-ref text index))
              ((None) (loop start (+ index 1) pieces))
              ((Some escaped)
               (loop (+ index 1)
                     (+ index 1)
                     (Cons escaped (Cons (substring text start index) pieces))))))))

    ;; ---- Writing ----

    ;; The pieces of a value's text, prepended in reverse to `pieces`, so
    ;; that writing is one pass and one final concatenation.

    (define (value-pieces (value Json) (pieces (List String))) (→ (List String))
      (match value
        ((Json-Null) (Cons "null" pieces))
        ((Json-Bool flag) (Cons (if flag "true" "false") pieces))
        ((Json-Integer number) (Cons (i64->string number) pieces))
        ((Json-Number number) (Cons (number-text number) pieces))
        ((Json-String text) (string-pieces text pieces))
        ((Json-Array items) (Cons "]" (separated value-pieces items (Cons "[" pieces))))
        ((Json-Object members) (Cons "}" (separated member-pieces members (Cons "{" pieces))))))

    ;; JSON has no NaN or infinity.

    (define (number-text (number F64)) (→ String)
      (if (and (= number number) (< (abs number) 1.7976931348623157e308))
          (f64->string number)
          (panic (string-append "JSON has no number " (f64->string number)))))

    (define (member-pieces (member (Pair String Json)) (pieces (List String))) (→ (List String))
      (value-pieces (● member second) (Cons ":" (string-pieces (● member first) pieces))))

    ;; Items with a comma between each two, and no spaces anywhere.

    (define (separated (write (Fn T (List String) → (List String)))
                       (items (List T))
                       (pieces (List String)))
      (→ (List String))
      (∀ (T))
      (match items
        ((Nil) pieces)
        ((Cons first rest)
         (fold-left (lambda (pieces item) (write item (Cons "," pieces)))
                    (write first pieces)
                    rest))))

    (define (json->string (value Json)) (→ String)
      (string-concatenate (reverse (value-pieces value (Nil)))))

    ))
