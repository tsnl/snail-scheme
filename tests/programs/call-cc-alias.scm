(import
 (snail core base))

(enum Parcel
  (Delivered ((alias (Resume Parcel)))))

(define (reuse) (→ Unit) (! Suspend)
  (match (call/cc (lambda (token) (resume token (Delivered token))))
    ((Delivered alias) (absurd (resume alias (Delivered alias))))))

(expose reuse "reuse")

(define (main) (→ Unit) (! Suspend) (reuse))
