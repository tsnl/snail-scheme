;; The compiler's standard-library boundary on Chez. Records use the same
;; mutable reference semantics as compiled code; host pairs represent Lists.
(library (snail core base)
  (export
   ● test-base
   define lambda if begin let let* cond case when unless and or
   define-syntax syntax-rules quote else => _ ...
   type ann record new enum match
   effect handle
   +
   -
   *
   /
   sqrt
   floor
   ceiling
   truncate
   round
   quotient
   remainder
   modulo
   (rename (equal-values? =)
           (before? <)
           (before-or-equal? <=)
           (after? >)
           (after-or-equal? >=))
   negate
   abs
   min
   max
   not
   unit panic
   i64-and i64-or i64-xor i64-shift-left i64-shift-right/logical
   i64->string string->i64 u8->i32 i32->u8 i32->i64 i64->i32 digit-value
   Option Some None Result Ok Err Never absurd Pair
   Cons Nil list null? length reverse append map map-indexed for-each filter fold-left fold-right
   list-ref
   list-tail
   any?
   every?
   find
   member?
   iota
   concatenate
   delete-duplicates
   take
   list-drop
   list-sort
   last
   list-index
   assoc-ref
   zip
   char->integer
   integer->char
   i32->char
   char-whitespace?
   char-numeric?
   char-alphabetic?
   string string-length string-append substring make-string
   string->list list->string string-join string-concatenate string-generate string-index
   string-index-right string-prefix? string-suffix?
   string->utf8 utf8->string Utf8-Error string->utf32-array utf32-array->string
   array-length
   array-ref
   make-array
   array-generate
   array-set
   array-append
   array-concatenate
   subarray
   array-map array-for-each array-fold array->list list->array
   array array-set! array-copy array-copy! array-replace-range
   make-ref ref-get ref-set!
   make-mut-array mut-array-length mut-array-ref mut-array-set! mut-array-copy!
   array->mut-array mut-array->array
   set!
   )
  (import
   (rename (except (chezscheme) define lambda set! case map fold-left fold-right find
                   char-whitespace? char-numeric? char-alphabetic?
                   string->utf8 utf8->string)
           (string-length string-scalar-count)
           (substring scalar-substring))
   (rename (only (chezscheme) map) (map chez-map))
   (rename (only (chezscheme) string->utf8 utf8->string)
           (string->utf8 chez-string->utf8)
           (utf8->string chez-utf8->string))
   (snail stage0 forms))


  ;; ---- Forms ----

  ;; `snail-scheme`'s `case` compares keys with `=`, which on strings is `string=?`.
  (define-syntax case
    (syntax-rules (else)
      ((_ key clause ...) (let ((value key)) (case-clauses value clause ...)))))

  (define-syntax case-clauses
    (syntax-rules (else)
      ((_ value (else body ...)) (begin body ...))
      ((_ value ((datum ...) body ...) clause ...)
       (if (member value (list datum ...)) (begin body ...) (case-clauses value clause ...)))))

  ;; ---- Comparisons ----

  ;; `=` and the orderings are class methods in `snail-scheme`, of numbers,
  ;; text and characters alike. Here each is one procedure that asks which
  ;; it was given; this library's own code keeps Chez's.
  (define (equal-values? a b)
    (cond ((number? a) (= a b)) ((string? a) (string=? a b)) ((char? a) (char=? a b))
          (else (equal? a b))))

  (define (before? a b)
    (cond ((number? a) (< a b)) ((string? a) (string<? a b)) (else (char<? a b))))

  (define (before-or-equal? a b)
    (cond ((number? a) (<= a b)) ((string? a) (string<=? a b)) (else (char<=? a b))))

  (define (after? a b) (before? b a))

  (define (after-or-equal? a b) (before-or-equal? b a))

  ;; ---- Values ----

  (define (unit) (if #f #f))

  (define (panic message) (error #f message))


  (define (negate n) (- 0 n))

  (define (i64-and a b) (bitwise-and a b))
  (define (i64-or a b) (bitwise-ior a b))
  (define (i64-xor a b) (bitwise-xor a b))
  (define (i64-shift-left a n) (bitwise-arithmetic-shift a n))
  (define (i64-shift-right/logical a n) (bitwise-arithmetic-shift a (- 0 n)))

  (define (i64->string n) (number->string n))

  ;; Chez's integers are unbounded, so conversions between widths only
  ;; wrap where `snail-scheme`'s would: into a byte, or into 32 bits.
  (define (u8->i32 n) n)
  (define (i32->u8 n) (modulo n 256))
  (define (i32->char n) (integer->char n))
  (define (i32->i64 n) n)
  (define (i64->i32 n)
    (let ((low (modulo n 4294967296))) (if (>= low 2147483648) (- low 4294967296) low)))

  ;; The reader shares the compiled library's ASCII character classes.
  (define (char-whitespace? char) (if (memv char '(#\space #\tab #\newline #\return)) #t #f))
  (define (char-numeric? char) (and (char<=? #\0 char) (char<=? char #\9)))
  (define (char-alphabetic? char)
    (or (and (char<=? #\a char) (char<=? char #\z))
        (and (char<=? #\A char) (char<=? char #\Z))))

  ;; None unless every character belongs to a signed, 64-bit decimal integer.
  ;; Bound the magnitude as it grows: Chez must not accept bignums or its
  ;; wider Scheme number grammar at the compiler's input boundary.
  (define (string->i64 text)
    (if (= (string-scalar-count text) 0) (None)
        (let* ((first (string-ref text 0)) (negative? (char=? first #\-))
               (start (if (or negative? (char=? first #\+)) 1 0)))
          (decimal-i64 text start negative?))))

  (define (decimal-i64 text start negative?)
    (let ((limit (if negative? 9223372036854775808 9223372036854775807)))
      (let loop ((index start) (value 0))
        (if (= index (string-scalar-count text))
            (if (= index start) (None) (Some (if negative? (- value) value)))
            (let ((digit (digit-value (string-ref text index))))
              (if (not digit) (None)
                  (let ((next (+ (* value 10) digit)))
                    (if (> next limit) (None) (loop (+ index 1) next)))))))))

  (enum (Result T E)
    (Ok ((value T)))
    (Err ((error E))))

  ;; Never has no constructors. An operation that answers it escapes to its
  ;; handle before absurd is entered.
  (enum Never)

  (define (absurd never)
    (error #f "absurd: no value has type Never" never))

  ;; ---- Effects ----

  ;; Stage zero handles an operation by escaping to the nearest `handle`
  ;; of it and running the clause there, outside it, as compiled code
  ;; does. It cannot resume: the compiler's source performs only
  ;; operations that answer Never, whose clauses never call `resume`. The
  ;; handles running are a thread's own: the test runner compiles on
  ;; several threads at once, and a parameter they shared would leave one
  ;; thread's escapes in another's scope.
  (define running-handles (make-thread-parameter '()))

  (define-syntax effect
    (syntax-rules ()
      [(_ (name parameter ...) operations) (effect name operations)]
      [(_ name ((op signature) ...))
       (begin (define name 'name)
              (define (op . arguments) (perform op arguments)) ...)]))

  (define (perform op arguments)
    (let ([running (assq op (running-handles))])
      (unless running (error 'perform "no handle of this operation is running"))
      ((cdr running) arguments)))

  (define-syntax handle
    (syntax-rules ()
      [(_ name ((op clause) ...) body ...)
       (handling (list (cons op clause) ...) (lambda () body ...))]))

  (define (handling clauses body)
    ((call/cc
      (lambda (escape)
        (let* ([escapes (chez-map (lambda (entry) (escaping escape entry)) clauses)]
               [value (parameterize ([running-handles (append escapes (running-handles))])
                        (body))])
          (lambda () value))))))

  (define (escaping escape entry)
    (cons (car entry)
          (lambda (arguments)
            (escape (lambda () (apply (cdr entry) (append arguments (list cannot-resume))))))))

  (define (cannot-resume answer) (error 'resume "stage zero cannot resume"))

  (enum (Option T)
    (Some ((value T)))
    (None))

  (record (Pair A B)
    ((first A)
     (second B)))

  ;; ---- Lists ----

  (define (Cons head tail) (cons head tail))
  (define (Nil) '())

  ;; `snail-scheme`'s `map` takes one list and calls `f` from left to right.
  (define (map f items)
    (let loop ((items items) (out '()))
      (if (null? items) (reverse out) (loop (cdr items) (cons (f (car items)) out)))))

  (define (zip as bs)
    (let loop ((as as) (bs bs) (out '()))
      (if (or (null? as) (null? bs))
          (reverse out)
          (loop (cdr as) (cdr bs) (cons (Pair (car as) (car bs)) out)))))

  (define (map-indexed f items)
    (let loop ((items items) (index 0) (out '()))
      (if (null? items)
          (reverse out)
          (loop (cdr items) (+ index 1) (cons (f index (car items)) out)))))

  (define (fold-left f initial items)
    (let loop ((items items) (result initial))
      (if (null? items) result (loop (cdr items) (f result (car items))))))

  (define (fold-right f initial items)
    (fold-left (lambda (result item) (f item result)) initial (reverse items)))

  (define (any? test items) (if (exists test items) #t #f))
  (define (every? test items) (if (for-all test items) #t #f))

  (define (find test items)
    (let loop ((items items))
      (cond ((null? items) (None))
            ((test (car items)) (Some (car items)))
            (else (loop (cdr items))))))

  (define (member? value items) (if (member value items) #t #f))

  (define (concatenate lists) (fold-right append '() lists))

  (define (delete-duplicates same? items)
    (reverse (fold-left (lambda (kept item)
                          (if (exists (lambda (other) (same? other item)) kept)
                              kept
                              (cons item kept)))
                        '() items)))

  (define (last items)
    (if (null? items) (None) (Some (car (reverse items)))))

  (define (assoc-ref entries key)
    (let loop ((entries entries))
      (cond ((null? entries) (None))
            ((equal? (● (car entries) first) key) (Some (● (car entries) second)))
            (else (loop (cdr entries))))))

  (define (list-index test items)
    (let loop ((items items) (index 0))
      (cond ((null? items) (None))
            ((test (car items)) (Some index))
            (else (loop (cdr items) (+ index 1))))))

  ;; ---- Text ----

  (define (string-join texts separator)
    (if (null? texts)
        ""
        (fold-left (lambda (joined text) (string-append joined separator text))
                   (car texts)
                   (cdr texts))))

  ;; Without `apply`, which would push every string onto Chez's stack.
  (define (string-concatenate texts)
    (let ((out (open-output-string)))
      (for-each (lambda (text) (put-string out text)) texts)
      (get-output-string out)))

  (define (string-generate count f)
    (let ((text (make-string count #\space)))
      (do ((index 0 (+ index 1))) ((= index count) text)
        (string-set! text index (f index)))))

  ;; A Chez string holds scalars, but `snail-scheme`'s lengths and offsets
  ;; count the bytes of its UTF-8, so this host measures the UTF-8 to find
  ;; them. The compiler takes offsets only into short texts, so measuring
  ;; again each time costs little.
  (define (scalar-width char)
    (let ((code (char->integer char)))
      (cond ((< code #x80) 1) ((< code #x800) 2) ((< code #x10000) 3) (else 4))))

  (define (string-length text)
    (let loop ((index 0) (bytes 0))
      (if (= index (string-scalar-count text))
          bytes
          (loop (+ index 1) (+ bytes (scalar-width (string-ref text index)))))))

  ;; The index of the scalar that begins at byte `offset`, or the end's.
  (define (scalar-at text offset)
    (let loop ((index 0) (bytes 0))
      (cond ((= bytes offset) index)
            ((or (> bytes offset) (= index (string-scalar-count text)))
             (panic "substring: an offset is not a scalar boundary"))
            (else (loop (+ index 1) (+ bytes (scalar-width (string-ref text index))))))))

  (define (substring text start end)
    (unless (<= 0 start end) (panic "substring: index out of range"))
    (scalar-substring text (scalar-at text start) (scalar-at text end)))

  (define (string-index text char)
    (let loop ((index 0) (bytes 0))
      (cond ((= index (string-scalar-count text)) (None))
            ((char=? (string-ref text index) char) (Some bytes))
            (else (loop (+ index 1) (+ bytes (scalar-width (string-ref text index))))))))

  (define (string-index-right text char)
    (let loop ((index (- (string-scalar-count text) 1)))
      (cond ((< index 0) (None))
            ((char=? (string-ref text index) char)
             (Some (string-length (scalar-substring text 0 index))))
            (else (loop (- index 1))))))

  (define (string-prefix? prefix text)
    (and (<= (string-scalar-count prefix) (string-scalar-count text))
         (string=? prefix (scalar-substring text 0 (string-scalar-count prefix)))))

  (define (string-suffix? suffix text)
    (let ((n (string-scalar-count text)) (k (string-scalar-count suffix)))
      (and (<= k n) (string=? suffix (scalar-substring text (- n k) n)))))

  ;; Bytes are vectors here, as every array is.
  (define (string->utf8 text) (list->vector (bytevector->u8-list (chez-string->utf8 text))))

  ;; Strict decoding, as (snail core base)'s: Chez's own replaces what is
  ;; ill-formed, so each sequence is checked first against the Unicode
  ;; Standard's table of well-formed ones: its width, and the range its
  ;; second byte falls in.
  (record Utf8-Error
    ((offset I64)))

  (define (lead-shape byte)
    (cond ((< byte #x80) '(1 0 0)) ((< byte #xC2) #f) ((< byte #xE0) '(2 #x80 #xBF))
          ((= byte #xE0) '(3 #xA0 #xBF))
          ((= byte #xED) '(3 #x80 #x9F))
          ((< byte #xF0) '(3 #x80 #xBF))
          ((= byte #xF0) '(4 #x90 #xBF))
          ((< byte #xF4) '(4 #x80 #xBF))
          ((= byte #xF4) '(4 #x80 #x8F))
          (else #f)))

  (define (ill-formed-at bytes)
    (let loop ((at 0))
      (if (= at (vector-length bytes)) #f
          (let ((shape (lead-shape (vector-ref bytes at))))
            (let check ((k 1))
              (cond ((not shape) at)
                    ((= k (car shape)) (loop (+ at k)))
                    ((>= (+ at k) (vector-length bytes)) at)
                    ((let ((byte (vector-ref bytes (+ at k))))
                       (and (<= (if (= k 1) (cadr shape) #x80) byte)
                            (<= byte (if (= k 1) (caddr shape) #xBF))))
                     (check (+ k 1)))
                    (else at)))))))

  (define (utf8->string bytes)
    (let ((at (ill-formed-at bytes)))
      (if at
          (Err (new Utf8-Error (offset at)))
          (Ok (chez-utf8->string (u8-list->bytevector (vector->list bytes)))))))

  ;; ---- Arrays ----

  ;; Chez vectors have the same fixed length and shared mutable slots.
  (define (array . items) (list->vector items))
  (define (make-array size value) (make-vector size value))
  (define (array-length items) (vector-length items))

  (define (array-range items start count)
    (unless (and (<= 0 start (array-length items))
                 (<= 0 count (- (array-length items) start)))
      (panic "array: index out of range")))

  (define (array-ref items index)
    (array-range items index 1)
    (vector-ref items index))

  (define (array-set! items index value)
    (array-range items index 1)
    (vector-set! items index value))





  (define (array-generate count f)
    (let ((items (make-array count #f)))
      (do ((index 0 (+ index 1))) ((= index count) items)
        (array-set! items index (f index)))))

  (define (array-copy! to at from start count)
    (array-range to at count)
    (array-range from start count)
    (vector-copy! from start to at count))

  (define (array-replace-range to at from start count)
    (let ((result (array-copy to)))
      (array-copy! result at from start count) result))

  (define (subarray items start end)
    (array-range items start (- end start))
    (array-generate (- end start) (lambda (index) (array-ref items (+ start index)))))

  (define (array-copy items) (subarray items 0 (array-length items)))

  (define (array-set items index value)
    (let ((copy (array-copy items))) (array-set! copy index value) copy))

  (define (array-append left right)
    (let ((size (array-length left)))
      (array-generate (+ size (array-length right))
                      (lambda (index) (if (< index size) (array-ref left index)
                                          (array-ref right (- index size)))))))

  (define (array-concatenate arrays)
    (let ((all (make-array
                (fold-left (lambda (total items) (+ total (array-length items))) 0 arrays) #f)))
      (fold-left (lambda (offset items)
                   (array-copy! all offset items 0 (array-length items))
                   (+ offset (array-length items))) 0 arrays)
      all))

  (define (array-map f items)
    (array-generate (array-length items) (lambda (index) (f (array-ref items index)))))

  (define (array-for-each f items)
    (let loop ((index 0))
      (when (< index (array-length items)) (f (array-ref items index)) (loop (+ index 1)))))

  (define (array-fold f initial items)
    (let loop ((index 0) (result initial))
      (if (< index (array-length items))
          (loop (+ index 1) (f result (array-ref items index))) result)))

  (define (array->list items)
    (let loop ((index (- (array-length items) 1)) (result '()))
      (if (< index 0) result (loop (- index 1) (cons (array-ref items index) result)))))

  (define (list->array items) (list->vector items))

  ;; ---- Mutable cells ----

  ;; A Ref is a Chez box, and a Mut-Array a vector, checked as an array is.
  ;; The conversions copy, as compiled code's do.
  (define (make-ref value) (box value))
  (define (ref-get cell) (unbox cell))
  (define (ref-set! cell value) (set-box! cell value))
  (define (make-mut-array count item) (make-array count item))
  (define (mut-array-length cells) (array-length cells))
  (define (mut-array-ref cells index) (array-ref cells index))
  (define (mut-array-set! cells index item) (array-set! cells index item))
  (define (mut-array-copy! to at from start count) (array-copy! to at from start count))
  (define (array->mut-array items) (array-copy items))
  (define (mut-array->array cells) (array-copy cells))


  (define (string->utf32-array text) (list->array (string->list text)))
  (define (utf32-array->string chars) (list->string (array->list chars)))
  (define (take items count)
    (if (or (= count 0) (null? items)) '() (cons (car items) (take (cdr items) (- count 1)))))
  (define (list-drop items count)
    (if (or (= count 0) (null? items)) items (list-drop (cdr items) (- count 1))))
  (define (digit-value char)
    (if (and (char<=? #\0 char) (char<=? char #\9)) (- (char->integer char) 48) #f))

  ;; ---- Tests ----

  ;; An operation reaches the nearest handle of it, and a clause runs
  ;; outside its own handle, so the same operation from a clause reaches
  ;; the next one out. An effect with parameters declares the same way.
  (effect Test-Stop ((test-stop (Fn I64 → Never))))

  (effect (Test-Give T) ((test-give (Fn T → Never))))

  (define (test-handles)
    (unless (and (= (handle Test-Stop ((test-stop (lambda (n resume) (* n 10))))
                      (+ 1 (test-stop 4)))
                    40)
                 (= (handle Test-Stop ((test-stop (lambda (n resume) (+ n 6))))
                      (handle Test-Stop ((test-stop (lambda (n resume) (test-stop (+ n 1)))))
                        (test-stop 1)))
                    8)
                 (equal? (handle Test-Give ((test-give (lambda (item resume) item)))
                           (test-give "given"))
                         "given"))
      (error 'test-base "an operation did not reach its handle")))

  (define (test-base)
    (test-handles)
    (for-each
     (lambda (entry)
       (let ((actual (match (string->i64 (car entry)) ((Some value) value) ((None) #f))))
         (unless (equal? actual (cadr entry))
           (error 'string->i64 "host disagreement" entry actual))))
     '(("0" 0) ("-0" 0) ("+7" 7) ("00042" 42)
       ("9223372036854775807" 9223372036854775807)
       ("-9223372036854775808" -9223372036854775808)
       ("9223372036854775808" #f) ("-9223372036854775809" #f)
       ("99999999999999999999999999999999" #f) ("" #f) ("+" #f) ("-" #f)
       (" 1" #f) ("1 " #f) ("1/1" #f) ("#x10" #f) ("#e1" #f) ("1.0" #f)
       ("1e2" #f) ("12x" #f) ("١" #f)))
    (for-each
     (lambda (entry)
       (let* ((char (integer->char (car entry)))
              (actual (list (char-whitespace? char) (char-numeric? char) (char-alphabetic? char))))
         (unless (equal? actual (cdr entry))
           (error 'character-classes "host disagreement" entry actual))))
     '((9 #t #f #f) (10 #t #f #f) (13 #t #f #f) (32 #t #f #f)
       (11 #f #f #f) (12 #f #f #f) (47 #f #f #f) (48 #f #t #f) (57 #f #t #f)
       (58 #f #f #f) (64 #f #f #f) (65 #f #f #t) (90 #f #f #t) (91 #f #f #f)
       (96 #f #f #f) (97 #f #f #t) (122 #f #f #t) (123 #f #f #f)
       (160 #f #f #f) (233 #f #f #f) (1633 #f #f #f) (8195 #f #f #f))))
  )
