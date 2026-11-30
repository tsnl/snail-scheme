(import
 (snail core base)
 (snail core io))

;; Two class parameters, chosen together.
(typeclass (Convert A B)
  (declare (convert (value A)) (→ B)))

(instance (Convert I64 String)
  (define (convert (n I64)) (→ String)
    (string-append "#" (repr n))))

(instance (Convert I64 F64)
  (define (convert (n I64)) (→ F64)
    (i64->f64 n)))

;; A method with a type variable of its own.
(typeclass (Collection C)
  (declare (collect (left C) (right (Fn I64 → A))) (→ (List A)) (∀ (A))))

(record Range
  ((start I64)
   (end I64)))

(instance (Collection Range)
  (define (collect (range Range) (f (Fn I64 → A))) (→ (List A)) (∀ (A))
    (map f
         (map (lambda (i) (+ i (● range start)))
              (iota (- (● range end) (● range start)))))))

;; A generic function whose requirements pass evidence on.
(define (describe-all (collection C)) (→ (List String)) (∀ (C)) (⊨ (Collection C))
  (collect collection (lambda (n) (ann (convert n) String))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (ann (convert 5) String)))
                (_ (write out (* 2.0 (ann (convert 5) F64))))
                (_ (newline out))
                (_ (write out (collect (new Range (start 3) (end 6)) (lambda (n) (* n n)))))
                (_ (newline out))
                (_ (write out (describe-all (new Range (start 1) (end 4))))))
    (newline out)))
