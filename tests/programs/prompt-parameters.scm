(import
 (snail core base)
 (snail core io))

;; A function given to another may suspend, and be resumed, wherever the
;; other calls it: directly, through a function it hands it on to, or
;; after keeping it in a record or a closure. A function given one that
;; never suspends still runs, as `each` does here first.
(define pausing (→ (Prompt String I64)) (make-prompt))

(define (paused (why String)) (→ I64) (! Suspend)
  (suspend pausing why))

;; Each suspension is resumed with 10, and adds 100 to the answer.
(define (resumed (work (Fn → I64 ! Suspend))) (→ I64) (! Suspend)
  (with-prompt pausing work (lambda (why resume) (+ 100 (resume 10)))))

(define (each (f (Fn I64 → I64 ! Suspend)) (items (List I64))) (→ I64) (! Suspend)
  (fold-left (lambda (sum item) (+ sum (f item))) 0 items))

(define (twice (f (Fn I64 → I64 ! Suspend)) (x I64)) (→ I64) (! Suspend)
  (f (f x)))

(define (forward (f (Fn I64 → I64 ! Suspend)) (x I64)) (→ I64) (! Suspend)
  (twice f x))

(record Held
  ((f (Fn I64 → I64 ! Suspend))))

(define (hold (f (Fn I64 → I64 ! Suspend))) (→ Held)
  (new Held (f f)))

(define (later (f (Fn I64 → I64 ! Suspend))) (→ (Fn → I64 ! Suspend))
  (lambda () (f 1)))

(define (add-one (x I64)) (→ I64)
  (+ x 1))

(define (pause-then-add (x I64)) (→ I64) (! Suspend)
  (+ x (paused "named")))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write out (each add-one (list 1 2 3))))
                (_ (newline out))
                (_ (write out (resumed
                               (lambda () (each (lambda (x) (+ x (paused "each"))) (list 1 2))))))
                (_ (newline out))
                (_
                 (write out (resumed (lambda () (twice (lambda (x) (+ x (paused "twice"))) 1)))))
                (_ (newline out))
                (_ (write out (resumed (lambda () (forward pause-then-add 1)))))
                (_ (newline out))
                (_ (write out (resumed
                               (lambda () ((● (hold (lambda (x) (+ x (paused "held")))) f) 5)))))
                (_ (newline out))
                (_
                 (write out (resumed (lambda () ((later (lambda (x) (+ x (paused "later"))))))))))
    (newline out)))
