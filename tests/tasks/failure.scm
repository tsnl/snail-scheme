(import
 (snail core base)
 (snail core io)
 (snail core task))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO)
  (dispatch (lambda () (panic "child failed")))
  (dispatch (lambda () (yield) (ok-or-panic (write-line out "survived"))))
  (Ok (unit)))
