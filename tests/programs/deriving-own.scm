(import
 (snail core base)
 (snail core io))

;; ANCHOR: own
;; A class offers deriving by defining `derive-CLASS` beside itself. A use
;; is handed the declaration: its keyword, its head, and each case with
;; its fields.
(typeclass (Counted T)
  (declare (field-count (value T)) (→ I64)))

(define-syntax derive-counted
  (syntax-rules ()
    ((_ keyword (name param ...) (case text (field label label-text type) ...) ...)
     (instance (Counted (name param ...))
       (define field-count
         (lambda (value)
           (match value
             ((case field ...) (length (list label-text ...))) ...)))))))

(record Point
  ((x I64)
   (y I64))
  (deriving Counted))

(enum Shape
  (Circle ((radius F64)))
  (Empty)
  (deriving Counted))
;; ANCHOR_END: own

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (write-line out (show (field-count (new Point (x 1) (y 2))))))
                (_ (write-line out (show (field-count (Circle 1.0))))))
    (write-line out (show (field-count (Empty))))))
