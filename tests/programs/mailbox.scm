(import
 (snail core base)
 (snail core io)
 (snail core task))

;; Two producers post into one mailbox and one consumer receives. The
;; consumer starts first and parks; each producer's first post comes
;; before its yield and its second after, so the messages arrive in the
;; order the producers ran, and the consumer receives them in that order:
;; one by waking from a park, the others already waiting in the queue.
(define (produce (mailbox (Mailbox String)) (name String)) (→ Unit) (! Suspend)
  (mailbox-post! mailbox (string-append name " 1"))
  (yield)
  (mailbox-post! mailbox (string-append name " 2")))

(define (consume (out Standard-Output) (mailbox (Mailbox String)) (count I64))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (if (> count 0)
      (result-let* ((_ (write-line out (string-append "received " (mailbox-receive! mailbox)))))
        (consume out mailbox (- count 1))) (Ok (unit))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ((mailbox (make-mailbox)))
                     (dispatch (lambda () (ok-or-panic (consume out mailbox 4))))
                     (dispatch (lambda () (produce mailbox "first")))
                     (dispatch (lambda () (produce mailbox "second")))
                     (write-line out "main returns"))))
    (Ok (unit))))
