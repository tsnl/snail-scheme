(import
 (snail core base)
 (snail core io)
 (snail shell gpu)
 (gpu-test tensor))

(legacy-mutation)

(define (main (host Host) (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((gpu (host-gpu host)))
    (request-device gpu)
    (ok-or-panic (tensor-checks gpu out))
    (work-done gpu))
  (Ok (unit)))
