;; Libraries a program generates: squares computed when the library is
;; built, a PNG's bytes embedded as a byte array literal, and the length of
;; a file the producer linked.
(import
 (snail core base)
 (snail core io)
 (sample table)
 (sample blob))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (define bytes (pixel))
  (result-let* ((_ (write out (squares)))
                (_ (newline out))
                (_ (display out (array-length bytes)))
                (_ (newline out))
                (_ (display out
                            (string-join
                             (map (lambda (index) (show (u8->i32 (array-ref bytes index))))
                                  (iota 8))
                             " "))) (_ (newline out)) (_ (display out (greeting-length))))
    (newline out)))
