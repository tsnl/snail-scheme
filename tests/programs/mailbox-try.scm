(import
 (snail core base)
 (snail core io)
 (snail core task))

;; Receiving without waiting: an empty mailbox answers none at once, and
;; one with messages gives the oldest, leaving the rest for a receiver
;; that waits.
(define (tried (mailbox (Mailbox String))) (→ String)
  (match (mailbox-try-receive! mailbox)
    ((Some message) message)
    ((None) "none")))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ((mailbox (make-mailbox)))
                     (result-let* ((_ (write-line out (tried mailbox))))
                       (mailbox-post! mailbox "first")
                       (mailbox-post! mailbox "second")
                       (result-let* ((_ (write-line out (tried mailbox))))
                         (dispatch
                          (lambda () (ok-or-panic (write-line out (mailbox-receive! mailbox)))))
                         (dispatch (lambda () (ok-or-panic (write-line out (tried mailbox)))))
                         (Ok (unit)))))))
    (Ok (unit))))
