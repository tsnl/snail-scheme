(import
 (snail core base)
 (rename (snail core io) (write write-value))
 (snail shell task)
 (snail shell socket))

;; A mismatch here is a broken test-host invariant.
(define-syntax fixture-convert
  (syntax-rules ()
    ((_ value target)
     (match (downcast target value)
       ((Some checked) checked)
       ((None) (panic "fixture payload has the wrong type"))))))

(define (require (result (Result T Socket-Error))) (→ T) (∀ (T))
  (match result
    ((Ok value) value)
    ((Err error) (panic (● error code)))))

(record Pending-Packet
  ((packet Datagram)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  ;; A program waits on sockets from a task, which the scheduler runs once
  ;; main returns.
  (dispatch
   (lambda ()
     (let ((udp (new Udp
                  (bind (lambda (endpoint)
                          (Ok
                           (new Udp-Socket
                             (token (Any (new Pending-Packet
                                           (packet (new Datagram (peer endpoint) (bytes #u8()))))))
                             (port (Endpoint-port endpoint))))))
                  (send (lambda (socket peer bytes)
                          (sleep 1)
                          (set! (● (fixture-convert (● socket token) Pending-Packet) packet)
                                (new Datagram (peer peer) (bytes bytes)))
                          (Ok (i64->i32 (array-length bytes)))))
                  (receive (lambda (socket _)
                             (Ok (● (fixture-convert (● socket token) Pending-Packet) packet))))
                  (close-udp (lambda (_) (Ok (unit)))))))
       (let ((socket (require ((● udp bind) (require (endpoint "192.0.2.1" 7))))))
         (dispatch
          (lambda ()
            (require ((● udp send) socket (require (endpoint "192.0.2.2" 8)) #u8(9 10)))
            (let ((packet (require ((● udp receive) socket 2))))
              (ok-or-panic (write-line out (Endpoint-address (● packet peer))))
              (ok-or-panic (write-value out (array->list (● packet bytes))))
              (ok-or-panic (newline out)))))))))
  (write-line out "main returns"))
