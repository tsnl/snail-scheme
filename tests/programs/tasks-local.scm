(import
 (snail core base)
 (snail core io)
 (snail core task))

(legacy-mutation)

(record Task-Value
  ((value I64)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO)
  (let ((cell (new Task-Value (value 0))))
    (dispatch
     (lambda ()
       (set! (● cell value) 42)
       (yield)
       (ok-or-panic (write out (● cell value)))
       (ok-or-panic (newline out)))))
  (Ok (unit)))
