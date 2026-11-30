(import
 (snail core base)
 (snail core io)
 (snail shell gpu)
 (gpu-test tensor))

(define (main (host Host) (out Standard-Output)) (→ (Result Unit Io-Error))
  (let ((gpu (host-gpu host)))
    ((● gpu request-device))
    (ok-or-panic (tensor-checks gpu out))
    ((● gpu work-done)))
  (Ok (unit)))
