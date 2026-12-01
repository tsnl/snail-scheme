(import
 (snail core base)
 (snail core io)
 (only (snail core task) dispatch sleep))

;; A pull-style generator made of an effect: `give` hands the puller an
;; item, and its clause keeps `resume`, the rest of the producer, in a
;; cell for the next pull to call. A pull resumes the producer where it
;; stopped, so what the producer performs then goes to the handlers around
;; that pull, and a producer that waits makes its puller's task wait.
(effect (Give T) ((give (Fn T → Unit))))

(effect Reading ((read-number (Fn → I64))))
(effect Offset ((offset (Fn → I64))))

(type Pull (Fn → (Option I64) ! IO Suspend Reading))

(type Producer (Fn → Unit ! IO Suspend Reading (Give I64)))

(define (generator (produce Producer)) (→ (Ref Pull)) (! Mut)
  (let ((rest (make-ref (ann (lambda () (None)) Pull))))
    (ref-set! rest (lambda () (started! rest produce)))
    rest))

;; The producer up to its next item; once it ends, every pull finds none.
(define (started! (rest (Ref Pull)) (produce Producer)) (→ (Option I64)) (! IO Suspend Reading)
  (handle Give ((give (lambda (item resume)
                        (ref-set! rest (lambda () (resume (unit))))
                        (Some item))))
    (produce)
    (ref-set! rest (lambda () (None)))
    (None)))

(define (pull (source (Ref Pull)) (number I64)) (→ (Option I64)) (! IO Suspend)
  (handle Reading ((read-number (lambda (resume) (resume number))))
    ((ref-get source))))

(define (checked (value (Option I64)) (expected I64)) (→ Unit)
  (match value
    ((Some item) (unless (= item expected) (panic "wrong generated item")))
    ((None) (panic "early end"))))

(define (done (value (Option I64))) (→ Unit)
  (match value
    ((Some _) (panic "expected end"))
    ((None) (unit))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((a (generator (lambda ()
                        (handle Offset ((offset (lambda (resume) (resume 2))))
                          (give (+ (offset) (read-number)))
                          (sleep 12)
                          (give (+ (offset) (read-number)))))))
        (b (generator (lambda ()
                        (give 3)
                        (give 4)))))
    (checked (pull a 10) 12)
    (checked (pull b 0) 3)
    (dispatch (lambda () (ok-or-panic (write-line out "another task ran during the pull"))))
    (checked (pull a 20) 22)
    (checked (pull b 0) 4)
    (done (pull a 30))
    (done (pull b 0))
    (done (pull a 40))
    (write-line out "12 3 22 4 end end")))
