(import
 (snail core base)
 (only (snail runtime channel) generator next))

(enum Escaped (Yield ((give (Fn I64 → Unit ! Suspend)))))

(define (main) (→ Unit) (! IO Suspend)
  (match (call/cc (lambda (outside)
                    (let ((source (generator (lambda (give)
                                               (resume outside (Yield give))
                                               (unit)))))
                      (next source)
                      (panic "an escaped yield entered its abandoned caller"))))
    ((Yield give) (give 7))))
