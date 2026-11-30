(import
 (snail core base)
 (snail shell tensor)
 (snail shell tensor adam))

(define (main) (→ Unit)
  (let ((w (param "w" (list 2) (Float))))
    (adam-updates "adam" (adam 0.9 0.999 1e-8)
                  (list (new Trained (param w) (grad (scalar 1.0)) (rate (scalar 0.01)))))
    (unit)))
