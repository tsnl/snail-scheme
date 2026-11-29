(import
 (snail core base)
 (snail core io))

(record Presented
  ())

(instance (Show Presented)
  (define (show (value Presented)) (→ String)
    "presentation"))

(define (main (out Output-Port)) (→ Unit)
  (write out (new Presented))
  (unit))
