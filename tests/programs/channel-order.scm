(import
 (snail core base)
 (snail core io)
 (snail core task)
 (snail runtime channel))

;; A post wakes every waiting receiver, and the message goes to whichever
;; task asks first. `first` and `second` park; the producer's post wakes
;; both, but `third`, which was ready behind the producer, asks before
;; either runs and takes it. The woken receivers find nothing and wait
;; again, still in the order they began to wait.
(define (receive-one (out Standard-Output) (stream (Stream String)) (name String))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (write-line out (string-append name " received " (expect-item stream))))

(define (produce (sender (Sender String))) (→ Unit) (! IO Suspend)
  (ok-or-panic (send sender "one"))
  (yield)
  (ok-or-panic (send sender "two"))
  (yield)
  (ok-or-panic (send sender "three")))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO)
  (let ((channel (make-channel)))
    (dispatch (lambda () (ok-or-panic (receive-one out (channel-stream channel) "first"))))
    (dispatch (lambda () (ok-or-panic (receive-one out (channel-stream channel) "second"))))
    (dispatch (lambda () (produce (channel-sender channel))))
    (dispatch (lambda () (ok-or-panic (receive-one out (channel-stream channel) "third")))))
  (Ok (unit)))
