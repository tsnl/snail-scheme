(import
 (snail core base)
 (snail runtime channel))

(define (read-without-wait (stream (Stream I64))) (→ (Option I64)) (! IO)
  (stream-next stream))

(define (main) (→ Unit) (unit))
