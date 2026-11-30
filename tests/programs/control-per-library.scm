(import
 (snail core base)
 (snail core io)
 (control catch)
 (control search))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  ;; The suspension leaves `signal-negative`'s library, crosses this
  ;; program, and is caught in `first-signal`'s; `all-signals` resumes it
  ;; there.
  (result-let* ((_ (write out (first-signal (lambda () (signal-negative out (list 1 2 -3 4))))))
                (_ (newline out))
                (_ (write out (first-signal (lambda () (signal-negative out (list 5))))))
                (_ (newline out))
                (_ (result-for-each (lambda (value)
                                      (result-let* ((_ (write out value)))
                                        (newline out)))
                                    (all-signals
                                     (lambda () (signal-negative out (list 6 -7 8 -9)))))))
    (Ok (unit))))
