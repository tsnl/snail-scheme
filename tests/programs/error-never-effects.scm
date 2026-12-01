(import
 (snail core base)
 (snail core io))

;; A clause runs where its `handle` is, so it may perform only what the
;; `handle`'s context allows, even for an operation that answers Never.
(effect Stop ((stop (Fn String → Never))))

(define (missing (out Standard-Output)) (→ I64)
  (handle Stop ((stop (lambda (why resume) (ok-or-panic (write-line out why)) 0)))
    (absurd (stop "stopped"))))

(define (main) (→ Unit) (unit))
