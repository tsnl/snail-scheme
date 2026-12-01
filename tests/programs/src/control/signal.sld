(define-library (control signal)
  (export Signal signal)
  (import
   (snail core base))
  (begin (effect Signal ((signal (Fn I64 → Unit))))))
