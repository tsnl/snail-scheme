(define-library (control catch)
  (export first-signal all-signals)
  (import
   (snail core base)
   (control signal))
  (begin
    ;; The value signalled first, or 0 when the action finishes.
    (define (first-signal (action (Fn → Unit ! IO Suspend Signal))) (→ I64) (! IO Suspend)
      (handle Signal ((signal (lambda (n resume) n)))
        (action)
        0))

    ;; Every signal, resuming the action after each: the frames the
    ;; action saves belong to other libraries.
    (define (all-signals (action (Fn → Unit ! IO Suspend Signal))) (→ (List I64)) (! IO Suspend)
      (handle Signal ((signal (lambda (n resume) (Cons n (resume (unit))))))
        (action)
        (Nil)))))
