(import
 (snail core base)
 (only (snail shell graphics splat-train) ssim)
 (snail shell tensor)
 (snail shell tensor grad))

(define (main) (→ Unit)
  (let* ((x (param "x" (list 2 2 1) (Float)))
         (y (param "y" (shape-of x) (Float)))
         (first (grad (mean (ssim x y)) (list x))))
    (grad (sum-all (list-ref first 0)) (list x))
    (unit)))
