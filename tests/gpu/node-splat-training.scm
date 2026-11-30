(import
 (snail core base)
 (snail core io)
 (snail shell gpu)
 (gpu-test splat-train))

(legacy-mutation)

(define (main (host Host) (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((gpu (host-gpu host)))
    (request-device gpu)
    (ok-or-panic (splat-checks gpu out))
    (ok-or-panic (training-checks gpu out))
    (work-done gpu))
  (Ok (unit)))
