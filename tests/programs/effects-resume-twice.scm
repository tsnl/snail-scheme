(import
 (snail core base)
 (snail core io))

;; `resume` runs the rest of the body at most once. It is an ordinary
;; function to the checker, so a clause may call it twice, as this one
;; does, and the second call panics.
(effect Choose ((choose (Fn → Bool))))

(define (both (out Standard-Output)) (→ (List Bool)) (! IO Suspend)
  (handle Choose ((choose (lambda (resume)
                            (let ((first (resume #t)))
                              (ok-or-panic (write-line out "resumed once"))
                              (append first (resume #f))))))
    (list (choose))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (both out)
  (write-line out "not reached"))
