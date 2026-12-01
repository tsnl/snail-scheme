(define-library (control signal)
  (export Signal signal)
  (import
   (snail core base))
  (begin
    ;; An effect declared in one library, handled in a second and
    ;; performed in a third.
    (effect Signal ((signal (Fn I64 → Unit))))))
