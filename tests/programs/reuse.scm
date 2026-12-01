(import
 (snail core base)
 (only (snail runtime channel) generator next)
 (snail core io))

(record Coordinates
  ((x I64)
   (y I64)))

;; Both fields must read the old coordinates before either store.
(define (swapped) (→ Coordinates)
  (let loop ((i 0) (p (Coordinates 7 19)))
    (if (= i 3) p (loop (+ i 1) (Coordinates (● p y) (● p x))))))

;; The initial array belongs to the caller.
(define (shared (a (Array I64))) (→ I64)
  (let loop ((i 0) (v a))
    (if (= i 4) (array-ref v 0) (loop (+ i 1) (array-set v 0 i)))))

;; The last argument reads the previous iteration's array.
(define (later-operand) (→ I64)
  (let loop ((i 1) (v (make-array 1 0)) (sum 0))
    (if (= i 5) sum (loop (+ i 1) (array-set v 0 i) (+ sum (array-ref v 0))))))

;; The callback returns a previous version after the loop has updated it.
(define (saved-version) (→ I64)
  (let loop ((i 0) (v (make-array 1 17)) (saved (lambda () -1)))
    (if (= i 4) (saved)
        (loop (+ i 1) (array-set v 0 (+ i 20))
              (if (= i 0) (lambda () (array-ref v 0)) saved)))))

(define (suspended-version) (→ I64) (! IO Suspend)
  (let ((versions (generator (lambda (give)
                               (let loop ((i 0) (v (make-array 1 31)))
                                 (if (= i 3) (give v)
                                     (begin (when (= i 0) (give v))
                                            (loop (+ i 1) (array-set v 0 i)))))))))
    (match (next versions)
      ((Some first) (match (next versions)
                      ((Some last) (+ (array-ref first 0) (array-ref last 0)))
                      (_ (panic "missing last version"))))
      (_ (panic "missing first version")))))

(define (overlapping-range) (→ I64)
  (let* ((original (list->array (list 1 2 3 4)))
         (moved (array-replace-range original 1 original 0 3)))
    (+ (* 10 (array-ref original 3)) (array-ref moved 3))))

;; Both ranges belong to the private loop array. The overlapping move reads
;; all its source elements before their destinations overwrite them.
(define (private-overlap) (→ I64)
  (let loop ((i 0) (v (make-array 4 0)))
    (cond ((< i 4) (loop (+ i 1) (array-set v i (+ i 1))))
          ((= i 4) (loop (+ i 1) (array-replace-range v 1 v 0 3)))
          (else (array-ref v 3)))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let* ((p (swapped)) (a (make-array 1 42)) (n (shared a)))
    (write-line out (string-join
                     (map repr
                          (list (● p x)
                                (● p y)
                                n
                                (array-ref a 0)
                                (later-operand)
                                (saved-version)
                                (suspended-version) (overlapping-range) (private-overlap)))
                     " "))))
