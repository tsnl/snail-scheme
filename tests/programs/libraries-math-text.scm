(import
 (snail core base)
 (snail core io)
 (snail shell math)
 (snail shell text))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write out (round (* 1000.0 (sin (/ pi 2.0))))))
                (_ (newline out))
                (_ (write-line out (string-upcase "Hello λ")))
                (_ (write out (char-unicode-alphabetic? #\λ))))
    (newline out)))
