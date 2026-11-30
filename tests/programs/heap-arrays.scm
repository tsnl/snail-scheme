(import
 (snail core base)
 (snail core io))

(legacy-mutation)

;; Array elements occupy one Wasm slot: primitives stay unboxed and
;; aggregates are heap references. An Array has a fixed runtime length.
(record Meters
  ((value I64)))

;; Copy elements may be shared by multiple array slots.
(define (fill-twice (item A)) (→ (Array A)) (∀ (A))
  (make-array 2 item))

;; An empty array's element type comes from its signature.
(define (empty) (→ (Array I64)) (array))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ((lengths (make-array 3 (new Meters (value 1)))))
                     (array-set! lengths 2 (new Meters (value 7)))
                     (write-line out
                                 (repr (+ (● (array-ref lengths 0) value)
                                          (● (array-ref lengths 2) value))))))
                (_ (let ((flags (make-array 2 #f))
                         (names (make-array 2 "a"))
                         (maybe (make-array 2 (None))))
                     (array-set! flags 1 #t)
                     (array-set! names 1 "b")
                     (array-set! maybe 0 (Some 5))
                     (result-let* ((_ (write-line out
                                                  (string-append (repr (array-ref flags 1))
                                                                 " "
                                                                 (array-ref names 1)))))
                       (match (array-ref maybe 0)
                         ((Some n) (write-line out (repr n)))
                         ((None) (write-line out "none"))))))
                (_ (write-line out (repr (array-length (fill-twice 1.5)))))
                (_ (let ((numbers (list->array (list 10 20 30 40 50))))
                     (array-set! numbers 1 21)
                     (result-let* ((_ (write-line out (repr (array-length numbers))))
                                   (_ (write-line out
                                                  (string-join (map repr (array->list numbers))
                                                               " ")))
                                   (_ (write-line out (repr (array-ref numbers 4))))
                                   (_ (write-line out (repr (array-length numbers)))))
                       (write-line out (repr (array-ref numbers 3)))))))
    (write-line out (repr (array-length (empty))))))
