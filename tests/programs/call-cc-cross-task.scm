(import
 (snail core base)
 (only (snail core task) dispatch sleep)
 (snail runtime channel))

(define (main) (→ Unit) (! IO Suspend)
  (let ((tokens (ann (make-channel) (Channel (Resume Unit)))))
    (dispatch (lambda ()
                (let ((other (expect-item (channel-stream tokens))))
                  (absurd (resume other (unit))))))
    (call/cc (lambda (mine)
               (ok-or-panic (send (channel-sender tokens) mine))
               (sleep 2000)
               (panic "the other task did not attempt the transfer")))))
