;; A cell is an ordinary reference across a wait: what main wrote before
;; it slept is there when it wakes, with what another task wrote while
;; it slept.
(import
 (snail core base)
 (snail core io)
 (snail core task))

(define (note! (log (Ref (List String))) (line String)) (→ Unit) (! Mut)
  (ref-set! log (Cons line (ref-get log))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Mut Suspend)
  (let ((log (make-ref (Nil))))
    (note! log "main writes before it sleeps")
    (dispatch (lambda () (note! log "a task writes while main sleeps")))
    (sleep 1)
    (note! log "main reads after it wakes")
    (result-for-each (lambda (line) (write-line out line)) (reverse (ref-get log)))))
