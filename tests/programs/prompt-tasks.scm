(import
 (snail core base)
 (snail core io)
 (snail core task))

;; A task waits wherever it is: inside a callback an ordinary function
;; calls, inside a generator's body, inside a handler. Nothing between the
;; wait and the task says so in its type.
(define yielding (→ (Prompt I64 Unit)) (make-prompt))

(define (collect (body (Fn → Unit ! Suspend))) (→ (List I64)) (! Suspend)
  (with-prompt yielding
               (lambda ()
                 (body)
                 (Nil))
               (lambda (value resume) (Cons value (resume (unit))))))

(define (worker (out Standard-Output) (name String) (items (List I64)))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  ;; `for-each` knows nothing of tasks, and its callback sleeps.
  (result-let* ((_ (result-for-each (lambda (item)
                                      (sleep item)
                                      (write-line out (string-append name " slept " (repr item))))
                                    items)))
    ;; The generator's body yields to its collector and waits as a task
    ;; between values: the collector is kept with the rest of the task.
    (write-line out
                (string-append name
                               " collected "
                               (repr (collect (lambda ()
                                                (suspend yielding 1)
                                                (yield)
                                                (suspend yielding 2))))))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (dispatch (lambda () (ok-or-panic (worker out "first" (list 1 200)))))
  (dispatch (lambda () (ok-or-panic (worker out "second" (list 20 40)))))
  (write-line out "main returns"))
