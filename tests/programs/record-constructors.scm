(import
 (snail core base)
 (snail core io))

(legacy-mutation)

;; ANCHOR: constructors
;; A record is an enum of one case named after it, so its name is its
;; constructor's: applied by position, built by label, or passed as the
;; function it is.
(record Point
  ((x I64)
   (y I64)))

(define (corner) (→ Point) (Point 3 4))

(define (labelled) (→ Point) (new Point (y 4) (x 3)))

(define (on-the-axis (xs (List I64))) (→ (List Point))
  (map (lambda (x) (Point x 0)) xs))

(define (made-by (make (Fn I64 I64 → Point))) (→ Point)
  (make 5 6))

;; Written out, the same declaration. Any case with fields is built by
;; label too.
(enum Size
  (Size ((width I64) (height I64))))

(enum Shape
  (Circle ((center Point) (radius I64)))
  (Empty))

(define (unit-circle) (→ Shape)
  (new Circle (radius 1) (center (Point 0 0))))
;; ANCHOR_END: constructors

(define (describe (point Point)) (→ String)
  (string-append (repr (● point x)) "," (repr (● point y))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (describe (corner))))
                (_ (write-line out (describe (labelled))))
                (_ (write-line out (string-join (map describe (on-the-axis (list 1 2))) " ")))
                (_ (write-line out (describe (made-by Point))))
                (_ (let ((size (Size 7 8)))
                     (set! (● size height) 9)
                     (write-line out (repr (+ (● size width) (● size height)))))))
    (match (unit-circle)
      ((Circle center radius) (write-line out (string-append (describe center) " " (repr radius))))
      ((Empty) (write-line out "empty")))))
