;; A custom adjoint that omits an argument must fail before zip drops it.
(import
 (snail core base)
 (snail shell tensor)
 (snail shell tensor grad))

(define (main) (→ Unit)
  (let* ((x (param "x" (Nil) (Float)))
         (y (param "y" (Nil) (Float)))
         (c (new Custom (name "broken") (kernels (Nil))
                 (adjoint (lambda (args outs) (list (Some (scalar 1.0)))))))
         (ports (custom c (list x y) (list (new Port (name "out") (shape (Nil)) (etype (Float)))))))
    (grad (list-ref ports 0) (list y))
    (unit)))
