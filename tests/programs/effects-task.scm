(import
 (snail core base)
 (snail core io)
 (only (snail core task) dispatch sleep))

;; A clause may wait before it resumes: its task waits, `resume` holding
;; the body's frames, and another task runs meanwhile.
(effect Ask ((ask (Fn I64 → I64))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (dispatch (lambda () (ok-or-panic (write-line out "another task ran"))))
  (let ((answer (handle Ask ((ask (lambda (x resume)
                                    (sleep 5)
                                    (resume (* x 2)))))
                  (+ (ask 1) (ask 20)))))
    (write-line out (string-append "answered " (repr answer)))))
