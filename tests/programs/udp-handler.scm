(import
 (snail core base)
 (rename (snail core io) (write write-value))
 (snail core task)
 (snail shell socket))

(legacy-mutation)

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
    (→ (Result I32 Io-Error)) (! Suspend)
    (sleep 1)
    (set! (● socket packet) (new Datagram (peer peer) (bytes bytes)))
    (Ok (i64->i32 (array-length bytes))))
  (define (receive-datagram (socket Pending-Packet) (maximum I32)) (→ (Result Datagram Io-Error))
    (Ok (● socket packet)))
  (define (close-socket (socket Pending-Packet)) (→ (Result Unit Io-Error))
    (Ok (unit))))

;; A test's own network: a socket it binds holds the endpoint it was
;; bound to until something is sent from it.
(enum Loopback
  (The-Loopback))

(instance (Udp Loopback)
  (type (Socket-Of Loopback) Pending-Packet)
  (define (udp-bind (udp Loopback) (endpoint Endpoint)) (→ (Result Pending-Packet Io-Error))
    (Ok (new Pending-Packet
          (packet (new Datagram (peer endpoint) (bytes #u8())))
          (port (Endpoint-port endpoint))))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  ;; A program waits on a socket from a task, which the scheduler runs once
  ;; main returns. The network and its socket are types of the test's own.
  (dispatch
   (lambda ()
     (let ((socket (require (udp-bind (The-Loopback) (require (endpoint "192.0.2.1" 7))))))
       (dispatch
        (lambda ()
          (require (send-datagram socket (require (endpoint "192.0.2.2" 8)) #u8(9 10)))
          (let ((packet (require (receive-datagram socket 2))))
            (ok-or-panic (write-line out (Endpoint-address (● packet peer))))
            (ok-or-panic (write-value out (array->list (● packet bytes))))
            (ok-or-panic (newline out))))))))
  (write-line out "main returns"))
