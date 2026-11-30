(import
 (snail core base)
 (rename (snail core io) (write write-value))
 (snail core task)
 (snail shell socket))

(define (require (result (Result T Io-Error))) (→ T) (∀ (T))
  (match result
    ((Ok value) value)
    ((Err error) (panic (● error code)))))

;; A test's own socket: the last datagram sent from it, which a receive
;; answers. Its sends wait, as a socket's do.
(record Pending-Packet
  ((packet Datagram)
   (port I32)))

(instance (Datagram-Socket Pending-Packet)
  (define (socket-port (socket Pending-Packet)) (→ I32)
    (● socket port))
  (define (send-datagram (socket Pending-Packet) (peer Endpoint) (bytes Bytes))
    (→ (Result I32 Io-Error))
    (sleep 1)
    (set! (● socket packet) (new Datagram (peer peer) (bytes bytes)))
    (Ok (i64->i32 (array-length bytes))))
  (define (receive-datagram (socket Pending-Packet) (maximum I32)) (→ (Result Datagram Io-Error))
    (Ok (● socket packet)))
  (define (close-socket (socket Pending-Packet)) (→ (Result Unit Io-Error))
    (Ok (unit))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  ;; A program waits on a socket from a task, which the scheduler runs once
  ;; main returns. The socket is a type of the test's own, with the
  ;; instance a UDP socket has.
  (dispatch
   (lambda ()
     (let* ((bound (require (endpoint "192.0.2.1" 7)))
            (socket (new Pending-Packet
                      (packet (new Datagram (peer bound) (bytes #u8())))
                      (port (Endpoint-port bound)))))
       (dispatch
        (lambda ()
          (require (send-datagram socket (require (endpoint "192.0.2.2" 8)) #u8(9 10)))
          (let ((packet (require (receive-datagram socket 2))))
            (ok-or-panic (write-line out (Endpoint-address (● packet peer))))
            (ok-or-panic (write-value out (array->list (● packet bytes))))
            (ok-or-panic (newline out))))))))
  (write-line out "main returns"))
