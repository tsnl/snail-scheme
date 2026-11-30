(import
 (snail core base)
 (snail core io)
 (snail core task)
 (snail shell socket))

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
  (define (write-all (port Buffer) (bytes Bytes)) (→ (Result Unit Io-Error))
    (sleep 1)
    (set! (● port bytes) bytes)
    (Ok (unit))))

(instance (Connection Buffer)
  (define (finish-connection (connection Buffer) (grace I32)) (→ (Result Unit Io-Error))
    (sleep 1)
    (ok-or-panic (write (● connection out) grace))
    (ok-or-panic (newline (● connection out)))
    (set! (● connection bytes) #u8())
    (Ok (unit)))
  (define (close-connection (connection Buffer)) (→ (Result Unit Io-Error))
    (Ok (unit))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  ;; A program waits on a connection from a task, which the scheduler runs
  ;; once main returns. The connection is a type of the test's own, with
  ;; the instances a socket's has.
  (dispatch
   (lambda ()
     (let ((connection (new Buffer (bytes #u8()) (out out))))
       (dispatch
        (lambda ()
          (require (write-all connection #u8(7 8)))
          (ok-or-panic (match (require (read-some connection 2))
                         ((Some bytes) (write out (array->list bytes)))
                         ((None) (panic "unexpected EOF"))))
          (ok-or-panic (newline out))
          (require (finish-connection connection 250)))))))
  (write-line out "main returns"))
