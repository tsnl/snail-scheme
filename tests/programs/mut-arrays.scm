;; A `Mut-Array` is a fixed count of mutable slots: of bytes, packed as
;; an Array of bytes is and read back unsigned, or of any value, such as
;; a record. A copy within one array may overlap, and copying converts
;; each way: a write after either conversion shows only on its own side.
(import
 (snail core base)
 (snail core io))

(record Point
  ((x I64)
   (y I64))
  (deriving Repr))

(define (bytes) (→ (Array I32)) (! Mut)
  (let ((cells (make-mut-array 5 (i32->u8 0))))
    (mut-array-set! cells 0 (i32->u8 255))
    (mut-array-set! cells 1 (i32->u8 256))
    (mut-array-set! cells 2 (i32->u8 7))
    (array-map u8->i32 (mut-array->array cells))))

(define (overlapping) (→ (Array I64)) (! Mut)
  (let ((cells (array->mut-array (array 1 2 3 4 5))))
    (mut-array-copy! cells 1 cells 0 4)
    (mut-array-copy! cells 0 cells 1 2)
    (mut-array->array cells)))

(define (points) (→ (Array Point)) (! Mut)
  (let ((cells (make-mut-array 2 (Point 0 0))))
    (mut-array-set! cells 1 (Point 3 4))
    (mut-array-set! cells 0 (Point (● (mut-array-ref cells 1) y) (mut-array-length cells)))
    (mut-array->array cells)))

(define (copies) (→ (List (Array I64))) (! Mut)
  (let* ((frozen (array 1 2 3)) (thawed (array->mut-array frozen)))
    (mut-array-set! thawed 0 100)
    (let ((snapshot (mut-array->array thawed)))
      (mut-array-set! thawed 1 200)
      (list frozen snapshot (mut-array->array thawed)))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Mut Suspend)
  (result-let* ((_ (write-line out (repr (bytes))))
                (_ (write-line out (repr (overlapping))))
                (_ (write-line out (repr (points)))))
    (write-line out (repr (copies)))))
