;; A free buffer serves any port it holds: a's buffer, free once b has
;; copied half of a, takes c, half its size, so the scratch is a's and
;; b's alone. Taken only at its own size, it left c a buffer of its own.
(import
 (snail core base)
 (snail core io)
 (only (snail shell gpu) with-recorded-gpu)
 (only (snail shell tensor) Float param copy narrow exp)
 (snail shell tensor lower))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 1000) (Float)))
         (a (exp x))
         (b (copy (narrow a 0 0 500)))
         (c (exp b))
         (program (● (with-recorded-gpu (lambda (gpu) (lower gpu "fit" (list c) (Nil)))) first)))
    (write-line out
                (string-join (map (lambda (m) (string-append (● m first) ": " (repr (● m second))))
                                  (program-memory program))
                             ", "))))
