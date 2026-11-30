(define-library (sample legacy-writer)
  (export update!)
  (import
   (snail core base))
  (begin
    (define (update! (a (Array T)) (v T)) (→ Unit) (∀ (T))
      (array-set! a 0 v))))
