(import
 (snail core base)
 (rename (snail core io) (write write-value))
 (snail core task)
 (snail shell socket))

(define (require (result (Result T Io-Error))) (→ T) (∀ (T))
  (match result
    ((Ok value) value)
    ((Err error) (panic (● error code)))))

(define (receive-four (connection Tcp-Connection)) (→ Bytes) (! IO Suspend)
  (let loop ((bytes #u8()))
    (if (= (array-length bytes) 4)
        bytes
        (match (require (read-some connection (- 4 (array-length bytes))))
          ((Some chunk) (loop (array-append bytes chunk)))
          ((None) (panic "unexpected EOF"))))))

(define (main (tcp Host-Tcp) (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO)
  ;; A program waits on sockets from a task, which the scheduler runs once
  ;; main returns.
  (dispatch
   (lambda ()
     (ok-or-panic (let* ((listener (require (tcp-listen tcp (require (endpoint "127.0.0.1" 0)))))
                         (client
                          (require
                           (tcp-connect tcp
                                        (require
                                         (endpoint "127.0.0.1" (listener-port tcp listener))))))
                         (server (require (tcp-accept tcp listener))))
                    (require (close-listener tcp listener))
                    (require (close-listener tcp listener))
                    (require (write-all client #u8(0 255 128 1)))
                    (ok-or-panic (write-value out (array->list (receive-four server))))
                    (ok-or-panic (newline out))
                    ;; A grace is not negative.
                    (ok-or-panic (match (finish-connection server -1)
                                   ((Err error) (write-line out (● error code)))
                                   ((Ok _) (panic "a negative grace was accepted"))))
                    (require (close-connection client))
                    (require (close-connection server))
                    (require (close-connection server))
                    (match (read-some server 1)
                      ((Err error) (write-line out (● error code)))
                      ((Ok _) (panic "closed socket was read")))))

     ;; Only `endpoint` makes an Endpoint: four decimal octets without
     ;; leading zeros, and a port from 0 to 65535.
     (for-each (lambda (address)
                 (match (endpoint address 80)
                   ((Err error) (ok-or-panic (write-line out (● error code))))
                   ((Ok _) (panic (string-append "accepted " address)))))
               (list "localhost"
                     "1.2.3"
                     "1.2.3.4.5"
                     "256.1.1.1"
                     "01.2.3.4"
                     "1..3.4"
                     ""
                     "1.2.3.4 "))
     (for-each (lambda (port)
                 (match (endpoint "127.0.0.1" port)
                   ((Err error) (ok-or-panic (write-line out (● error code))))
                   ((Ok _) (panic "a port out of range was accepted"))))
               (list -1 65536))
     (ok-or-panic (write-line out (Endpoint-address (require (endpoint "0.0.0.0" 65535)))))
     (ok-or-panic (write-line out (Endpoint-address (require (endpoint "255.255.255.255" 0)))))

     ;; Returning from main must close even a delivered listener left open by user code.
     (require (tcp-listen tcp (require (endpoint "127.0.0.1" 0))))

     (let* ((listener (require (tcp-listen tcp (require (endpoint "127.0.0.1" 0)))))
            (client
             (require (tcp-connect tcp
                                   (require (endpoint "127.0.0.1" (listener-port tcp listener))))))
            (server (require (tcp-accept tcp listener))))
       (require (close-listener tcp listener))
       (dispatch (lambda () (require (finish-connection server 1000))))
       (require (finish-connection client 1000))
       (ok-or-panic (write-line out "finished")))))
  (Ok (unit)))
