(import
 (snail core base)
 (snail core io))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (display out (list "my string input")))
