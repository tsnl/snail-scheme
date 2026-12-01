(define-library (control catch)
  (export first-signal all-signals)
  (import
   (snail core base)
   (only (snail runtime channel) generator collect)
   (control signal))
  (begin
    (define (first-signal (action (Fn → Unit ! IO Suspend Signal))) (→ I64) (! IO Suspend)
      (call/cc (lambda (exit)
                 (handle Signal ((signal (lambda (n) (absurd (resume exit n))))) (action))
                 (resume exit 0))))

    (define (all-signals (action (Fn → Unit ! IO Suspend Signal))) (→ (List I64)) (! IO Suspend)
      (collect (generator (lambda (give)
                            (handle Signal ((signal give)) (action))))))))
