(import
 (snail core base)
 (snail core io)
 (snail shell task))

(define (child (out Standard-Output) (label String)) (→ (Result Unit Io-Error))
  (result-let* ((_ (write-line out (string-append label " starts"))))
    (yield)
    (result-let* ((_ (write-line out (string-append label " resumes"))))
      (sleep 1)
      (write-line out (string-append label " ends")))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (dispatch (lambda () (ok-or-panic (child out "first"))))
  (dispatch (lambda () (ok-or-panic (child out "second"))))
  (write-line out "main returns"))
