(import
 (snail core base)
 (snail core io))

;; A large lazy computation uses ordinary runtime loops, not expanded graph code.
(define (total) (→ I64) (fold-left + 0 (iota 20000)))
(define (small) (→ (List I64)) (iota 170))
(define (copied) (→ (Array I64)) (array-copy (array-generate 511 (lambda (index) index))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (repr (total))))
                (_ (write-line out (repr (length (small))))))
    (write-line out (repr (array-ref (copied) 510)))))
