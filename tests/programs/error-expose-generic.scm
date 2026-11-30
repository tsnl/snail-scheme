(import
 (snail core base))

;; The host passes values of concrete types, so a generic function has no
;; one entry to expose.
(define (identity (value T)) (→ T) (∀ (T)) value)
(expose identity "identity")
