(import
 (snail core base)
 (snail core io))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (let ((boxed
                          (Any (let ((number 40)) (ann (lambda (x) (+ number x)) (Fn I64 → I64))))))
                     (result-let* ((_ (match (downcast (Fn I64 → I64) boxed)
                                        ((Some f) (result-let* ((_ (display out (f 2))))
                                                    (newline out)))
                                        ((None) (result-let* ((_ (display out 0)))
                                                  (newline out))))))
                       (match (downcast (Fn I64 → I64) boxed)
                         ((Some f) (result-let* ((_ (display out (f 3))))
                                     (newline out))) ((None) (result-let* ((_ (display out 0)))
                                                               (newline out))))))))
    (Ok (unit))))
