(import
 (snail core base)
 (snail core io)
 (only (snail core task) dispatch sleep)
 (only (snail runtime channel) generator next))

(effect Reading ((read-number (Fn → I64))))
(effect Offset ((offset (Fn → I64))))

(define (pull (source (Fn → (Option I64) ! IO Suspend Reading)) (number I64))
  (→ (Option I64)) (! IO Suspend)
  (handle Reading ((read-number (lambda () number))) (next source)))

(define (checked (value (Option I64)) (expected I64)) (→ Unit)
  (match value
    ((Some item) (unless (= item expected) (panic "wrong generated item")))
    ((None) (panic "early end"))))

(define (done (value (Option I64))) (→ Unit)
  (match value ((Some _) (panic "expected end")) ((None) (unit))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((a (generator (lambda (give)
                        (handle Offset ((offset (lambda () 2)))
                                (give (+ (offset) (read-number)))
                                (sleep 12)
                                (give (+ (offset) (read-number)))))))
        (b (generator (lambda (give) (give 3) (give 4)))))
    (checked (pull a 10) 12)
    (checked (next b) 3)
    (dispatch (lambda () (ok-or-panic (write-line out "another task ran during the pull"))))
    (checked (pull a 20) 22)
    (checked (next b) 4)
    (done (pull a 30))
    (done (next b))
    (done (pull a 40))
    (write-line out "12 3 22 4 end end")))
