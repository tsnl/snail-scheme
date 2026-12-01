;; A `Ref` is one mutable slot, and everything that holds it sees one
;; value: two names for it, an immutable record's field, which a
;; replacement shares, an array's element and a closure's capture.
(import
 (snail core base)
 (snail core io))

(record Counter
  ((name String)
   (count (Ref I64))))

(define (bump! (counter Counter)) (→ Unit) (! Mut)
  (let ((count (● counter count)))
    (ref-set! count (+ (ref-get count) 1))))

;; Each call answers one more than the last, from the cell it captured.
(define (counter-from (start I64)) (→ (Fn → I64 ! Mut)) (! Mut)
  (let ((count (make-ref start)))
    (lambda ()
      (ref-set! count (+ (ref-get count) 1))
      (ref-get count))))

(define (aliases) (→ String) (! Mut)
  (let* ((cell (make-ref "written first")) (alias cell))
    (ref-set! alias "written through the alias")
    (ref-get cell)))

(define (shared-field) (→ I64) (! Mut)
  (let* ((counter (new Counter (name "clicks") (count (make-ref 0))))
         (renamed (Counter-name-set counter "taps")))
    (bump! counter)
    (bump! renamed)
    (ref-get (● counter count))))

(define (elements) (→ I64) (! Mut)
  (let ((cells (array (make-ref 1) (make-ref 2))))
    (ref-set! (array-ref cells 1) 20)
    (+ (ref-get (array-ref cells 0)) (ref-get (array-ref cells 1)))))

(define (captured) (→ I64) (! Mut)
  (let ((next (counter-from 10)))
    (next)
    (next)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Mut Suspend)
  (result-let* ((_ (write-line out (aliases)))
                (_ (write-line out (string-append "field: " (repr (shared-field)))))
                (_ (write-line out (string-append "elements: " (repr (elements))))))
    (write-line out (string-append "captured: " (repr (captured))))))
