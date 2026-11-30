;; JSON values, their compact text, written as JavaScript's
;; `JSON.stringify` writes the same value, and that text read back: a
;; language server message, a manifest or a glTF scene.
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
   json->string
   string->json
   string->json-values
   json-member)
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

    ;; ---- Writing strings ----

    (define (hex4 (code I32)) (→ String)
      (string-generate 4
                       (lambda (index)
                         (hex-digit (i32->i64 (i32-and (i32-shift-right/logical
                                                        code
                                                        (i64->i32 (* 4 (- 3 index))))
                                                       15))))))

    (define (hex-digit (value I64)) (→ Char)
      (integer->char (if (< value 10) (+ value 48) (+ value 87))))

    ;; `JSON.stringify`'s escapes: the quote and the backslash, the five
    ;; controls with short forms, and every other control as \u and four
    ;; lowercase hex digits. A String is UTF-8, which encodes no surrogate,
    ;; so every escape is of an ASCII byte. Everything else, DEL, U+2028
    ;; and U+2029 among it, is written as it is.

    (define (escape (byte U8)) (→ (Option String))
      (let ((code (u8->i32 byte)))
        (cond ((= code 34) (Some "\\\""))
              ((= code 92) (Some "\\\\"))
              ((= code 8) (Some "\\b"))
              ((= code 9) (Some "\\t"))
              ((= code 10) (Some "\\n"))
              ((= code 12) (Some "\\f"))
              ((= code 13) (Some "\\r"))
              ((< code 32) (Some (string-append "\\u" (hex4 code))))
              (else (None)))))

    ;; Each run of bytes between escapes is copied as one substring, so a
    ;; long text with few escapes, a file's contents, is a few pieces. An
    ;; escaped byte is ASCII, so the runs begin and end on scalars.

    (define (string-pieces (text String) (pieces (List String))) (→ (List String))
      (let ((bytes (string->utf8 text)))
        (let loop ((start 0) (index 0) (pieces (Cons "\"" pieces)))
          (if (= index (array-length bytes))
              (Cons "\"" (Cons (substring text start index) pieces))
              (match (escape (array-ref bytes index))
                ((None) (loop start (+ index 1) pieces))
                ((Some escaped)
                 (loop (+ index 1)
                       (+ index 1)
                       (Cons escaped (Cons (substring text start index) pieces)))))))))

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

    ;; ---- Reading ----

    ;; A text's value, or None unless the text is one value with only
    ;; whitespace around it. An integer that fits an I64 reads as one, as
    ;; the writer's are; a number with a fraction or an exponent reads as
    ;; the F64 its digits scaled by a power of ten give. An escape gives the scalar it names, a surrogate
    ;; pair one scalar and a lone surrogate U+FFFD, as a String has it,
    ;; so what the writer wrote reads back as it was. Each reader takes the
    ;; text and the index where its value starts, and gives the value with
    ;; the index after it.

    (define (string->json (text String)) (→ (Option Json))
      (let ((chars (string->utf32-array text)))
        (match (read-value chars (skip-space chars 0))
          ((Some (Pair value end))
           (if (= (skip-space chars end) (array-length chars)) (Some value) (None)))
          ((None) (None)))))

    ;; A stream may put consecutive values on one line or across several.
    (define (string->json-values (text String)) (→ (Option (List Json)))
      (let ((chars (string->utf32-array text)))
        (let loop ((i (skip-space chars 0)) (values (Nil)))
          (if (= i (array-length chars)) (Some (reverse values))
              (match (read-value chars i)
                ((Some (Pair value end)) (loop (skip-space chars end) (Cons value values)))
                ((None) (None)))))))

    ;; The value of an object's first member named `name`.

    (define (json-member (value Json) (name String)) (→ (Option Json))
      (match value
        ((Json-Object members) (assoc-ref members name))
        (_ (None))))

    ;; ---- Reading values ----

    (define (skip-space (chars (Array Char)) (index I64)) (→ I64)
      (if (and (< index (array-length chars))
               (member? (array-ref chars index) (list #\space #\tab #\newline (integer->char 13))))
          (skip-space chars (+ index 1))
          index))

    (define (at? (chars (Array Char)) (index I64) (char Char)) (→ Bool)
      (and (< index (array-length chars)) (= (array-ref chars index) char)))

    (define (read-value (chars (Array Char)) (index I64)) (→ (Option (Pair Json I64)))
      (cond ((at? chars index #\{) (read-members chars (skip-space chars (+ index 1)) (Nil)))
            ((at? chars index #\[) (read-items chars (skip-space chars (+ index 1)) (Nil)))
            ((at? chars index #\") (read-string-value chars (+ index 1)))
            ((at? chars index #\t) (read-word chars index "true" (Json-Bool #t)))
            ((at? chars index #\f) (read-word chars index "false" (Json-Bool #f)))
            ((at? chars index #\n) (read-word chars index "null" (Json-Null)))
            (else (read-number chars index))))

    (define (read-word (chars (Array Char)) (index I64) (word String) (value Json))
      (→ (Option (Pair Json I64)))
      (let ((end (+ index (string-length word))))
        (if (and (<= end (array-length chars))
                 (= (utf32-array->string (subarray chars index end)) word))
            (Some (Pair value end))
            (None))))

    ;; An optional minus and digits, then a fraction or an exponent or
    ;; neither.

    (define (read-number (chars (Array Char)) (index I64)) (→ (Option (Pair Json I64)))
      (let ((end (digits-end chars (if (at? chars index #\-) (+ index 1) index))))
        (if (any? (lambda (char) (at? chars end char)) (list #\. #\e #\E))
            (read-float chars index)
            (match (string->i64 (utf32-array->string (subarray chars index end)))
              ((Some number) (Some (Pair (Json-Integer number) end)))
              ((None) (None))))))

    ;; The digits as one integer, with the fraction's length and the
    ;; exponent giving the power of ten it is scaled by. Digits past the
    ;; eighteenth only scale it, so the integer cannot overflow.

    (define (read-float (chars (Array Char)) (index I64)) (→ (Option (Pair Json I64)))
      (let* ((negative (at? chars index #\-))
             (whole (decimal chars (if negative (+ index 1) index) 0 0 #f))
             (fraction (if (at? chars (● whole end) #\.)
                           (decimal chars (+ (● whole end) 1) (● whole digits) (● whole scale) #t)
                           whole))
             (exponent (read-exponent chars (● fraction end))))
        (match exponent
          ((Some (Pair power end))
           (let ((magnitude (scaled (i64->f64 (● fraction digits)) (+ (● fraction scale) power))))
             (Some (Pair (Json-Number (if negative (- 0.0 magnitude) magnitude)) end))))
          ((None) (None)))))

    (record Decimal
      ((digits I64)
       (scale I64)
       (end I64)))

    ;; Digits from `index` added to `digits`; each after the point lowers
    ;; the scale, and each beyond what an I64 holds raises it.
    (define (decimal (chars (Array Char)) (index I64) (digits I64) (scale I64) (after-point Bool))
      (→ Decimal)
      (if (and (< index (array-length chars)) (char-numeric? (array-ref chars index)))
          (let ((digit (- (char->integer (array-ref chars index)) 48)))
            (if (< digits 100000000000000000)
                (decimal chars
                         (+ index 1)
                         (+ (* digits 10) digit)
                         (if after-point (- scale 1) scale)
                         after-point)
                (decimal chars (+ index 1) digits (if after-point scale (+ scale 1)) after-point)))
          (new Decimal (digits digits) (scale scale) (end index))))

    ;; `e` or `E`, an optional sign and digits, or nothing.
    (define (read-exponent (chars (Array Char)) (index I64)) (→ (Option (Pair I64 I64)))
      (if (any? (lambda (char) (at? chars index char)) (list #\e #\E))
          (let* ((sign (if (at? chars (+ index 1) #\-) -1 1))
                 (start (if (any? (lambda (char) (at? chars (+ index 1) char)) (list #\- #\+))
                            (+ index 2)
                            (+ index 1)))
                 (end (digits-end chars start)))
            (match (string->i64 (utf32-array->string (subarray chars start end)))
              ((Some power) (Some (Pair (* sign power) end)))
              ((None) (None))))
          (Some (Pair 0 index))))

    ;; `value` times ten to `power`. Powers of ten up to 10^22 are exact
    ;; doubles, so a number of up to 15 digits and such a power is one
    ;; rounding from exact; larger powers are applied 22 at a time.
    (define (scaled (value F64) (power I64)) (→ F64)
      (cond ((> power 22) (scaled (* value 1e22) (- power 22)))
            ((< power -22) (scaled (/ value 1e22) (+ power 22)))
            ((>= power 0) (* value (ten-to power)))
            (else (/ value (ten-to (- 0 power))))))

    (define (ten-to (power I64)) (→ F64)
      (if (= power 0) 1.0 (* 10.0 (ten-to (- power 1)))))

    (define (digits-end (chars (Array Char)) (index I64)) (→ I64)
      (if (and (< index (array-length chars)) (char-numeric? (array-ref chars index)))
          (digits-end chars (+ index 1))
          index))

    ;; An array's items after its `[`; `items` holds those read so far,
    ;; newest first.

    (define (read-items (chars (Array Char)) (index I64) (items (List Json)))
      (→ (Option (Pair Json I64)))
      (if (and (null? items) (at? chars index #\]))
          (Some (Pair (Json-Array (Nil)) (+ index 1)))
          (match (read-value chars index)
            ((Some (Pair item end))
             (let ((next (skip-space chars end)) (items (Cons item items)))
               (cond ((at? chars next #\,) (read-items chars (skip-space chars (+ next 1)) items))
                     ((at? chars next #\])
                      (Some (Pair (Json-Array (reverse items)) (+ next 1))))
                     (else (None)))))
            ((None) (None)))))

    ;; An object's members after its `{`, as an array's items.

    (define (read-members (chars (Array Char)) (index I64) (members (List (Pair String Json))))
      (→ (Option (Pair Json I64)))
      (if (and (null? members) (at? chars index #\}))
          (Some (Pair (Json-Object (Nil)) (+ index 1)))
          (match (read-member chars index)
            ((Some (Pair member end))
             (let ((next (skip-space chars end)) (members (Cons member members)))
               (cond
                ((at? chars next #\,) (read-members chars (skip-space chars (+ next 1)) members))
                ((at? chars next #\})
                 (Some (Pair (Json-Object (reverse members)) (+ next 1))))
                (else (None)))))
            ((None) (None)))))

    ;; A member's name, a colon and its value.

    (define (read-member (chars (Array Char)) (index I64))
      (→ (Option (Pair (Pair String Json) I64)))
      (match (if (at? chars index #\") (read-string chars (+ index 1) (Nil)) (None))
        ((Some (Pair name end))
         (let ((colon (skip-space chars end)))
           (match (if (at? chars colon #\:)
                      (read-value chars (skip-space chars (+ colon 1)))
                      (None))
             ((Some (Pair value after))
              (Some (Pair (Pair name value) after)))
             ((None) (None)))))
        ((None) (None))))

    ;; ---- Reading strings ----

    (define (read-string-value (chars (Array Char)) (index I64)) (→ (Option (Pair Json I64)))
      (match (read-string chars index (Nil))
        ((Some (Pair text end)) (Some (Pair (Json-String text) end)))
        ((None) (None))))

    ;; A string's text after its opening quote, and the index after its
    ;; closing one; `text` holds the characters read so far, newest first.
    ;; A control character must be escaped.

    (define (read-string (chars (Array Char)) (index I64) (text (List Char)))
      (→ (Option (Pair String I64)))
      (cond ((at? chars index #\")
             (Some (Pair (list->string (reverse text)) (+ index 1))))
            ((at? chars index #\\)
             (match (read-escape chars (+ index 1))
               ((Some (Pair char next)) (read-string chars next (Cons char text)))
               ((None) (None))))
            ((and (< index (array-length chars)) (>= (char->i32 (array-ref chars index)) 32))
             (read-string chars (+ index 1) (Cons (array-ref chars index) text)))
            (else (None))))

    (define short-escapes (→ (List (Pair Char Char)))
      (list (Pair #\" #\")
            (Pair #\\ #\\)
            (Pair #\/ #\/)
            (Pair #\b (integer->char 8))
            (Pair #\f (integer->char 12))
            (Pair #\n #\newline)
            (Pair #\r (integer->char 13))
            (Pair #\t #\tab)))

    ;; The character an escape names, after its backslash.

    (define (read-escape (chars (Array Char)) (index I64)) (→ (Option (Pair Char I64)))
      (if (at? chars index #\u)
          (read-unicode chars (+ index 1))
          (match (if (< index (array-length chars))
                     (assoc-ref short-escapes (array-ref chars index))
                     (None))
            ((Some char) (Some (Pair char (+ index 1))))
            ((None) (None)))))

    ;; Four hex digits after `\u`; a high surrogate that an escaped low one
    ;; follows makes one scalar with it.

    (define (read-unicode (chars (Array Char)) (index I64)) (→ (Option (Pair Char I64)))
      (match (hex-value chars index)
        ((Some code)
         (match (low-surrogate chars (+ index 4) code)
           ((Some low)
            (Some
             (Pair (i32->char (+ (+ 65536 (* (- code 55296) 1024)) (- low 56320))) (+ index 10))))
           ((None) (Some (Pair (i32->char code) (+ index 4))))))
        ((None) (None))))

    ;; The low surrogate escaped at `index`, when `high` is a high one.

    (define (low-surrogate (chars (Array Char)) (index I64) (high I32)) (→ (Option I32))
      (match (if (and (>= high 55296)
                      (<= high 56319)
                      (at? chars index #\\)
                      (at? chars (+ index 1) #\u))
                 (hex-value chars (+ index 2))
                 (None))
        ((Some low) (if (and (>= low 56320) (<= low 57343)) (Some low) (None)))
        ((None) (None))))

    (define (hex-value (chars (Array Char)) (index I64)) (→ (Option I32))
      (fold-left (lambda (value offset)
                   (match (Pair value (if (< (+ index offset) (array-length chars))
                                          (digit-of-hex (array-ref chars (+ index offset)))
                                          (None)))
                     ((Pair (Some total) (Some digit)) (Some (+ (* total 16) digit)))
                     (_ (None))))
                 (ann (Some 0) (Option I32)) (iota 4)))

    ;; Lowercase digits come first, uppercase sixteen places later.

    (define (digit-of-hex (char Char)) (→ (Option I32))
      (match (string-index "0123456789abcdef0123456789ABCDEF" char)
        ((Some position) (Some (i64->i32 (remainder position 16))))
        ((None) (None))))

    ))
