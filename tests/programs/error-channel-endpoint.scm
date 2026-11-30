(import
 (snail core base)
 (snail runtime channel))

(define (replace-sender! (a (Channel I64)) (b (Channel I64))) (→ Unit)
  (set! (● a sender) (channel-sender b)))

(define (main) (→ Unit) (unit))
