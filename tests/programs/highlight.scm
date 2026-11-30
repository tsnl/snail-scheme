;; Highlighting by the reader's own lexical rules. Each sample is printed
;; with its tokens, as `class:"text"`, after a check that they tile it: each
;; starts where the one before ended, none is empty, and together they are
;; the sample. Where the reader accepts a sample, what it reads follows,
;; which the classes agree with: the reader skips comments and whitespace,
;; and reads a name, string or character where they are.
(import
 (snail core base)
 (snail core io)
 (snail shell highlight)
 (only (snail shell compiler read)
       read-text
       syntax->string
       compiling
       Failed
       Requested
       diagnostics->string))

;; ---- Printing ----

(define (quoted (text String)) (→ String)
  (string-append "\""
                 (string-concatenate (map (lambda (c)
                                            (cond ((= c #\") "\\\"")
                                                  ((= c #\\) "\\\\")
                                                  ((= c #\newline) "\\n")
                                                  (else (list->string (list c)))))
                                          (string->list text)))
                 "\""))

(define (token-text (chars (Array Char)) (token Token)) (→ String)
  (utf32-array->string (subarray chars (● token start) (● token end))))

(define (tiles? (tokens (List Token)) (index I64) (end I64)) (→ Bool)
  (match tokens
    ((Cons token rest)
     (and (= (● token start) index)
          (< index (● token end))
          (tiles? rest (● token end) end)))
    ((Nil) (= index end))))

(define (show-tokens (out Standard-Output) (text String)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let* ((chars (string->utf32-array text)) (tokens (highlight-tokens text)))
    (unless (and (tiles? tokens 0 (array-length chars))
                 (=
                  (string-concatenate (map (lambda (token) (token-text chars token)) tokens))
                  text))
      (panic (string-append "the tokens do not tile " (quoted text))))
    (result-let* ((_ (write-line out (quoted text))))
      (write-line out (string-append "  "
                                     (string-join (map (lambda (token)
                                                         (string-append (class-name (● token class))
                                                                        ":"
                                                                        (quoted
                                                                         (token-text chars token))))
                                                       tokens)
                                                  " "))))))

(define (show-reading (out Standard-Output) (text String)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (show-tokens out text)))
    (write-line out (string-append "  read: " (reading text)))))

;; The forms the reader makes of `text`, or the error it stops with.
(define (reading (text String)) (→ String) (! IO Suspend)
  (match (compiling (lambda () (read-text text "sample.sld")))
    ((Ok forms) (string-join (map syntax->string forms) " "))
    ((Err (Failed diagnostics)) (diagnostics->string diagnostics))
    ((Err (Requested _)) "the reader asked for an input")))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  ;; ---- Samples ----
  ;; A definition's name, a comment, a number and the core forms.
  (result-let* ((_ (show-reading out "(define (twice (x I64)) (→ I64) ; doubles\n  (* 2 x))"))
                (_ (show-reading out "(define label (→ String) \"label\")"))
                (_ (show-reading out
                                 "(define (adder (n I64)) (→ (Fn I64 → I64)) (lambda (x) (+ n x)))"))
                (_ (show-reading out
                                 "(record Point ((x F64)) (deriving Show)) (match p ((Point x) x) (_ 0))"))
                (_ (show-reading out
                                 "(define asking (make-prompt)) (with-prompt asking body (lambda (value resume) (resume 1)))"))
                ;; Block comments nest.
                (_ (show-reading out "#| outer #| inner |# still outer |#x"))
                ;; Escapes stay inside their string; `#\` takes the character after it,
                ;; whatever it is.
                (_ (show-reading out
                                 "\"line\\n quote\\\" slash\\\\ \\x41;\" #\\( #\\space #\\x41 #\\)"))
                ;; Byte arrays, quotes, booleans and numbers; `+x` is a name.
                (_ (show-reading out "#u8(0 255) 'x '(a b) #t #false 1.5e3 -7 +x"))
                ;; `#;` comments out the datum after it, and two of them two data. A
                ;; commented list runs to its own closing bracket, past the comments, the
                ;; strings and the `#;` inside it.
                (_ (show-reading out "#;(skip me) kept #; #; a 'b c"))
                (_ (show-reading out "(f #;(a ; note\n #;b \"(\" c) d)"))
                ;; A delimiter ends a token wherever it is: the quote mark in `x'y`, the
                ;; string after `"s"`, and the comment after `a`.
                (_ (show-reading out "(x'y \"s\"t #\\) a;b\n[c])"))
                ;; What the reader rejects still classifies.
                (_ (show-tokens out ". #foo (a) ]"))
                (_ (show-tokens out "\"unterminated\n(still a string"))
                (_ (show-tokens out "#| unterminated"))
                (_ (show-tokens out "(#; )")))
    (Ok (unit))))
