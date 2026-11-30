(import
 (snail core base)
 (snail core io)
 (snail shell wire))

(record Point
  ((x I64)
   (y I64))
  (deriving Serialize Deserialize))

(enum (Tree T)
  (Leaf)
  (Node ((left (Tree T)) (value T) (right (Tree T))))
  (deriving Serialize Deserialize))

(enum Shape
  (Circle ((center Point) (radius F64)))
  (Polygon ((points (List Point))))
  (deriving Serialize Deserialize))

(define (tree-sum (tree (Tree I64))) (→ I64)
  (match tree
    ((Leaf) 0)
    ((Node left value right) (+ (tree-sum left) (+ value (tree-sum right))))))

(define (tree) (→ (Tree I64)) (Node (Node (Leaf) 1 (Leaf)) 2 (Node (Leaf) 3 (Leaf))))

(define (bytes) (→ (Array U8)) (serialize (tree)))

(define (shapes)
  (→ (List Shape))
  (list (Circle (new Point (x 1) (y 2)) 0.5)
        (Polygon (list (new Point (x 0) (y 0)) (new Point (x 10) (y -4))))))

(define (copy) (→ (List Shape)) (! Suspend) (ann (deserialize (serialize (shapes))) (List Shape)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write out (array-length (bytes))))
                (_ (newline out))
                (_ (write out (tree-sum (ann (deserialize (bytes)) (Tree I64)))))
                (_ (newline out))
                (_ (match (copy)
                     ((Cons (Circle (Point x y) r)
                            (Cons (Polygon (Cons _ (Cons (Point px py) _))) _))
                      (result-let* ((_ (write out (list x y px py)))
                                    (_ (newline out))
                                    (_ (write out r)))
                        (newline out))) (_ (write-line out "mismatch"))))
                (_ (write-line out (ann (deserialize (serialize "héllo")) String)))
                (_ (write out (ann (deserialize (serialize (list -1 300 -70000))) (List I64)))))
    (newline out)))
