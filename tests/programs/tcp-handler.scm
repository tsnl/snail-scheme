(import
 (snail core base)
 (rename (snail core io) (write write-value))
 (snail core task)
 (snail shell socket))

(define (require (result (Result T Io-Error))) (→ T) (∀ (T))
  (match result
    ((Ok value) value)
    ((Err error) (panic (● error code)))))

;; A test's own connection: what was last written to it, which a read
;; answers. Its writes wait, as a socket's do.
(record Buffer
  ((bytes Bytes)))

(instance (Read-Port Buffer)
  (define (read-some (port Buffer) (maximum I64)) (→ (Result (Option Bytes) Io-Error))
    (Ok (Some (● port bytes)))))

(instance (Write-Port Buffer)
  (define (write-all (port Buffer) (bytes Bytes)) (→ (Result Unit Io-Error))
    (sleep 1)
    (set! (● port bytes) bytes)
    (Ok (unit))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  ;; A program waits on sockets from a task, which the scheduler runs once
  ;; main returns.
  ;; Mutable test state travels in operation arguments, not the reusable
  ;; handler's captures. A dispatched task inherits this handler across waits.
  (dispatch
   (lambda ()
     (let ((tcp (new Tcp
                  (listen (lambda (endpoint) (Ok endpoint)))
                  (listener-port Endpoint-port)
                  (connect (lambda (_) (Ok (new Buffer (bytes #u8())))))
                  (accept (lambda (_) (Ok (new Buffer (bytes #u8())))))
                  (close-listener (lambda (_) (Ok (unit))))
                  (finish-connection (lambda (connection grace)
                                       (sleep 1)
                                       (ok-or-panic (display out grace))
                                       (ok-or-panic (newline out))
                                       (set! (● connection bytes) #u8())
                                       (Ok (unit))))
                  (close-connection (lambda (_) (Ok (unit)))))))
       (let ((connection (require ((● tcp connect) (require (endpoint "192.0.2.1" 0))))))
         (dispatch
          (lambda ()
            (require (write-all connection #u8(7 8)))
            (ok-or-panic (match (require (read-some connection 2))
                           ((Some bytes) (write-value out (array->list bytes)))
                           ((None) (panic "unexpected EOF"))))
            (ok-or-panic (newline out))
            (require ((● tcp finish-connection) connection 250))))))))
  (write-line out "main returns"))
