(import
 (snail core base)
 (snail core io)
 (snail core task)
 (snail runtime channel))

;; Receiving without waiting: an empty channel answers none at once, and
;; one with messages gives the oldest, leaving the rest for a receiver
;; that waits.
(define (tried (stream (Stream String))) (→ String)
  (match (stream-poll stream)
    ((Stream-Item message) message)
    ((Stream-Pending) "none")
    ((Stream-End) "end")))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (let ((channel (make-channel)))
                     (result-let* ((_ (write-line out (tried (● channel stream)))))
                       (ok-or-panic (send (● channel sender) "first"))
                       (ok-or-panic (send (● channel sender) "second"))
                       (result-let* ((_ (write-line out (tried (● channel stream)))))
                         (dispatch
                          (lambda ()
                            (ok-or-panic (write-line out (expect-item (● channel stream))))))
                         (dispatch
                          (lambda () (ok-or-panic (write-line out (tried (● channel stream))))))
                         (Ok (unit)))))))
    (Ok (unit))))
