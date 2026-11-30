(import
 (snail core base)
 (snail core io))

(typeclass (Describe T)
  (declare (describe (value T)) (→ String)))

(instance (Describe I64)
  (define (describe (n I64)) (→ String)
    (string-append "int " (show n))))

(instance (Describe Bool)
  (define (describe (b Bool)) (→ String)
    (if b "true" "false")))

(instance (Describe (List T))
  (⊨ (Describe T))
  (define (describe (items (List T))) (→ String)

    (string-append "[" (string-append (string-join (map describe items) ", ") "]"))))

(instance (Describe (Option T))
  (⊨ (Describe T))
  (define (describe (value (Option T))) (→ String)
    (match value
      ((None) "nothing")
      ((Some x) (string-append "just " (describe x))))))

(define (describe-twice (value T)) (→ String) (∀ (T)) (⊨ (Describe T))
  (string-append (describe value) (string-append " / " (describe value))))

(define (sum (items (List T)) (zero T)) (→ T) (∀ (T)) (⊨ (Num T))
  (fold-left + zero items))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (write-line out (describe (list 1 2 3))))
                (_ (write-line out (describe (list (Some #t) (None)))))
                (_ (write-line out (describe-twice (list (list 1) (list)))))
                (_ (display out (sum (list 1 2 3) 0)))
                (_ (newline out))
                (_ (display out (sum (list 1.5 2.5) 0.0)))
                (_ (newline out))
                (_ (display out (max 3 9)))
                (_ (newline out)))
    (write-line out (show (< "apple" "banana")))))
