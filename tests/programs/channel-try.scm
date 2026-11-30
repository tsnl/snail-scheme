(import
 (snail core base)
 (snail core io)
 (snail core task)
 (snail runtime channel))

;; Receiving without waiting: an empty channel answers none at once, and
;; one with messages gives the oldest, leaving the rest for a receiver
;; that waits.
(define (tried (stream (Stream String))) (→ String) (! IO)
  (match (stream-poll stream)
    ((Stream-Item message) message)
    ((Stream-Pending) "none")
    ((Stream-End) "end")))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ((channel (make-channel)))
                     (result-let* ((_ (write-line out (tried (channel-stream channel)))))
                       (ok-or-panic (send (channel-sender channel) "first"))
                       (ok-or-panic (send (channel-sender channel) "second"))
                       (result-let* ((_ (write-line out (tried (channel-stream channel)))))
                         (dispatch
                          (lambda ()
                            (ok-or-panic (write-line out (expect-item (channel-stream channel))))))
                         (dispatch
                          (lambda ()
                            (ok-or-panic (write-line out (tried (channel-stream channel))))))
                         (Ok (unit)))))))
    (Ok (unit))))
