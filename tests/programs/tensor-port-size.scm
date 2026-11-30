;; A port larger than the device binds is refused where it is lowered,
;; naming it: WebGPU would make its buffer invalid, and every pass binding
;; it, so that every sink read zeros. The recorded device binds 128 MiB.
(import
 (snail core base)
 (only (snail shell gpu) with-recorded-gpu)
 (only (snail shell tensor) Float param scalar)
 (snail shell tensor lower))

(legacy-mutation)

(define (main) (→ Unit) (! IO Suspend)
  (with-recorded-gpu
   (lambda (gpu)
     (lower gpu "large" (list (* (param "x" (list 40000000) (Float)) (scalar 2.0))) (Nil))
     (unit)))
  (unit))
