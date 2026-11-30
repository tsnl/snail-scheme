(import
 (snail core base)
 (snail core io))

;; ANCHOR: eq
;; Equality is the class `Eq`, which a record or an enum derives: two
;; values are equal when they are the same case and their fields are equal.
(record Point
  ((x I64)
   (y I64))
  (deriving Eq))

(enum Shape
  (Circle ((center Point) (radius I64)))
  (Segment ((from Point) (to Point)))
  (Empty)
  (deriving Eq))

(record (Tagged T)
  ((tag String)
   (value T))
  (deriving Eq))
;; ANCHOR_END: eq

(define (say (out Standard-Output) (equal Bool)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (write-line out (if equal "equal" "different")))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (say out (= (Point 1 2) (Point 1 2))))
                (_ (say out (= (Point 1 2) (Point 2 1))))
                (_ (say out (= (Circle (Point 0 0) 1) (Circle (Point 0 0) 1))))
                (_ (say out (= (Circle (Point 0 0) 1) (Segment (Point 0 0) (Point 0 0)))))
                (_ (say out (= (Empty) (Empty))))
                (_ (say out (= (Tagged "a" (Some 1)) (Tagged "a" (Some 1)))))
                (_ (say out (= (Tagged "a" (list 1 2)) (Tagged "a" (list 1 3)))))
                (_ (say out (member? (Point 3 4) (list (Point 1 2) (Point 3 4))))))
    (say out (= (Pair "k" (ann (Ok 1) (Result I64 String))) (Pair "k" (Ok 1))))))
