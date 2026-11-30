;; Text to located syntax. The reader is a recursive descent over an array
;; of characters; a position is just an index, and line and column are
;; recovered from a table of line starts only when a location is needed.
;; Its lexical rules, the "Lexemes" section, are exported, and
;; (snail shell highlight) classifies text with them. The syntax a
;; `generate-library` producer writes arrives as bytes instead, and is
;; decoded without passing through text. Every pass reads locations from
;; here, so the "Source failures" section also declares how any pass stops
;; a compile: by suspending to its prompt, which nothing resumes.
(define-library (snail shell compiler read)
  (export
   Loc
   Datum
   D-Int
   D-Float
   D-String
   D-Char
   D-Bytes
   D-Constants
   D-Bool
   D-Unit
   Syntax
   Atom
   Ident
   Form
   Mark
   syntax-loc
   datum=?
   datum->string
   syntax->string
   compile-error
   Source-Diagnostic
   diagnostic->string
   Diagnostics
   diagnostics->list
   diagnostics->string
   Compiler-Request
   Generate-Input
   Stop
   Failed
   Requested
   stop
   compiling
   recovering
   fail-if-found
   in-source-order
   read-text
   decode-syntax
   Source
   make-source
   source-text
   Atmosphere
   Whitespace
   Line-Comment
   Block-Comment
   Datum-Comment
   atmosphere-at
   Lexeme
   List-Open
   List-Close
   Quote-Mark
   Bytes-Open
   String-Lexeme
   Character-Lexeme
   Token-Lexeme
   End-Of-Text
   lexeme-at
   Boolean-Token
   Integer-Token
   Float-Token
   Name-Token
   Invalid-Token
   token-kind)
  (import
   (snail core base))
  (begin

    ;; ---- Locations and syntax ----

    (record Loc
      ((file String)
       (line I64)
       (column I64)))

    ;; A literal. A float keeps its text, which only the backend interprets.
    (enum Datum
      (D-Int ((value I64)))
      (D-Float ((text String)))
      (D-String ((value String)))
      (D-Char ((value Char)))
      (D-Bytes ((value Bytes)))
      (D-Bool ((value Bool)))
      (D-Unit)
      ;; A constant array's elements, all literals of the scalar type
      ;; `element` names. Only the expander makes one, from
      ;; `(constant-array TYPE (VALUE ...))`; the reader never does.
      (D-Constants ((element String) (values (List Datum)))))

    ;; An identifier a macro template introduces carries a mark: a key unique
    ;; to the expansion, the template's identifier, and the number of the
    ;; macro's definition scope, which the expander resolves.
    (enum Syntax
      (Atom ((value Datum) (loc Loc)))
      (Ident ((name String) (mark (Option Mark)) (loc Loc)))
      (Form ((items (List Syntax)) (loc Loc))))

    (record Mark
      ((key String)
       (original Syntax)
       (scope I64)))

    (define (syntax-loc (syntax Syntax)) (→ Loc)
      (match syntax
        ((Atom _ loc) loc)
        ((Ident _ _ loc) loc)
        ((Form _ loc) loc)))

    ;; Syntax as source text, for diagnostics and tests.

    (define (syntax->string (syntax Syntax)) (→ String)
      (match syntax
        ((Atom value _) (datum->string value))
        ((Ident name _ _) name)
        ((Form items _) (string-append "(" (string-join (map syntax->string items) " ") ")"))))

    (define (datum->string (datum Datum)) (→ String)
      (match datum
        ((D-Int value) (i64->string value))
        ((D-Float text) text)
        ((D-String value) (string-literal value))
        ((D-Char value) (string-append "#\\" (list->string (list value))))
        ((D-Bytes value)
         (string-append "#u8("
                        (string-join (map (lambda (byte) (i64->string (i32->i64 (u8->i32 byte))))
                                          (array->list value))
                                     " ")
                        ")"))
        ((D-Bool value) (if value "#t" "#f"))
        ((D-Unit) "(unit)")
        ((D-Constants element values)
         (string-append "(constant-array " element " ("
                        (string-join (map datum->string values) " ") "))"))))

    ;; A string as a literal the reader reads back.

    (define (string-literal (text String)) (→ String)
      (string-append
       "\""
       (string-concatenate
        (map (lambda (c)
               (cond ((char=? c #\") "\\\"")
                     ((char=? c #\\) "\\\\")
                     ((char=? c #\newline) "\\n")
                     (else (list->string (list c)))))
             (string->list text)))
       "\""))

    (define (datum=? (a Datum) (b Datum)) (→ Bool)
      (match a
        ((D-Int x) (match b ((D-Int y) (= x y)) (_ #f)))
        ((D-Float x) (match b ((D-Float y) (string=? x y)) (_ #f)))
        ((D-String x) (match b ((D-String y) (string=? x y)) (_ #f)))
        ((D-Char x) (match b ((D-Char y) (char=? x y)) (_ #f)))
        ((D-Bytes x) (match b ((D-Bytes y) (bytes=? x y)) (_ #f)))
        ((D-Bool x) (match b ((D-Bool y) (eq-bool? x y)) (_ #f)))
        ((D-Unit) (match b ((D-Unit) #t) (_ #f)))
        ((D-Constants element values)
         (match b
           ((D-Constants other others)
            (and (string=? element other)
                 (= (length values) (length others))
                 (every? (lambda (pair) (datum=? (● pair first) (● pair second)))
                         (zip values others))))
           (_ #f)))))

    (define (bytes=? (a Bytes) (b Bytes)) (→ Bool)
      (and (= (array-length a) (array-length b))
           (let loop ((index 0))
             (or (= index (array-length a))
                 (and (= (u8->i32 (array-ref a index)) (u8->i32 (array-ref b index)))
                      (loop (+ index 1)))))))

    (define (eq-bool? (a Bool) (b Bool)) (→ Bool)
      (if a b (not b)))

    ;; A location in line 0 is the file as a whole.
    (define (loc->string (loc Loc)) (→ String)
      (if (= (● loc line) 0)
          (● loc file)
          (string-append (● loc file)
                         ":"
                         (i64->string (● loc line))
                         ":"
                         (i64->string (● loc column)))))

    ;; ---- Source failures ----

    (record Source-Diagnostic
      ((loc Loc)
       (message String)))

    ;; A diagnostic as a person reads it: where, then what.

    (define (diagnostic->string (diagnostic Source-Diagnostic)) (→ String)
      (string-append (loc->string (● diagnostic loc))
                     ": "
                     (● diagnostic message)))

    ;; What a failed compile found wrong, which is never nothing: the first
    ;; diagnostic, then the rest in order.
    (record Diagnostics
      ((first Source-Diagnostic)
       (more (List Source-Diagnostic))))

    (define (diagnostics->list (diagnostics Diagnostics)) (→ (List Source-Diagnostic))
      (Cons (● diagnostics first) (● diagnostics more)))

    ;; The diagnostics a line each.

    (define (diagnostics->string (diagnostics Diagnostics)) (→ String)
      (string-join (map diagnostic->string (diagnostics->list diagnostics)) "\n"))

    ;; Every pass reports a source error by stopping the compile. Nothing
    ;; after the call runs: the nearest `compiling` or `recovering` around
    ;; it takes the diagnostic, and either hands it to its caller or goes
    ;; on to the pass's next item.

    (define (compile-error (loc Loc) (message String)) (→ A) (∀ (A))
      (stop (Failed (new Diagnostics
                      (first (new Source-Diagnostic (loc loc) (message message)))
                      (more (Nil))))))

    ;; What a compile asks its caller for when it was not supplied it: the
    ;; output of the producer printed under `key`.
    (enum Compiler-Request
      (Generate-Input ((key String))))

    ;; Why a compile stops, short of its result: the source is wrong, or it
    ;; needs an input it was not supplied. `Failed` carries the one
    ;; diagnostic of `compile-error`, or every one a pass collected from
    ;; its items before it stopped.
    (enum Stop
      (Failed ((diagnostics Diagnostics)))
      (Requested ((request Compiler-Request))))

    ;; The compile's prompt. Nothing resumes a suspension to it, so stopping
    ;; saves no frames: it only unwinds.
    (define stopping (→ (Prompt Stop Never)) (make-prompt))

    (define (stop (reason Stop)) (→ A) (∀ (A))
      (absurd (suspend stopping reason)))

    ;; A compile as a Result: each entry point's boundary.

    (define (compiling (work (Fn → T))) (→ (Result T Stop)) (∀ (T))
      (with-prompt stopping (lambda () (Ok (work))) (lambda (reason resume) (Err reason))))

    ;; `work`'s value, or what it found wrong, so a pass can check the
    ;; rest of its items and report each one's failure together. Needing
    ;; an input is no failure of the item: the request goes on to the
    ;; compile's boundary, since a handler runs outside its `with-prompt`.

    (define (recovering (work (Fn → T))) (→ (Result T Diagnostics)) (∀ (T))
      (with-prompt stopping
                   (lambda () (Ok (work)))
                   (lambda (reason resume)
                     (match reason
                       ((Failed diagnostics) (Err diagnostics))
                       ((Requested _) (stop reason))))))

    ;; Fails the compile with `found`, unless it is empty.

    (define (fail-if-found (found (List Source-Diagnostic))) (→ Unit)
      (match found
        ((Nil) (unit))
        ((Cons first more) (stop (Failed (new Diagnostics (first first) (more more)))))))

    ;; The diagnostics by file, then line, then column, the order a reader
    ;; meets them; ones at the same place keep their order.

    (define (in-source-order (diagnostics (List Source-Diagnostic))) (→ (List Source-Diagnostic))
      (fold-left (lambda (sorted diagnostic) (insert-in-order diagnostic sorted))
                 (Nil)
                 diagnostics))

    (define (insert-in-order (diagnostic Source-Diagnostic) (sorted (List Source-Diagnostic)))
      (→ (List Source-Diagnostic))
      (match sorted
        ((Cons first rest)
         (if (loc<? (● diagnostic loc) (● first loc))
             (Cons diagnostic sorted)
             (Cons first (insert-in-order diagnostic rest))))
        ((Nil) (list diagnostic))))

    (define (loc<? (a Loc) (b Loc)) (→ Bool)
      (cond ((not (string=? (● a file) (● b file))) (string<? (● a file) (● b file)))
            ((= (● a line) (● b line)) (< (● a column) (● b column)))
            (else (< (● a line) (● b line)))))

    ;; ---- Line table ----

    (record Source
      ((file String)
       (chars (Array Char))
       (line-starts (Array I64))))

    (define (make-source (file String) (text String)) (→ Source)
      (let ((chars (string->utf32-array text)))
        (let loop ((index 0) (starts (list 0)))
          (cond
           ((= index (array-length chars))
            (new Source (file file) (chars chars) (line-starts (list->array (reverse starts)))))
           ((char=? (array-ref chars index) #\newline)
            (loop (+ index 1) (Cons (+ index 1) starts)))
           (else (loop (+ index 1) starts))))))

    (define (source-text (source Source) (start I64) (end I64)) (→ String)
      (utf32-array->string (subarray (● source chars) start end)))

    ;; Binary search for the last line that starts at or before `index`.

    (define (source-loc (source Source) (index I64)) (→ Loc)
      (let ((starts (● source line-starts)))
        (let search ((low 0) (high (- (array-length starts) 1)))
          (if (= low high)
              (new Loc
                (file (● source file))
                (line (+ low 1))
                (column (+ (- index (array-ref starts low)) 1)))
              (let ((middle (quotient (+ (+ low high) 1) 2)))
                (if (<= (array-ref starts middle) index)
                    (search middle high)
                    (search low (- middle 1))))))))

    ;; ---- Characters ----

    ;; The character at `index`, or NUL past the end; scans test `at-end?`
    ;; before they act on a NUL.

    (define (peek (source Source) (index I64)) (→ Char)
      (let ((chars (● source chars)))
        (if (< index (array-length chars)) (array-ref chars index) (integer->char 0))))

    (define (char-is? (source Source) (index I64) (char Char)) (→ Bool)
      (and (not (at-end? source index)) (char=? (peek source index) char)))

    (define (at-end? (source Source) (index I64)) (→ Bool)
      (>= index (array-length (● source chars))))

    (define (delimiter? (source Source) (index I64)) (→ Bool)
      (let ((c (peek source index)))
        (or (at-end? source index)
            (char-whitespace? c)
            (char=? c #\()
            (char=? c #\))
            (char=? c #\[)
            (char=? c #\])
            (char=? c #\") (char=? c #\;) (char=? c #\'))))

    ;; ---- Lexemes ----

    ;; The reader's lexical rules: what starts at an index, and the index
    ;; after it. (snail shell highlight) classifies text with these same
    ;; functions, so highlighting cannot disagree with reading. Atmosphere,
    ;; which the reader skips, is asked for first; anything else starts a
    ;; datum. Scanning never fails: a string or block comment that the text
    ;; ends inside runs to the end and says it is not closed, so a highlighter
    ;; can classify text the reader rejects, and the reader says why.

    ;; What the reader skips between data. `#;` comments out the datum after
    ;; it, which the reader reads in order to skip it.
    (enum Atmosphere
      (Whitespace)
      (Line-Comment)
      (Block-Comment ((closed Bool)))
      (Datum-Comment))

    ;; What starts a datum. A list closes with the bracket that opened it. A
    ;; token is any other text up to a delimiter; `token-kind` says what it is.
    (enum Lexeme
      (List-Open ((close Char)))
      (List-Close ((close Char)))
      (Quote-Mark)
      (Bytes-Open)
      (String-Lexeme ((closed Bool)))
      (Character-Lexeme)
      (Token-Lexeme)
      (End-Of-Text))

    ;; The atmosphere at `index` and the index after it, if any starts there.

    (define (atmosphere-at (source Source) (index I64)) (→ (Option (Pair Atmosphere I64)))
      (let ((c (peek source index)))
        (cond ((at-end? source index) (None))
              ((char-whitespace? c)
               (Some (new Pair (first (Whitespace)) (second (whitespace-end source index)))))
              ((char=? c #\;)
               (Some (new Pair (first (Line-Comment)) (second (line-end source index)))))
              ((and (char=? c #\#) (char-is? source (+ index 1) #\|))
               (Some (block-comment source (+ index 2) 1)))
              ((and (char=? c #\#) (char-is? source (+ index 1) #\;))
               (Some (new Pair (first (Datum-Comment)) (second (+ index 2)))))
              (else (None)))))

    (define (whitespace-end (source Source) (index I64)) (→ I64)
      (if (and (not (at-end? source index)) (char-whitespace? (peek source index)))
          (whitespace-end source (+ index 1))
          index))

    ;; A line comment stops before its newline.

    (define (line-end (source Source) (index I64)) (→ I64)
      (if (or (at-end? source index) (char-is? source index #\newline))
          index
          (line-end source (+ index 1))))

    ;; Block comments nest.

    (define (block-comment (source Source) (index I64) (depth I64)) (→ (Pair Atmosphere I64))
      (cond ((= depth 0) (new Pair (first (Block-Comment #t)) (second index)))
            ((at-end? source index) (new Pair (first (Block-Comment #f)) (second index)))
            ((and (char-is? source index #\|) (char-is? source (+ index 1) #\#))
             (block-comment source (+ index 2) (- depth 1)))
            ((and (char-is? source index #\#) (char-is? source (+ index 1) #\|))
             (block-comment source (+ index 2) (+ depth 1)))
            (else (block-comment source (+ index 1) depth))))

    ;; The lexeme at `index`, where no atmosphere starts, and the index after
    ;; it.

    (define (lexeme-at (source Source) (index I64)) (→ (Pair Lexeme I64))
      (let ((c (peek source index)) (next (+ index 1)))
        (cond ((at-end? source index) (new Pair (first (End-Of-Text)) (second index)))
              ((char=? c #\() (new Pair (first (List-Open #\))) (second next)))
              ((char=? c #\[) (new Pair (first (List-Open #\])) (second next)))
              ((or (char=? c #\)) (char=? c #\])) (new Pair (first (List-Close c)) (second next)))
              ((char=? c #\") (string-lexeme source next))
              ((char=? c #\') (new Pair (first (Quote-Mark)) (second next)))
              ((and (char=? c #\#) (char-is? source next #\\))
               (new Pair (first (Character-Lexeme)) (second (character-end source (+ index 2)))))
              ((bytes-opening? source index) (new Pair (first (Bytes-Open)) (second (+ index 4))))
              (else (new Pair (first (Token-Lexeme)) (second (token-end source index)))))))

    ;; A string runs to the first quote that a backslash does not escape.

    (define (string-lexeme (source Source) (index I64)) (→ (Pair Lexeme I64))
      (cond ((at-end? source index) (new Pair (first (String-Lexeme #f)) (second index)))
            ((char-is? source index #\") (new Pair (first (String-Lexeme #t)) (second (+ index 1))))
            ((char-is? source index #\\)
             (string-lexeme source (min (+ index 2) (array-length (● source chars)))))
            (else (string-lexeme source (+ index 1)))))

    ;; `#\` takes the character after it, whatever it is, so `#\(` and `#\ `
    ;; are characters; a name runs on to a delimiter, as in `#\space`.

    (define (character-end (source Source) (index I64)) (→ I64)
      (if (at-end? source index) index (token-end source (+ index 1))))

    ;; `#u8(` opens a byte array, as in R7RS.

    (define (bytes-opening? (source Source) (index I64)) (→ Bool)
      (and (char-is? source index #\#)
           (char-is? source (+ index 1) #\u)
           (char-is? source (+ index 2) #\8)
           (char-is? source (+ index 3) #\()))

    (define (token-end (source Source) (index I64)) (→ I64)
      (if (delimiter? source index) index (token-end source (+ index 1))))

    ;; ---- Data ----

    ;; Skips whitespace, comments, and the data that `#;` comments out.

    (define (skip-atmosphere (source Source) (index I64)) (→ I64)
      (match (atmosphere-at source index)
        ((Some (Pair (Block-Comment #f) end))
         (compile-error (source-loc source end) "unterminated block comment"))
        ((Some (Pair (Datum-Comment) end))
         (skip-atmosphere source (● (read-datum source end) second)))
        ((Some (Pair _ end)) (skip-atmosphere source end))
        ((None) index)))

    ;; The datum starting at `index`, and the index after it.

    (define (read-datum (source Source) (index I64)) (→ (Pair Syntax I64))
      (let ((start (skip-atmosphere source index)))
        (read-lexeme source start (lexeme-at source start))))

    ;; The datum that the lexeme at `start` begins, and the index after it.

    (define (read-lexeme (source Source) (start I64) (lexeme (Pair Lexeme I64)))
      (→ (Pair Syntax I64))
      (let ((loc (source-loc source start)) (end (● lexeme second)))
        (match (● lexeme first)
          ((End-Of-Text) (compile-error loc "expected a datum before the end of the file"))
          ((List-Open close) (read-list source end close loc (Nil)))
          ((List-Close _) (compile-error loc "unexpected closing parenthesis"))
          ((String-Lexeme closed)
           (if closed
               (new Pair
                 (first (Atom (D-String (string-value source (+ start 1) (- end 1) loc)) loc))
                 (second end))
               (compile-error loc "unterminated string")))
          ((Quote-Mark) (read-quote source end loc))
          ((Character-Lexeme)
           (new Pair
             (first (Atom (D-Char (character-value source (+ start 2) end loc)) loc))
             (second end)))
          ((Bytes-Open) (read-bytes source end loc (Nil)))
          ((Token-Lexeme)
           (new Pair (first (token-syntax (source-text source start end) loc)) (second end))))))

    ;; The bytes of `#u8(...)`, each an integer from 0 to 255. Images make
    ;; literals of millions of bytes, so they gather a chunk at a time into
    ;; packed arrays, which are joined at the closing parenthesis.

    (define (read-bytes (source Source) (index I64) (loc Loc) (chunks (List Bytes)))
      (→ (Pair Syntax I64))
      (let* ((chunk (read-byte-chunk source index loc))
             (bytes (● chunk first))
             (next (● chunk second)))
        (if (< (array-length bytes) byte-chunk)
            (new Pair
              (first (Atom (D-Bytes (array-concatenate (reverse (Cons bytes chunks)))) loc))
              (second next))
            (read-bytes source next loc (Cons bytes chunks)))))

    (define byte-chunk (→ I64) 4096)

    ;; Up to `byte-chunk` bytes, and the index after them: past the closing
    ;; parenthesis when fewer remain.

    (define (read-byte-chunk (source Source) (index I64) (loc Loc)) (→ (Pair Bytes I64))
      (let loop ((index index) (bytes (Nil)) (count 0))
        (let ((start (skip-atmosphere source index)))
          (cond
           ((= count byte-chunk) (new Pair (first (list->array (reverse bytes))) (second start)))
           ((at-end? source start) (compile-error loc "unclosed byte array"))
           ((char-is? source start #\))
            (new Pair (first (list->array (reverse bytes))) (second (+ start 1))))
           (else (let ((end (token-end source start)))
                   (loop end (Cons (byte-token source start end) bytes) (+ count 1))))))))

    (define (byte-token (source Source) (start I64) (end I64)) (→ U8)
      (let loop ((index start) (value 0))
        (cond ((and (= index end) (< start end) (<= value 255)) (i32->u8 (i64->i32 value)))
              ((or (= index end)
                   (> value 255)
                   (not (char-numeric? (array-ref (● source chars) index))))
               (compile-error (source-loc source start) "a byte is an integer from 0 to 255"))
              (else (loop (+ index 1)
                          (+ (* value 10)
                             (digit-value (array-ref (● source chars) index))))))))

    (define (read-quote (source Source) (index I64) (loc Loc)) (→ (Pair Syntax I64))
      (let ((quoted (read-datum source index)))
        (new Pair (first (Form (list (Ident "quote" (None) loc) (● quoted first)) loc))
             (second (● quoted second)))))

    (define (read-list (source Source) (index I64) (close Char) (loc Loc) (items (List Syntax)))
      (→ (Pair Syntax I64))
      (let* ((start (skip-atmosphere source index)) (lexeme (lexeme-at source start)))
        (match (● lexeme first)
          ((End-Of-Text) (compile-error loc "unclosed list"))
          ((List-Close c)
           (if (char=? c close)
               (new Pair (first (Form (reverse items) loc)) (second (● lexeme second)))
               (compile-error (source-loc source start) "mismatched closing parenthesis")))
          (_ (let ((item (read-lexeme source start lexeme)))
               (read-list source (● item second) close loc (Cons (● item first) items)))))))

    ;; ---- Strings and characters ----

    ;; The text of a string whose characters run from `start` to its closing
    ;; quote at `close`. A backslash there always has a character after it,
    ;; which the string's lexeme skipped.

    (define (string-value (source Source) (start I64) (close I64) (loc Loc)) (→ String)
      (let loop ((index start) (chars (Nil)))
        (cond ((= index close) (list->string (reverse chars)))
              ((char-is? source index #\\)
               (let ((escaped (read-escape source (+ index 1) close loc)))
                 (loop (● escaped second) (Cons (● escaped first) chars))))
              (else (loop (+ index 1) (Cons (peek source index) chars))))))

    (define (read-escape (source Source) (index I64) (close I64) (loc Loc))
      (→ (Pair Char I64))
      (let ((c (peek source index)))
        (cond ((char=? c #\n) (new Pair (first #\newline) (second (+ index 1))))
              ((char=? c #\t) (new Pair (first #\tab) (second (+ index 1))))
              ((char=? c #\r) (new Pair (first (integer->char 13)) (second (+ index 1))))
              ((char=? c #\0) (new Pair (first (integer->char 0)) (second (+ index 1))))
              ((char=? c #\x) (hex-escape source (+ index 1) close loc))
              ((or (char=? c #\\) (char=? c #\") (char=? c #\|))
               (new Pair (first c) (second (+ index 1))))
              (else (compile-error loc "unknown string escape")))))

    ;; `\x41;`: hexadecimal digits and a semicolon, inside the string.

    (define (hex-escape (source Source) (index I64) (close I64) (loc Loc))
      (→ (Pair Char I64))
      (let ((end (scan-until source index close #\;)))
        (if (= end close)
            (compile-error loc "invalid hexadecimal escape")
            (new Pair (first (hex-char source index end loc)) (second (+ end 1))))))

    (define (scan-until (source Source) (index I64) (end I64) (stop Char)) (→ I64)
      (if (or (= index end) (char-is? source index stop))
          index
          (scan-until source (+ index 1) end stop)))

    (define (hex-char (source Source) (start I64) (end I64) (loc Loc)) (→ Char)
      (let loop ((index start) (value 0))
        (cond ((and (= index end) (= start end)) (compile-error loc "invalid hexadecimal escape"))
              ((= index end) (integer->char value))
              (else (match (hex-digit (array-ref (● source chars) index))
                      ((Some digit) (loop (+ index 1) (+ (* value 16) digit)))
                      ((None) (compile-error loc "invalid hexadecimal escape")))))))

    (define (hex-digit (c Char)) (→ (Option I64))
      (let ((code (char->integer c)))
        (cond ((and (<= 48 code) (<= code 57)) (Some (- code 48)))
              ((and (<= 97 code) (<= code 102)) (Some (- code 87)))
              ((and (<= 65 code) (<= code 70)) (Some (- code 55)))
              (else (None)))))

    (define character-names (→ (List (Pair String Char)))
      (list (new Pair (first "space") (second #\space))
            (new Pair (first "newline") (second #\newline))
            (new Pair (first "tab") (second #\tab))
            (new Pair (first "nul") (second (integer->char 0)))
            (new Pair (first "null") (second (integer->char 0)))
            (new Pair (first "return") (second (integer->char 13)))
            (new Pair (first "alarm") (second (integer->char 7)))
            (new Pair (first "backspace") (second (integer->char 8)))
            (new Pair (first "delete") (second (integer->char 127)))
            (new Pair (first "escape") (second (integer->char 27)))))

    ;; The character `#\` names from `start` to `end`: one character, `x` and
    ;; hexadecimal digits, or a name.

    (define (character-value (source Source) (start I64) (end I64) (loc Loc)) (→ Char)
      (let ((name (source-text source start end)))
        (cond ((= start end) (compile-error loc "expected a character after #\\"))
              ((= (+ start 1) end) (array-ref (● source chars) start))
              ((string-prefix? "x" name) (hex-char source (+ start 1) end loc))
              (else
               (match (find (lambda (entry) (string=? (● entry first) name)) character-names)
                 ((Some entry) (● entry second))
                 ((None) (compile-error loc (string-append "unknown character name " name))))))))

    ;; ---- Tokens ----

    ;; What the reader makes of a token's text.
    (enum Token-Kind
      (Boolean-Token ((value Bool)))
      (Integer-Token)
      (Float-Token)
      (Name-Token)
      (Invalid-Token ((problem String))))

    (define (token-kind (text String)) (→ Token-Kind)
      (cond ((or (string=? text "#t") (string=? text "#true")) (Boolean-Token #t))
            ((or (string=? text "#f") (string=? text "#false")) (Boolean-Token #f))
            ((string=? text ".") (Invalid-Token "dotted lists are not part of snail-scheme"))
            ((string-prefix? "#" text) (Invalid-Token (string-append "unsupported syntax " text)))
            (else (number-kind text))))

    (define (token-syntax (text String) (loc Loc)) (→ Syntax)
      (match (token-kind text)
        ((Boolean-Token value) (Atom (D-Bool value) loc))
        ((Integer-Token) (Atom (integer-datum text loc) loc))
        ((Float-Token) (Atom (D-Float text) loc))
        ((Name-Token) (Ident text (None) loc))
        ((Invalid-Token problem) (compile-error loc problem))))

    ;; ---- Numbers ----

    ;; An optionally signed decimal integer, or a decimal float with a point
    ;; or an exponent. Any other text is a name.

    (define (number-kind (text String)) (→ Token-Kind)
      (let* ((signed (or (string-prefix? "-" text) (string-prefix? "+" text)))
             (digits (if signed (substring text 1 (string-length text)) text)))
        (cond ((= (string-length digits) 0) (Name-Token))
              ((not (let ((first (i32->char (u8->i32 (array-ref (string->utf8 digits) 0)))))
                      (or (char-numeric? first) (char=? first #\.))))
               (Name-Token))
              ((every? char-numeric? (string->list digits)) (Integer-Token))
              ((float-text? digits) (Float-Token))
              (else (Name-Token)))))

    ;; An integer must fit in 64 bits.

    (define (integer-datum (text String) (loc Loc)) (→ Datum)
      (match (string->i64 text)
        ((Some value) (D-Int value))
        ((None) (compile-error loc (string-append "the literal " text " does not fit I64")))))

    (define (float-text? (text String)) (→ Bool)
      (let ((parts (split-exponent text)))
        (and (mantissa? (● parts first))
             (match (● parts second)
               ((Some exponent) (exponent? exponent))
               ((None) (match (string-index (● parts first) #\.) ((Some _) #t) ((None) #f)))))))

    (define (split-exponent (text String)) (→ (Pair String (Option String)))
      (let ((chars (string->list text)))
        (match (list-index (lambda (c) (or (char=? c #\e) (char=? c #\E))) chars)
          ((Some index)
           (new Pair
             (first (list->string (take chars index)))
             (second (Some (list->string (list-drop chars (+ index 1)))))))
          ((None) (new Pair (first text) (second (None)))))))

    ;; Digits with at most one point, and at least one digit.

    (define (mantissa? (text String)) (→ Bool)
      (let ((chars (string->list text)))
        (and (any? char-numeric? chars)
             (every? (lambda (c) (or (char-numeric? c) (char=? c #\.))) chars)
             (<= (length (filter (lambda (c) (char=? c #\.)) chars)) 1))))

    (define (exponent? (text String)) (→ Bool)
      (let ((digits (if (or (string-prefix? "-" text) (string-prefix? "+" text))
                        (substring text 1 (string-length text))
                        text)))
        (and (> (string-length digits) 0) (every? char-numeric? (string->list digits)))))

    ;; ---- Files ----

    (define (read-all (source Source) (index I64) (items (List Syntax)))
      (→ (List Syntax))
      (let ((start (skip-atmosphere source index)))
        (if (at-end? source start)
            (reverse items)
            (let ((item (read-datum source start)))
              (read-all source (● item second) (Cons (● item first) items))))))

    (define (read-text (text String) (file String)) (→ (List Syntax))
      (read-all (make-source file text) 0 (Nil)))

    ;; ---- Generated syntax ----

    ;; One form in the encoding src/snail/shell/syntax.sld describes, every part
    ;; placed at `loc`, the recipe that produced it. A byte array is cut
    ;; from the bytes as they are, and a number must read as it would in
    ;; text.

    (define (decode-syntax (bytes Bytes) (loc Loc)) (→ Syntax)
      (let ((decoded (decode-form bytes 0 loc)))
        (if (= (● decoded second) (array-length bytes))
            (● decoded first)
            (malformed loc "bytes follow the library"))))

    (define (decode-form (bytes Bytes) (index I64) (loc Loc)) (→ (Pair Syntax I64))
      (let ((tag (byte-at bytes index loc)) (next (+ index 1)))
        (case tag
          ((0) (decode-list bytes next loc))
          ((1 2 3)
           (let ((text (decode-text bytes next loc)))
             (new Pair (first (text-syntax tag (● text first) loc)) (second (● text second)))))
          ((4)
           (let ((code (decode-count bytes next loc)))
             (new Pair
               (first (Atom (D-Char (scalar (● code first) loc)) loc))
               (second (● code second)))))
          ((5) (new Pair (first (Atom (D-Bool #f) loc)) (second next)))
          ((6) (new Pair (first (Atom (D-Bool #t) loc)) (second next)))
          ((7) (decode-bytes bytes next loc))
          (else (malformed loc "an unknown tag")))))

    (define (decode-list (bytes Bytes) (index I64) (loc Loc)) (→ (Pair Syntax I64))
      (let ((count (decode-count bytes index loc)))
        (let loop ((left (● count first)) (index (● count second)) (items (Nil)))
          (if (= left 0)
              (new Pair (first (Form (reverse items) loc)) (second index))
              (let ((item (decode-form bytes index loc)))
                (loop (- left 1) (● item second) (Cons (● item first) items)))))))

    ;; A text, its count of bytes then its UTF-8, and the index after it.

    (define (decode-text (bytes Bytes) (index I64) (loc Loc)) (→ (Pair String I64))
      (let* ((count (decode-count bytes index loc))
             (start (● count second))
             (end (+ start (● count first))))
        (if (<= end (array-length bytes))
            (match (utf8->string (subarray bytes start end))
              ((Ok text) (new Pair (first text) (second end)))
              ((Err _) (malformed loc "a text is not UTF-8")))
            (malformed loc "it ends early"))))

    ;; A symbol, a number or a string, as tags 1, 2 and 3 mark them.

    (define (text-syntax (tag I64) (text String) (loc Loc)) (→ Syntax)
      (case tag
        ((1) (Ident text (None) loc))
        ((2) (Atom (generated-number text loc) loc))
        (else (Atom (D-String text) loc))))

    (define (decode-bytes (bytes Bytes) (index I64) (loc Loc)) (→ (Pair Syntax I64))
      (let* ((count (decode-count bytes index loc))
             (start (● count second))
             (end (+ start (● count first))))
        (if (<= end (array-length bytes))
            (new Pair (first (Atom (D-Bytes (subarray bytes start end)) loc)) (second end))
            (malformed loc "it ends early"))))

    ;; Seven bits to a byte, low bits first. Five bytes bound a count well
    ;; inside I64 on every host.

    (define (decode-count (bytes Bytes) (index I64) (loc Loc)) (→ (Pair I64 I64))
      (let loop ((index index) (value 0) (scale 1))
        (let ((byte (byte-at bytes index loc)))
          (cond ((< byte 128) (new Pair (first (+ value (* byte scale))) (second (+ index 1))))
                ((= scale 268435456) (malformed loc "a count is too large"))
                (else (loop (+ index 1) (+ value (* (- byte 128) scale)) (* scale 128)))))))

    (define (byte-at (bytes Bytes) (index I64) (loc Loc)) (→ I64)
      (if (< index (array-length bytes))
          (i32->i64 (u8->i32 (array-ref bytes index)))
          (malformed loc "it ends early")))

    (define (scalar (code I64) (loc Loc)) (→ Char)
      (if (or (< code 55296) (and (> code 57343) (< code 1114112)))
          (integer->char code)
          (malformed loc "a code is not a Unicode scalar")))

    (define (generated-number (text String) (loc Loc)) (→ Datum)
      (match (if (= (string-length text) 0) (Name-Token) (number-kind text))
        ((Integer-Token) (integer-datum text loc))
        ((Float-Token) (D-Float text))
        (_ (malformed loc (string-append "the number " text " does not read as one")))))

    (define (malformed (loc Loc) (problem String)) (→ A) (∀ (A))
      (compile-error loc (string-append "malformed generated syntax: " problem)))

    )

  ;; ---- Tests ----

  (cond-expand
   (snail-tests
    (export
     test-read
     compile-failure)
    (import
     (only (chezscheme) car)
     (snail stage0 testing))
    (begin
      ;; The located message of the source error `work` stops with, or #f
      ;; when it completes. Every unit test of a source error goes through
      ;; here.
      (define compile-failure
        (lambda (work) (match (compiling work)
                         ((Err (Failed diagnostics)) (diagnostics->string diagnostics))
                         (_ #f))))

      (define test-read
        (lambda () (expect (map syntax->string
                                (read-text
                                 "(define [f x] (+ x 1.5)) ; note\n\"a\\nb\" #\\a #\\space #| #| |# |# #t #;(skip) 'x -7"
                                 "t"))
                           (list "(define (f x) (+ x 1.5))"
                                 "\"a\\nb\""
                                 "#\\a"
                                 "#\\ "
                                 "#t"
                                 "(quote x)"
                                 "-7"))
                (let ((forms (read-text "\n  (a\n   b)" "t.sld")))
                  (expect (loc->string (syntax-loc (car forms))) "t.sld:2:3"))
                (expect (compile-failure (lambda () (read-text "(a" "t")))
                        "t:1:1: unclosed list")
                (expect (map syntax->string (read-text "#u8(0 137 255) #u8( )" "t"))
                        (list "#u8(0 137 255)" "#u8()"))
                (expect (compile-failure (lambda () (read-text "#u8(1 256)" "t")))
                        "t:1:7: a byte is an integer from 0 to 255")
                (test-unclosed)
                (test-source-diagnostic)
                (test-decode-syntax)))

      ;; The lexemes run to the end of the text; the reader says what is
      ;; missing. A string's escapes stay inside its quotes.
      (define test-unclosed
        (lambda () (expect (compile-failure (lambda () (read-text "(a \"b" "t")))
                           "t:1:4: unterminated string")
                (expect (compile-failure (lambda () (read-text "a #| #| |#" "t")))
                        "t:1:11: unterminated block comment")
                (expect (compile-failure (lambda () (read-text "#\\" "t")))
                        "t:1:1: expected a character after #\\")
                (expect (compile-failure (lambda () (read-text "\"\\x41\" ;" "t")))
                        "t:1:1: invalid hexadecimal escape")
                (expect (map syntax->string (read-text "\"\\x41;\\\"\" #\\x41 [a]" "t"))
                        (list "\"A\\\"\"" "#\\A" "(a)"))))

      ;; A source error stops the compile with its diagnostic, whose column
      ;; counts Unicode scalars; one that completes stops with nothing.
      (define test-source-diagnostic
        (lambda () (expect (compiling (lambda () (read-text "😀 )" "λ😀.sld")))
                           (Err (Failed (new Diagnostics
                                          (first (new Source-Diagnostic
                                                   (loc
                                                    (new Loc (file "λ😀.sld") (line 1) (column 3)))
                                                   (message "unexpected closing parenthesis")))
                                          (more (Nil))))))
                (expect (compile-failure (lambda () (read-text "()" "recovered.sld"))) #f)
                (test-recovering)))

      ;; A failure inside `recovering` is its answer, so the work around
      ;; it goes on; a request passes through it to the compile's boundary.
      (define test-recovering
        (lambda () (expect (compiling (lambda () (recovering (lambda () (read-text ")" "t.sld")))))
                           (Ok (Err (new Diagnostics
                                      (first (new Source-Diagnostic
                                               (loc (new Loc (file "t.sld") (line 1) (column 1)))
                                               (message "unexpected closing parenthesis")))
                                      (more (Nil))))))
                (expect (compiling
                         (lambda ()
                           (recovering (lambda () (stop (Requested (Generate-Input "k")))))))
                        (Err (Requested (Generate-Input "k"))))))

      ;; (f "λ" -7 1.5 #\a #t #u8(0 200)), with λ's two bytes of UTF-8.
      (define test-decode-syntax
        (lambda () (let ((loc (new Loc (file "recipe.sld") (line 3) (column 4)))
                         (bytes
                          (list->array
                           (list 0 7 1 1 102 3 2 206 187 2 2 45 55 2 3 49 46 53 4 97 6 7 2 0 200))))
                     (expect (syntax->string (decode-syntax bytes loc))
                             "(f \"λ\" -7 1.5 #\\a #t #u8(0 200))")
                     (expect (loc->string (syntax-loc (decode-syntax bytes loc))) "recipe.sld:3:4")
                     (expect
                      (compile-failure
                       (lambda () (decode-syntax (list->array (list 0 2 1 1 102)) loc)))
                      "recipe.sld:3:4: malformed generated syntax: it ends early")
                     (expect (compile-failure
                              (lambda () (decode-syntax (list->array (list 2 1 120)) loc)))
                             "recipe.sld:3:4: malformed generated syntax: the number x does not read as one"))))))
   (else)))
