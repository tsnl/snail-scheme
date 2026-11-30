(import
 (snail core base)
 (snail core io)
 (snail core task)
 (snail shell socket))

(legacy-mutation)

(define (require (result (Result T Io-Error))) (→ T) (∀ (T))
  (match result
    ((Ok value) value)
    ((Err error) (panic (● error code)))))

;; A test's own connection: what was last written to it, which a read
;; answers, and the port it reports its finish on. Its writes and its
;; finish wait, as a socket's do.
(record Buffer
  ((bytes Bytes)
   (out Standard-Output)))

(instance (Read-Port Buffer)
  (define (read-some (port Buffer) (maximum I64)) (→ (Result (Option Bytes) Io-Error))
    (Ok (Some (● port bytes)))))

(instance (Write-Port Buffer)
  (define (write-all (port Buffer) (bytes Bytes)) (→ (Result Unit Io-Error)) (! Suspend)
    (sleep 1)
    (set! (● port bytes) bytes)
    (Ok (unit))))

(instance (Connection Buffer)
  (define (finish-connection (connection Buffer) (grace I32))
    (→ (Result Unit Io-Error))
    (! IO Suspend)
    (sleep 1)
    (ok-or-panic (write (● connection out) grace))
    (ok-or-panic (newline (● connection out)))
    (set! (● connection bytes) #u8())
    (Ok (unit)))
  (define (close-connection (connection Buffer)) (→ (Result Unit Io-Error))
    (Ok (unit))))

;; A test's own network: every connection it makes is a buffer, and its
;; listeners are the endpoints they were asked for.
(record Buffers
  ((out Standard-Output)))

(instance (Tcp Buffers)
  (type (Listener-Of Buffers) Endpoint)
  (type (Connection-Of Buffers) Buffer)
  (define (tcp-listen (tcp Buffers) (endpoint Endpoint)) (→ (Result Endpoint Io-Error))
    (Ok endpoint))
  (define (listener-port (tcp Buffers) (listener Endpoint)) (→ I32)
    (Endpoint-port listener))
  (define (tcp-connect (tcp Buffers) (endpoint Endpoint)) (→ (Result Buffer Io-Error))
    (Ok (new Buffer (bytes #u8()) (out (● tcp out)))))
  (define (tcp-accept (tcp Buffers) (listener Endpoint)) (→ (Result Buffer Io-Error))
    (Ok (new Buffer (bytes #u8()) (out (● tcp out)))))
  (define (close-listener (tcp Buffers) (listener Endpoint)) (→ (Result Unit Io-Error))
    (Ok (unit))))

;; Written over any network: connect, write, read what comes back, and
;; finish. Its connection is `(Connection-Of T)`, whatever the network
;; says that is.
(define (round-trip (tcp T) (out Standard-Output)) (→ Unit) (! IO Suspend)
  (∀ (T))
  (⊨ (Tcp T)
     (Read-Port (Connection-Of T))
     (Write-Port (Connection-Of T))
     (Connection (Connection-Of T)))
  (let ((connection (require (tcp-connect tcp (require (endpoint "192.0.2.1" 0))))))
    (require (write-all connection #u8(7 8)))
    (ok-or-panic (match (require (read-some connection 2))
                   ((Some bytes) (write out (array->list bytes)))
                   ((None) (panic "unexpected EOF"))))
    (ok-or-panic (newline out))
    (require (finish-connection connection 250))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  ;; A program waits on a connection from a task, which the scheduler runs
  ;; once main returns. The network is a type of the test's own, with the
  ;; instance Node's has.
  (dispatch (lambda () (round-trip (Buffers out) out)))
  (write-line out "main returns"))
