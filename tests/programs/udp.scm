(import
 (snail core base)
 (snail core io)
 (only (snail core task) dispatch)
 (snail shell socket))

(define (require (result (Result T Io-Error))) (→ T) (∀ (T))
  (match result
    ((Ok value) value)
    ((Err error) (panic (● error code)))))

(define (main (udp Host-Udp) (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO)
  ;; A program waits on sockets from a task, which the scheduler runs once
  ;; main returns.
  (dispatch
   (lambda ()
     (let* ((first (require (udp-bind udp (require (endpoint "127.0.0.1" 0)))))
            (second (require (udp-bind udp (require (endpoint "127.0.0.1" 0)))))
            (peer (require (endpoint "127.0.0.1" (socket-port second)))))
       (ok-or-panic (write out (require (send-datagram first peer #u8()))))
       (ok-or-panic (newline out))
       (ok-or-panic (write out (array-length (● (require (receive-datagram second 0)) bytes))))
       (ok-or-panic (newline out))
       (ok-or-panic (write out (require (send-datagram first peer #u8(0 255 128 1)))))
       (ok-or-panic (newline out))
       (ok-or-panic (let ((packet (require (receive-datagram second 4))))
                      (ok-or-panic (write out (array->list (● packet bytes))))
                      (ok-or-panic (newline out))
                      (ok-or-panic
                       (write out (and (= (Endpoint-address (● packet peer)) "127.0.0.1")
                                       (= (Endpoint-port (● packet peer))
                                          (socket-port first)))))
                      (newline out)))
       (require (send-datagram first peer #u8(1 2)))
       (ok-or-panic (match (receive-datagram second 1)
                      ((Err error) (write-line out (● error code)))
                      ((Ok _) (panic "oversized UDP receive succeeded"))))
       (require (send-datagram first peer #u8(3)))
       (ok-or-panic (match (send-datagram first (require (endpoint "127.0.0.1" 0)) #u8(4))
                      ((Err error) (write-line out (● error code)))
                      ((Ok _) (panic "a datagram was sent to port 0"))))
       ;; A receive takes 0 to 65,507 bytes, and a datagram carries at most that.
       (for-each (lambda (maximum)
                   (match (receive-datagram second maximum)
                     ((Err error) (ok-or-panic (write-line out (● error code))))
                     ((Ok _) (panic "a receive out of bounds was started"))))
                 (list (ann -1 I32) (ann 65508 I32)))
       (ok-or-panic
        (match (send-datagram first peer (array-generate 65508 (lambda (_) (i32->u8 0))))
          ((Err error) (write-line out (● error code)))
          ((Ok _) (panic "an oversized datagram was sent"))))
       (ok-or-panic (write out (array->list (● (require (receive-datagram second 1)) bytes))))
       (ok-or-panic (newline out))
       (require (close-socket first))
       (require (close-socket first))
       (require (close-socket second)))

     ;; Runtime shutdown also closes delivered datagram sockets left open.
     (require (udp-bind udp (require (endpoint "127.0.0.1" 0))))
     (unit)))
  (Ok (unit)))
