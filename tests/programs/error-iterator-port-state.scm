(import
 (snail core base)
 (snail core io)
 (snail runtime channel))

(immutable-data)

(define (lines (port Byte-Writer)) (→ (Iterator String))
  (unfold-iterator 0 (lambda (i) (Some (Pair (written-text port) (+ i 1))))))

(define (main) (→ Unit) (unit))
