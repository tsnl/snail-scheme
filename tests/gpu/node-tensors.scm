(import
 (snail core base)
 (snail core io)
 (snail shell gpu)
 (gpu-test tensor))

(define (main (host Host) (out Standard-Output)) (→ (Result Unit Io-Error))
  (let ((gpu (host-gpu host)))
    (request-device gpu)
    (ok-or-panic (tensor-checks gpu out))
    (ok-or-panic (half-checks gpu out))
    (work-done gpu))
  (Ok (unit)))
