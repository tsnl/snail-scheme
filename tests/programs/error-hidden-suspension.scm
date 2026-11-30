(import
 (snail core base)
 (snail core task))

(define (hidden (callback (Fn → Unit ! Suspend))) (→ Unit)
  (callback))

(define (main) (→ Unit) (hidden yield))
