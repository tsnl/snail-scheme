(import
 (snail core base)
 (snail core io))

(define (overflow) (→ I64) (+ 9223372036854775807 1))

(define (multiply) (→ I64) (* 9223372036854775807 9223372036854775807))

(define (shift) (→ I64) (i64-shift-right/logical -1 1))

(define (real) (→ F64) (/ 1.0 10.0))

(define (single) (→ F32) (/ (ann 1.0 F32) (ann 10.0 F32)))

(define (zero) (→ F64) (ceiling -0.5))

(define (nan) (→ F64) (sqrt -1.0))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write out (overflow)))
                (_ (newline out))
                (_ (write out (multiply)))
                (_ (newline out))
                (_ (write out (shift)))
                (_ (newline out))
                (_ (write out (f64->bits (real))))
                (_ (newline out))
                (_ (write out (f32->bits (single))))
                (_ (newline out))
                (_ (write out (f64->bits (zero))))
                (_ (newline out))
                (_ (write out (= (nan) (nan)))))
    (newline out)))
