(import
 (snail core base)
 (only (snail core task) dispatch)
 (snail runtime channel))

(define (main) (→ Unit) (! IO Suspend)
  (let* ((gate (ann (make-channel) (Channel I64)))
         (source (generator (lambda (give) (give (expect-item (channel-stream gate)))))))
    (dispatch (lambda () (next source) (unit)))
    (next source)
    (unit)))
