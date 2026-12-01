(import
 (snail core base)
 (snail runtime channel))

(effect Read-Number ((read-number (Fn → I64))))

(define (missing) (→ (Option I64)) (! IO Suspend)
  (next (generator (lambda (give) (give (read-number))))))

(define (main) (→ Unit) (unit))
