;; A copy checks its count at its full 64-bit width: 2^32 + 1 would wrap
;; to 1 as a Wasm length, and traps instead of copying one slot.
(import
 (snail core base)
 (snail core io))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Mut Suspend)
  (let ((cells (make-mut-array 2 1)))
    (result-let* ((_ (write-line out "before")))
      (mut-array-copy! cells 0 cells 1 4294967297)
      (write out (mut-array-ref cells 0)))))
