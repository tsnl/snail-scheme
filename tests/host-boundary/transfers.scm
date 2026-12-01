(import
 (snail core base)
 (only (snail core task) Scheduler dispatch-in! ticket yield))

(extern reenter "snail.test" "reenter" (Fn (Resume I64) → Unit))
(effect Reading ((read-number (Fn → I64))))

(define (try-token (token (Resume I64))) (→ Never) (! Suspend)
  (resume token 900))

(define (outer (n I64)) (→ I64) (! IO Suspend)
  (handle Reading ((read-number (lambda () n)))
          (+ (call/cc (lambda (token)
                        (reenter token)
                        (resume token (read-number))))
             (read-number))))

(record Box
  ((value I64)))
(define (make-box (n I64)) (→ Box) (new Box (value n)))
(define (round-trip (item Box)) (→ Box) (! Suspend)
  (call/cc (lambda (token) (resume token item))))

(extern interrupt-task "snail.test" "interrupt-task" (Fn Scheduler → Unit))

(define (park-outer (owner Scheduler)) (→ Unit) (! IO)
  (dispatch-in! owner (lambda ()
                        (let ((first (ticket)))
                          (interrupt-task owner)
                          (unless (= (+ first 1) (ticket)) (panic "lost active task"))
                          (yield))))
  (unit))

(define (break-inner (owner Scheduler)) (→ Unit) (! IO)
  (dispatch-in! owner (lambda () (panic "interrupting task failed")))
  (unit))

(define (outside-ticket) (→ I64) (! IO) (ticket))
(expose park-outer "park-outer")
(expose break-inner "break-inner")
(expose outside-ticket "outside-ticket")
(expose outer "outer")
(expose try-token "try-token")
(expose make-box "make-box")
(expose round-trip "round-trip")
(define (main) (→ Unit) (unit))
