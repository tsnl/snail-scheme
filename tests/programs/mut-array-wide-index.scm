;; A Mut-Array checks a write's index at its full 64-bit width: 2^32
;; would wrap to 0 as a Wasm index, and traps instead of writing slot 0.
(import
 (snail core base)
 (snail core io))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Mut Suspend)
  (let ((cells (make-mut-array 1 1)))
    (result-let* ((_ (write-line out "before")))
      (mut-array-set! cells 4294967296 2)
      (write out (mut-array-ref cells 0)))))
