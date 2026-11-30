(import
 (snail core base)
 (snail core io)
 (snail core task)
 (snail runtime channel))

;; Two producers post into one channel and one consumer receives. The
;; consumer starts first and parks; each producer's first post comes
;; before its yield and its second after, so the messages arrive in the
;; order the producers ran, and the consumer receives them in that order:
;; one by waking from a park, the others already waiting in the queue.
(define (produce (sender (Sender String)) (name String)) (→ Unit) (! IO Suspend)
  (ok-or-panic (send sender (string-append name " 1")))
  (yield)
  (ok-or-panic (send sender (string-append name " 2"))))

(define (consume (out Standard-Output) (stream (Stream String)) (count I64))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (if (> count 0)
      (result-let* ((_ (write-line out (string-append "received " (expect-item stream)))))
        (consume out stream (- count 1))) (Ok (unit))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ((channel (make-channel)))
                     (dispatch (lambda () (ok-or-panic (consume out (channel-stream channel) 4))))
                     (dispatch (lambda () (produce (channel-sender channel) "first")))
                     (dispatch (lambda () (produce (channel-sender channel) "second")))
                     (write-line out "main returns"))))
    (Ok (unit))))
