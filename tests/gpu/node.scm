;; Render and read back textures and buffers on Node's device, wgpu's.
(import
 (snail core base)
 (snail core io)
 (snail shell resource)
 (snail shell gpu)
 (gpu-test device))

(legacy-mutation)

(define (main (resources Host-Resources) (host Host) (out Standard-Output))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (let* ((gpu (host-gpu host)) (info (request-device gpu)))
    (result-let* ((_ (write-line out
                                 (string-append "format: " (texture-format-name (● info format)))))
                  (_ (device-checks gpu out resources)))
      (work-done gpu)
      (Ok (unit)))))
