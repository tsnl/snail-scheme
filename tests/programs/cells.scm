(import
 (snail core base)
 (snail core io))

(legacy-mutation)

;; Structs are shared heap objects. Every field is mutable; writes perform
;; mut, while reads are pure. A nested path reaches the child object itself.
;; The book includes the example between ANCHOR and ANCHOR_END.
;; ANCHOR: counter
(record Counter
  ((name String)
   (count I64)))

(define (bump! (counter Counter)) (→ Unit)
  (set! (● counter count) (+ (● counter count) 1)))

;; A path reaches through nested structs to one field.
(record Point
  ((x I64)
   (y I64)))

(record Cursor
  ((home Point)
   (last Point)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  ;; ANCHOR_END: counter
  ;; Two names for one object see the same writes.
  (result-let* ((_ (let* ((counter (new Counter (name "clicks") (count 0)))
                          (same counter))
                     (bump! counter)
                     (bump! same)
                     (result-let* ((_ (write-line out
                                                  (string-append (● counter name)
                                                                 " "
                                                                 (repr (● counter count)))))
                                   (_ (write-line out (repr (● same count)))))
                       (set! (● same count) 10)
                       (write-line out (repr (● counter count))))))
                (_ (let ((cursor (new Cursor
                                   (home (new Point (x 0) (y 0)))
                                   (last (new Point (x 1) (y 1))))))
                     (set! (● cursor last x) 5)
                     (set! (● cursor home) (new Point (x 2) (y 3)))
                     (result-let* ((_ (write-line out (string-append (repr (● cursor home y))
                                                                     " "
                                                                     (repr (● cursor last x))
                                                                     " "
                                                                     (repr (● cursor last y)))))
                                   (_ (match (● cursor home)
                                        ((Point x y)
                                         (write-line out (string-append (repr x) "," (repr y)))))))
                       (set! (● cursor home) (new Point (x 9) (y 9)))
                       (write-line out (repr (● cursor home x))))))
                (_ (let ((counter (new Counter (name "scalar") (count 41))))
                     (set! (● counter count) (+ (● counter count) 1))
                     (set! (● counter count) (+ (● counter count) 1))
                     (write-line out (repr (● counter count))))))
    (Ok (unit))))
