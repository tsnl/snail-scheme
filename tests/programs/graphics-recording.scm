;; A recording's entries: a large one comes back whole across its base64
;; lines, an empty one comes back empty, and a reader stops right after
;; the last entry it was asked for.
(import
 (snail core base)
 (snail core io)
 (snail shell graphics recording))

(record Cursor
  ((at I64)))
(record Written
  ((lines (List String))))

(define (recorded) (→ String)
  (let* ((w (new Written (lines (Nil))))
         (sink
          (new Output-Port (write-string (lambda (s) (set! (● w lines) (Cons s (● w lines)))))))
         (bytes (array-generate 24579 (lambda (i) (i32->u8 (i64->i32 (remainder i 251)))))))
    (write-entry! sink "resource" bytes)
    (write-entry! sink "frame" (array))
    (string-concatenate (reverse (● w lines)))))

(define (source (text String) (cursor Cursor)) (→ Input-Port)
  (let ((chars (string->utf32-array text)))
    (new Input-Port (read-char (lambda ()
                                 (let ((i (● cursor at)))
                                   (if (= i (array-length chars)) (None)
                                       (begin
                                         (set! (● cursor at) (+ i 1))
                                         (Some (array-ref chars i))))))))))

(define (main (out Output-Port)) (→ Unit)
  (let* ((text (recorded)) (cursor (new Cursor (at 0))) (in (source text cursor))
         (each (lambda ((e Entry)) (→ Unit)
                 (write-line out (string-append (● e kind) " " (show (array-length (● e bytes)))))
                 (when (string=? (● e kind) "resource")
                   (let ((b (● e bytes)))
                     (unless (= (u8->i32 (array-ref b 24578)) (i64->i32 (remainder 24578 251)))
                       (panic "lost recorded bytes")))))))
    (write-line out (show (read-entries! in (Some 0) each)))
    (write-line out (show (● cursor at)))
    (write-line out (show (read-entries! in (Some 1) each)))
    (write-line out (show (read-entries! in (None) each)))
    (write-line out (show (read-entries! in (Some 4) each)))))
