(import
 (snail core base))

(effect Ask ((ask (Fn I64 → I64))))

(define (apply-pure (f (Fn I64 → I64)) (x I64)) (→ I64) (f x))

(define (asking (x I64)) (→ I64) (! Ask) (ask x))

;; A function that asks does not fit a parameter that allows nothing: the
;; argument is refused.
(define (named) (→ I64) (! Ask)
  (apply-pure asking 1))

(define (bound) (→ I64) (! Ask)
  (let ((f (lambda (x) (ask x))))
    (apply-pure f 1)))

;; A lambda written as the argument takes the parameter's row, so the
;; call in it that asks is refused.
(define (written) (→ I64) (! Ask)
  (apply-pure (lambda (x) (ask x)) 1))

(define (main) (→ Unit) (unit))
