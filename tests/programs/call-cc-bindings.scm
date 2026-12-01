(import
 (snail core base))

(effect Reading ((read-number (Fn → I64))))
(define (read-number%key) (→ I64) 32)

;; The handoff leaves the first handler. The parked suffix must still
;; observe 10 after another handler supplies its argument.
(define (answer) (→ I64) (! Suspend)
  (call/cc
   (lambda (finish)
     (let ((back
            (call/cc
             (lambda (handoff)
               (handle Reading ((read-number (lambda () 10)))
                       (let ((n (call/cc (lambda (k) (resume handoff k)))))
                         (resume finish (+ n (read-number)))))))))
       (handle Reading ((read-number (lambda () (read-number%key))))
               (resume back (read-number)))))))

(define (main) (→ Unit) (! Suspend)
  (unless (= (answer) 42) (panic "lost the capture site's handler")))
