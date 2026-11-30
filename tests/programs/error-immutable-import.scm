(import
 (snail core base)
 (sample legacy-writer))

(immutable-data)

(define (apply-update (writer (Fn (Array I64) I64 → Unit))) (→ Unit)
  (writer (array 0) 12))

(define (main) (→ Unit)
  (apply-update update!))
