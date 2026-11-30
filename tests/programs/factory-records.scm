(import
 (snail core base)
 (snail core io)
 (snail shell text))

(legacy-mutation)

(record Cell
  ((value I64)))

(record Shared
  ((left Cell)
   (right Cell)
   (previous I64)))

;; Scratch mutation is confined by an explicit trusted boundary. The
;; factory preserves aliases inside each fresh graph.
(define (prepared) (→ Shared)
  (let* ((cell (new Cell (value 3))) (previous (● cell value)))
    (set! (● cell value) 9)
    (new Shared (left cell) (right cell) (previous previous))))

(define (folded) (→ String) (! IO) (string-foldcase "Straße Σςİ ﬃ"))
(define (upper) (→ String) (! IO) (string-upcase "λß"))
(define (digit) (→ (Option I64)) (! IO) (char-digit-value #\٣))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ((first (prepared)) (second (prepared)))
                     (set! (● first left value) 12)
                     (result-let* ((_ (write-line out (repr (● first right value))))
                                   (_ (write-line out (repr (● second right value)))))
                       (write-line out (repr (● second previous))))))
                (_ (write-line out (folded)))
                (_ (write-line out (upper)))
                (_ (match (digit)
                     ((Some value) (write-line out (repr value)))
                     ((None) (panic "missing digit") (Ok (unit))))))
    (Ok (unit))))
