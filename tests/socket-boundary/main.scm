(import
 (snail core base)
 (only (snail core io) Io-Error read-some write-all)
 (only (snail core task) Scheduler dispatch-in)
 (snail shell socket))

;; A mismatch here is a broken test-host invariant.
(define-syntax fixture-convert
  (syntax-rules ()
    ((_ value target)
     (match (downcast target value)
       ((Some checked) checked)
       ((None) (panic "fixture payload has the wrong type"))))))

;; ---- Requests ----

;; Each operation that waits runs as a task, as a program's would:
;; `begin-NAME` dispatches one and answers its task's id, and once
;; `answered` holds for that id, `answer` is the operation's result, as an
;; Any, which the accessors below convert back. A task that traps never
;; answers; the host reports the trap under the same id.
(record Slot
  ((value (Option Any))))

(record Requests
  ((slots (List (Pair I64 Slot)))))

(define (requests) (→ Requests) (new Requests (slots (Nil))))
(expose requests "requests")

(define (request (tcp (Tcp Listener Connection))
                 (udp (Udp Udp-Socket))
                 (scheduler Scheduler)
                 (requests Requests)
                 (work (Fn → Any)))
  (→ I64)
  (let* ((slot (new Slot (value (None))))
         (id (dispatch-in scheduler (lambda () (set! (● slot value) (Some (work)))))))
    (set! (● requests slots) (Cons (new Pair (first id) (second slot)) (● requests slots)))
    id))

(define (slot (requests Requests) (id I64)) (→ Slot)
  (match (assoc-ref (● requests slots) id)
    ((Some found) found)
    ((None) (panic "no such request"))))

