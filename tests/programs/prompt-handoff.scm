(import
 (snail core base)
 (snail core io)
 (snail core task)
 (snail runtime channel))

;; `resume` is a value: a generator started by one task is finished by
;; another, which is handed the rest of it through a channel.
(define yielding (→ (Prompt I64 Unit)) (make-prompt))

(enum Step
  (Done)
  (Yielded
   ((value I64)
    (next (Fn Unit → Step ! IO Suspend)))))

(define (start (body (Fn → Unit ! IO Suspend))) (→ Step) (! IO Suspend)
  (with-prompt yielding
               (lambda ()
                 (body)
                 (Done))
               (lambda (value resume) (Yielded value resume))))

(define (drain (out Standard-Output) (name String) (step Step))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  (match step
    ((Done) (write-line out (string-append name ": done")))
    ((Yielded value next) (result-let* ((_ (write-line out (string-append name ": " (repr value)))))
                            (drain out name (next (unit)))))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ((steps (ann (make-channel) (Channel Step))))
                     (dispatch
                      (lambda ()
                        (ok-or-panic
                         (drain out "second task" (expect-item (channel-stream steps))))))
                     (match (start (lambda ()
                                     (suspend yielding 1)
                                     (ok-or-panic (write-line out "between values"))
                                     (sleep 1)
                                     (suspend yielding 2)))
                       ((Yielded value next)
                        (result-let* ((_ (write-line out
                                                     (string-append "first task: " (repr value)))))
                          (ok-or-panic (send (channel-sender steps) (next (unit))))
                          (Ok (unit)))) ((Done) (Ok (unit)))))))
    (Ok (unit))))
