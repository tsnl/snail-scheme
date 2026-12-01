(define-library (control search)
  (export
   signal-negative)
  (import
   (snail core base)
   (snail core io)
   (control signal))
  (begin
    ;; Signals each negative item, after reporting each item it passes; a
    ;; handler that does not resume stops it at the first.
    (define (signal-negative (out Standard-Output) (items (List I64)))
      (→ Unit)
      (! IO Suspend Signal)
      (for-each (lambda (item)
                  (ok-or-panic (write-line out (string-append "check " (repr item))))
                  (when (< item 0) (signal item)))
                items))))
