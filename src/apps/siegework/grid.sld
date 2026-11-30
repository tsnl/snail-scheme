;; The map grid: cells, distances, the cells a straight line crosses, the
;; fewest closed cells joining two places, and breadth-first distance
;; fields.
(define-library (apps siegework grid)
  (export
   map-size
   Cell
   cell=?
   cell-index
   index-cell
   in-bounds?
   distance-squared
   manhattan
   within?
   integer-sqrt
   neighbors
   line-cells
   crossing-path
   distance-field)
  (import
   (snail core base)
   (snail shell wire))
  (begin

    ;; ---- Cells ----

    (define map-size (→ I64) 80)

    (record Cell
      ((x I64)
       (y I64))
      (deriving Serialize Deserialize))

    (define (cell=? (a Cell) (b Cell)) (→ Bool)
      (and (= (● a x) (● b x)) (= (● a y) (● b y))))

    (define (cell-index (cell Cell)) (→ I64)
      (+ (● cell x) (* map-size (● cell y))))

    (define (index-cell (index I64)) (→ Cell)
      (new Cell (x (remainder index map-size)) (y (quotient index map-size))))

    (define (in-bounds? (cell Cell)) (→ Bool)
      (and (<= 0 (● cell x))
           (< (● cell x) map-size)
           (<= 0 (● cell y))
           (< (● cell y) map-size)))

    (define (distance-squared (a Cell) (b Cell)) (→ I64)
      (let ((dx (- (● a x) (● b x))) (dy (- (● a y) (● b y))))
        (+ (* dx dx) (* dy dy))))

    (define (manhattan (a Cell) (b Cell)) (→ I64)
      (+ (abs (- (● a x) (● b x))) (abs (- (● a y) (● b y)))))

    ;; Within a circle of `radius` cells around `center`.
    (define (within? (cell Cell) (center Cell) (radius I64)) (→ Bool)
      (<= (distance-squared cell center) (* radius radius)))

    ;; The largest integer whose square is at most `square`, by Newton's
    ;; iteration from above.
    (define (integer-sqrt (square I64)) (→ I64)
      (if (= square 0)
          0
          (let loop ((guess square))
            (let ((next (quotient (+ guess (quotient square guess)) 2)))
              (if (>= next guess) guess (loop next))))))

    ;; East, west, south, north: a fixed order, so ties break the same way.
    (define (neighbors (cell Cell)) (→ (List Cell))
      (let ((x (● cell x)) (y (● cell y)))
        (filter in-bounds?
                (list (new Cell (x (+ x 1)) (y y))
                      (new Cell (x (- x 1)) (y y))
                      (new Cell (x x) (y (+ y 1)))
                      (new Cell (x x) (y (- y 1)))))))

    ;; ---- Straight lines ----

    ;; Every cell the segment between two cell centers touches, from `a` to
    ;; `b`. In half-cell units the next vertical grid line is `nx` away along
    ;; x and the next horizontal one `ny` along y, so the segment meets the
    ;; horizontal line first exactly when `ny * dx < nx * dy`. A segment
    ;; along an axis never meets the other kind of line, and one through a
    ;; corner touches both side cells, so nothing is seen or wired diagonally
    ;; between two rocks.
    (define (line-cells (a Cell) (b Cell)) (→ (List Cell))
      (let ((dx (abs (- (● b x) (● a x)))) (dy (abs (- (● b y) (● a y))))
            (sx (if (< (● a x) (● b x)) 1 -1)) (sy (if (< (● a y) (● b y)) 1 -1)))
        (let walk ((x (● a x)) (y (● a y)) (nx 1) (ny 1) (cells (Nil)))
          (let ((cells (Cons (new Cell (x x) (y y)) cells)) (order (- (* ny dx) (* nx dy))))
            (cond ((and (= x (● b x)) (= y (● b y))) (reverse cells))
                  ((< order 0) (walk x (+ y sy) nx (+ ny 2) cells))
                  ((> order 0) (walk (+ x sx) y (+ nx 2) ny cells))
                  (else (walk (+ x sx)
                              (+ y sy)
                              (+ nx 2)
                              (+ ny 2)
                              (Cons (new Cell (x x) (y (+ y sy)))
                                    (Cons (new Cell (x (+ x sx)) (y y)) cells)))))))))

    ;; ---- Passes ----

    ;; Round k reaches every cell whose best path crosses k closed cells.
    ;; Neighbors go on the front of the current or following round. Prepending
    ;; them in reverse preserves the east, west, south, north tie order.
    (define (crossing-parents (open (Array Bool)) (goals (List Cell)) (target I64)) (→ (Array I64))
      (let visit ((current goals) (next (Nil)) (edges goals) (parent -1)
                  (from (make-array (* map-size map-size) -1)))
        (match edges
          ((Cons cell rest)
           (let ((at (cell-index cell)))
             (cond ((< parent 0) (visit current next rest parent (array-set from at at)))
                   ((>= (array-ref from at) 0) (visit current next rest parent from))
                   ((array-ref open at)
                    (visit (Cons cell current) next rest parent (array-set from at parent)))
                   (else (visit current (Cons cell next) rest parent (array-set from at parent))))))
          ((Nil)
           (match current
             ((Cons cell rest)
              (let ((at (cell-index cell)))
                (if (= at target) from
                    (visit rest next (reverse (neighbors cell)) at from))))
             ((Nil) (if (null? next) from (visit next (Nil) (Nil) parent from))))))))

    ;; Opening exactly these cells joins start to a goal. Each seed is
    ;; its own parent. A search with no goals has no path.
    (define (crossing-path (open (Array Bool)) (goals (List Cell)) (start Cell)) (→ (List Cell))
      (let* ((at (cell-index start)) (from (crossing-parents open goals at)))
        (if (< (array-ref from at) 0) (Nil)
            (let back ((at at) (closed (Nil)))
              (let ((parent (array-ref from at))
                    (closed (if (array-ref open at) closed (Cons (index-cell at) closed))))
                (if (= parent at) closed (back parent closed)))))))

    ;; ---- Distance fields ----

    (define (open-neighbors (open (Array Bool)) (at I64) (next (List I64))) (→ (List I64))
      (define (add (index I64) (inside Bool) (rest (List I64))) (→ (List I64))
        (if (and inside (array-ref open index)) (Cons index rest) rest))
      (let ((x (remainder at map-size)))
        (add (+ at 1) (< (+ x 1) map-size)
             (add (- at 1) (> x 0)
                  (add (+ at map-size) (< (+ at map-size) (array-length open))
                       (add (- at map-size) (>= at map-size) next))))))

    ;; Every cell in a frontier has the same distance. A goal can be on
    ;; closed ground. Each visited cell adds its open neighbors once.
    (define (distance-field (open (Array Bool)) (goals (List Cell))) (→ (Array I64))
      (let visit ((frontier (map cell-index goals)) (next (Nil)) (steps 0)
                  (distance (make-array (* map-size map-size) -1)))
        (match frontier
          ((Nil) (if (null? next) distance (visit next (Nil) (+ steps 1) distance)))
          ((Cons at rest)
           (if (>= (array-ref distance at) 0) (visit rest next steps distance)
               (visit rest (open-neighbors open at next) steps (array-set distance at steps)))))))))
