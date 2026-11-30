;; An update of the right byte length can still have the wrong element type.
(import
 (snail core base)
 (only (snail shell gpu) with-recorded-gpu)
 (snail shell tensor)
 (snail shell tensor lower))

(legacy-mutation)

(define (main) (→ Unit) (! IO Suspend)
  (with-recorded-gpu
   (lambda (gpu)
     (lower gpu
            "update"
            (Nil)
            (list
             (Pair (param "counter" (Nil) (Signed)) (scalar 1.0))))
     (unit)))
  (unit))
