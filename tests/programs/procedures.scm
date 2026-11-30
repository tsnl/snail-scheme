(import
 (snail core base)
 (snail core io))

(record Callback
  ((run (Fn I64 → I64))))
(define (identity (value I64)) (→ I64)
  value)
(define (duplicate (function (Fn I64 → I64))) (→ (Pair (Fn I64 → I64) (Fn I64 → I64)))
  (Pair function function))
(define (invoke (function (Fn → Unit ! IO Suspend))) (→ Unit) (! IO Suspend)
  (function))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let* ((function (● (new Callback (run identity)) run))
                          (both (duplicate function)))
                     (write-line out (repr ((● both first) ((● both second) 42)))))))
    (invoke (lambda () (ok-or-panic (write-line out "ordinary procedures"))))
    (Ok (unit))))
