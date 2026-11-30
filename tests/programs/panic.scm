(import
 (snail core base)
 (snail core io))

(define (head (items (List T))) (→ T) (∀ (T))
  (match items
    ((Cons item _) item)
    ((Nil) (panic "head of an empty list"))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out "start")))
    (write out (head (ann (Nil) (List I64))))))
