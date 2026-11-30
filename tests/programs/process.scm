(import
 (snail core base)
 (snail core io)
 (only (snail core task) dispatch)
 (snail shell process))

(define (require (result (Result T Io-Error))) (→ T) (∀ (T))
  (match result
    ((Ok value) value)
    ((Err error) (panic (● error code)))))

(define (shell (processes Host-Processes) (script String)) (→ Process) (! IO Suspend)
  (require
   (spawn processes
          (new Command (program "/bin/sh") (arguments (list "-c" script)) (directory ".")))))

;; A stream's bytes up to its end, as text.
(define (output-text (child Process) (stream Stream)) (→ String) (! IO Suspend)
  (match (utf8->string (require (read-all (child-output child stream))))
    ((Ok text) text)
    ((Err _) (panic "the output is not UTF-8"))))

(define (exit-text (exit Exit)) (→ String)
  (match exit
    ((Exited code) (string-append "exited " (repr code)))
    ((Signaled name) (string-append "signaled " name))))

(define (report-error (out Standard-Output) (result (Result T Io-Error)))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (∀ (T))
  (match result
    ((Err error) (write-line out (● error code)))
    ((Ok _) (panic "the operation succeeded") (Ok (unit)))))

(define (main (processes Host-Processes) (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO)
  ;; A program waits on processes from a task, which the scheduler runs once
  ;; main returns.
  ;; Both output streams, and the exit status, with output read after exit.
  (dispatch
   (lambda ()
     (let ((child (shell processes "echo out; echo err >&2; exit 3")))
       (ok-or-panic (write-line out (exit-text (require (wait-exit processes child)))))
       (ok-or-panic (write-string out (output-text child (Stdout))))
       (ok-or-panic (write-string out (output-text child (Stderr))))
       (ok-or-panic
        (write-line out (if (> (process-id child) 0) "has a process id" "has no process id")))
       (require (close-process processes child)))

     ;; Input echoed back once it is closed.
     (let ((child (shell processes "cat")))
       (require (write-all (child-input child) (string->utf8 "echoed back\n")))
       (require (close-input processes child))
       (ok-or-panic (write-string out (output-text child (Stdout))))
       (ok-or-panic (write-line out (exit-text (require (wait-exit processes child)))))
       (ok-or-panic (report-error out (write-all (child-input child) #u8(1))))
       (require (close-process processes child)))

     ;; Signals end a sleep; one sent after it has exited reaches nothing.
     (let ((terminated (shell processes "exec sleep 10"))
           (killed (shell processes "exec sleep 10")))
       (require (send-signal processes terminated (Terminate)))
       (require (send-signal processes killed (Kill)))
       (ok-or-panic (write-line out (exit-text (require (wait-exit processes terminated)))))
       (ok-or-panic (write-line out (exit-text (require (wait-exit processes killed)))))
       (ok-or-panic (report-error out (send-signal processes terminated (Interrupt))))
       (require (close-process processes terminated))
       (require (close-process processes killed)))

     ;; A missing executable or directory is an error, not a process.
     (ok-or-panic (report-error out (spawn processes (new Command
                                                       (program "/nonexistent/program")
                                                       (arguments (Nil))
                                                       (directory ".")))))
     (ok-or-panic (report-error out (spawn processes (new Command
                                                       (program "/bin/sh")
                                                       (arguments (list "-c" "true"))
                                                       (directory "/nonexistent/directory")))))

     ;; A program with no slash is found on PATH and runs as the name it
     ;; was given, in its directory; one PATH lacks is missing too.
     (let ((child (require (spawn processes (new Command
                                              (program "sh")
                                              (arguments (list "-c" "echo $0; pwd"))
                                              (directory "/"))))))
       (ok-or-panic (write-string out (output-text child (Stdout))))
       (ok-or-panic (write-line out (exit-text (require (wait-exit processes child)))))
       (require (close-process processes child)))
     (ok-or-panic (report-error out (spawn processes (new Command
                                                       (program "no-such-program-on-path")
                                                       (arguments (Nil))
                                                       (directory ".")))))

     ;; Closing kills a running child and revokes its handle; closing again
     ;; succeeds.
     (ok-or-panic (let ((child (shell processes "exec sleep 10")))
                    (require (close-process processes child))
                    (require (close-process processes child))
                    (ok-or-panic (report-error out (read-some (child-output child (Stdout)) 1)))
                    (report-error out (wait-exit processes child))))

     ;; Ending the program must kill a child left running.
     (shell processes "exec sleep 10")
     (unit)))
  (Ok (unit)))