(define (answered? (requests Requests) (id I64)) (→ Bool)
  (match (● (slot requests id) value)
    ((Some _) #t)
    ((None) #f)))

(define (answer (requests Requests) (id I64)) (→ Any)
  (match (● (slot requests id) value)
    ((Some result)
     (set! (● requests slots) (filter (lambda (entry) (not (= (● entry first) id)))
                                      (● requests slots)))
     result)
    ((None) (panic "the request has not answered"))))

(expose answered? "answered")
(expose answer "answer")

;; ---- Operations ----

(define (require (result (Result T Io-Error))) (→ T) (∀ (T))
  (match result
    ((Ok value) value)
    ((Err error) (panic (● error code)))))

(define (open (tcp (Tcp Listener Connection))) (→ (Result Listener Io-Error))
  ((● tcp listen) (require (endpoint "127.0.0.1" 0))))

(define (listener (answer Any)) (→ Listener)
  (require (fixture-convert answer (Result Listener Io-Error))))

(define (port (tcp (Tcp Listener Connection)) (listener Listener)) (→ I32)
  ((● tcp listener-port) listener))

(define (dial (tcp (Tcp Listener Connection)) (port I32)) (→ (Result Connection Io-Error))
  ((● tcp connect) (require (endpoint "127.0.0.1" port))))

(define (take (tcp (Tcp Listener Connection)) (listener Listener))
  (→ (Result Connection Io-Error))
  ((● tcp accept) listener))

(define (connection (answer Any)) (→ Connection)
  (require (fixture-convert answer (Result Connection Io-Error))))

(define (receive (connection Connection) (count I32))
  (→ (Result (Option Bytes) Io-Error))
  (read-some connection (i32->i64 count)))

(define (read-count (answer Any)) (→ I32)
  (match (require (fixture-convert answer (Result (Option Bytes) Io-Error)))
    ((Some bytes) (i64->i32 (array-length bytes)))
    ((None) -1)))

(define (read-byte (answer Any) (index I32)) (→ I32)
  (match (require (fixture-convert answer (Result (Option Bytes) Io-Error)))
    ((Some bytes) (u8->i32 (array-ref bytes (i32->i64 index))))
    ((None) -1)))

(define (bad-read? (answer Any)) (→ Bool)
  (match (fixture-convert answer (Result (Option Bytes) Io-Error))
    ((Err error) (string=? (● error code) "EBADF"))
    ((Ok _) #f)))

(define (send (connection Connection))
  (→ (Result I32 Io-Error))
  (match (write-all connection #u8(0 255 128 1))
    ((Ok _) (Ok 4))
    ((Err error) (Err error))))

(define (written (answer Any)) (→ I32)
  (require (fixture-convert answer (Result I32 Io-Error))))

(define (stop-listener (tcp (Tcp Listener Connection)) (listener Listener))
  (→ Unit)
  (require ((● tcp close-listener) listener)))

(define (stop-connection (tcp (Tcp Listener Connection)) (connection Connection))
  (→ Unit)
  (require ((● tcp close-connection) connection)))

(define (finish (tcp (Tcp Listener Connection)) (connection Connection) (grace I32))
  (→ (Result Unit Io-Error))
  ((● tcp finish-connection) connection grace))

(define (finished? (answer Any)) (→ Bool)
  (match (fixture-convert answer (Result Unit Io-Error))
    ((Ok _) #t)
    ((Err _) #f)))

(define (timed-out? (answer Any)) (→ Bool)
  (match (fixture-convert answer (Result Unit Io-Error))
    ((Err error) (string=? (● error code) "ETIMEDOUT"))
    ((Ok _) #f)))

(define (begin-open (tcp (Tcp Listener Connection))
                    (udp (Udp Udp-Socket))
                    (scheduler Scheduler)
                    (requests Requests))
  (→ I64)
  (request tcp udp scheduler requests (lambda () (Any (open tcp)))))

(define (begin-dial
         (tcp (Tcp Listener Connection))
         (udp (Udp Udp-Socket))
         (scheduler Scheduler)
         (requests Requests)
         (port I32))
  (→ I64)
  (request tcp udp scheduler requests (lambda () (Any (dial tcp port)))))

(define (begin-take (tcp (Tcp Listener Connection))
                    (udp (Udp Udp-Socket))
                    (scheduler Scheduler)
                    (requests Requests)
                    (listener Listener))
  (→ I64)
  (request tcp udp scheduler requests (lambda () (Any (take tcp listener)))))

(define (begin-receive (tcp (Tcp Listener Connection)) (udp (Udp Udp-Socket)) (scheduler Scheduler)
                       (requests Requests)
                       (connection Connection)
                       (count I32))
  (→ I64)
  (request tcp udp scheduler requests (lambda () (Any (receive connection count)))))

(define (begin-send (tcp (Tcp Listener Connection))
                    (udp (Udp Udp-Socket))
                    (scheduler Scheduler)
                    (requests Requests)
                    (connection Connection))
  (→ I64)
  (request tcp udp scheduler requests (lambda () (Any (send connection)))))

(define (begin-finish (tcp (Tcp Listener Connection))
                      (udp (Udp Udp-Socket))
                      (scheduler Scheduler)
                      (requests Requests)
                      (connection Connection)
                      (grace I32))
  (→ I64)
  (request tcp udp scheduler requests (lambda () (Any (finish tcp connection grace)))))

(expose begin-open "begin-open")
(expose listener "listener")
(expose port "port")
(expose begin-dial "begin-dial")
(expose begin-take "begin-take")
(expose connection "connection")
(expose begin-receive "begin-receive")
(expose read-count "read-count")
(expose read-byte "read-byte")
(expose bad-read? "bad-read")
(expose begin-send "begin-send")
(expose written "written")
(expose stop-listener "stop-listener")
(expose stop-connection "stop-connection")
(expose begin-finish "begin-finish")
(expose finished? "finished")
(expose timed-out? "timed-out")

(define (open-udp (udp (Udp Udp-Socket)))
  (→ Udp-Socket)
  (require ((● udp bind) (require (endpoint "127.0.0.1" 0)))))

(define (udp-socket (answer Any)) (→ Udp-Socket)
  (fixture-convert answer Udp-Socket))

(define (udp-port (udp (Udp Udp-Socket)) (socket Udp-Socket)) (→ I32)
  ((● udp socket-port) socket))

(define (send-udp (udp (Udp Udp-Socket)) (socket Udp-Socket) (port I32))
  (→ (Result I32 Io-Error))
  ((● udp send) socket (require (endpoint "127.0.0.1" port)) #u8(0 255 128 1)))

(define (receive-udp (udp (Udp Udp-Socket)) (socket Udp-Socket) (count I32))
  (→ (Result Datagram Io-Error))
  ((● udp receive) socket count))

(define (datagram (answer Any)) (→ Datagram)
  (require (fixture-convert answer (Result Datagram Io-Error))))

(define (packet-port (answer Any)) (→ I32) (Endpoint-port (● (datagram answer) peer)))

(define (packet-size (answer Any)) (→ I32) (i64->i32 (array-length (● (datagram answer) bytes))))

(define (packet-byte (answer Any) (index I32)) (→ I32)
  (u8->i32 (array-ref (● (datagram answer) bytes) (i32->i64 index))))

(define (stop-udp (udp (Udp Udp-Socket)) (socket Udp-Socket))
  (→ Unit)
  (require ((● udp close-udp) socket)))

(define (begin-open-udp (tcp (Tcp Listener Connection))
                        (udp (Udp Udp-Socket))
                        (scheduler Scheduler)
                        (requests Requests))
  (→ I64)
  (request tcp udp scheduler requests (lambda () (Any (open-udp udp)))))

(define (begin-send-udp (tcp (Tcp Listener Connection))
                        (udp (Udp Udp-Socket))
                        (scheduler Scheduler)
                        (requests Requests)
                        (socket Udp-Socket)
                        (port I32))
  (→ I64)
  (request tcp udp scheduler requests (lambda () (Any (send-udp udp socket port)))))

(define (begin-receive-udp (tcp (Tcp Listener Connection))
                           (udp (Udp Udp-Socket))
                           (scheduler Scheduler)
                           (requests Requests)
                           (socket Udp-Socket)
                           (count I32))
  (→ I64)
  (request tcp udp scheduler requests (lambda () (Any (receive-udp udp socket count)))))

(expose begin-open-udp "begin-open-udp")
(expose udp-socket "udp-socket")
(expose udp-port "udp-port")
(expose begin-send-udp "begin-send-udp")
(expose begin-receive-udp "begin-receive-udp")
(expose packet-port "packet-port")
(expose packet-size "packet-size")
(expose packet-byte "packet-byte")
(expose stop-udp "stop-udp")
