(import
 (snail core base)
 (snail core io))

(record Presented
  ())

(instance (Show Presented)
  (define (show (value Presented)) (→ String)
    "presentation"))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (write out (new Presented)))
