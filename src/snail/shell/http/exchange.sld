;; One complete request/response exchange over a connection: any port
;; read and written through its instances, which a `Tcp` hands out and
;; finishes. `serve-one` is the whole exchange with one handler. A server
;; that decides between reading and answering calls its halves,
;; `read-request` and `respond`, itself; a failure either returns leaves
;; the connection open, and the caller closes it, as `serve-one` does.
;; `respond` needs only the request's method, so a server can answer a
;; request it could not read.
(define-library (snail shell http exchange)
  (export
   Request
   Response
   Exchange-Error
   Protocol-Failure
   Transport-Failure
   Truncated-Head
   Truncated-Body
   Application-Failure
   read-request respond serve-one)
  (import
   (snail core base)
   (only (snail core io) Io-Error Read-Port read-some Write-Port write-all)
   (snail shell http)
   (snail shell socket))
  (begin

    ;; ---- Exchange values ----

    (record Request
      ((head Request-Head)
       (body Bytes)))

    (record Response
      ((status I32)
       (headers (List Header))
       (body Bytes)))

    (enum (Exchange-Error E)
      (Protocol-Failure ((error Http-Error)))
      (Transport-Failure ((error Io-Error)))
      (Truncated-Head)
      (Truncated-Body
       ((expected I64)
        (received I64)))
      (Application-Failure ((error E))))

    ;; The codec has established framing; prefix contains only bytes after
    ;; the head. They can include the body and surplus pipelined input.
    (record Request-Prefix
      ((head Request-Head)
       (prefix Bytes)))

    ;; ---- Bounded request input ----

    ;; A successful chunk is nonempty and fits the requested bound. EOF stays
    ;; separate so the head and body readers report their own truncation facts.

    (define (read-chunk (connection C) (maximum I64))
      (→ (Result (Option Bytes) (Exchange-Error E)))
      (∀ (C E))
      (⊨ (Read-Port C))
      (match (read-some connection maximum)
        ((Err error) (Err (Transport-Failure error)))
        ((Ok (None)) (Ok (None)))
        ((Ok (Some bytes))
         (if (and (> (array-length bytes) 0) (<= (array-length bytes) maximum))
             (Ok (Some bytes))
             (Err (Transport-Failure
                   (new Io-Error (code "EIO") (message "a read exceeded its bound"))))))))

    ;; Only locate CRLFCRLF here. The codec owns all HTTP syntax validation.
    ;; State is the number of matching delimiter bytes, from zero through four.

    (define (delimiter-step (state I32) (byte U8)) (→ I32)
      (let ((code (u8->i32 byte)))
        (cond ((= code 13) (if (= state 2) 3 1))
              ((= code 10) (cond ((= state 1) 2) ((= state 3) 4) (else 0)))
              (else 0))))

    (define (scan-head (bytes Bytes) (state I32)) (→ (Pair I64 I32))
      (let loop ((index 0) (state state))
        (if (or (= state 4) (= index (array-length bytes)))
            (new Pair (first index) (second state))
            (loop (+ index 1) (delimiter-step state (array-ref bytes index))))))

    (define (parsed-prefix (reversed (List Bytes)) (prefix Bytes))
      (→ (Result Request-Prefix (Exchange-Error E)))
      (∀ (E))
      (match (parse-request-head (array-concatenate (reverse reversed)))
        ((Err error) (Err (Protocol-Failure error)))
        ((Ok value)
         (match value
           ((Some parsed) (Ok (new Request-Prefix (head (● parsed request)) (prefix prefix))))
           ((None) (panic "HTTP delimiter did not complete the head"))))))

    (define (read-head (connection C))
      (→ (Result Request-Prefix (Exchange-Error E)))
      (∀ (C E))
      (⊨ (Read-Port C))
      (let loop ((chunks (ann (Nil) (List Bytes))) (total 0) (state (ann 0 I32)))
        (if (= total head-limit)
            (Err (Protocol-Failure (Head-Too-Large)))
            (match (read-chunk connection (- head-limit total))
              ((Err error) (Err error))
              ((Ok (None)) (Err (Truncated-Head)))
              ((Ok (Some bytes))
               (let* ((count (array-length bytes))
                      (scanned (scan-head bytes state))
                      (end (● scanned first)))
                 (if (= (● scanned second) 4)
                     (parsed-prefix (Cons (subarray bytes 0 end) chunks)
                                    (subarray bytes end count))
                     (loop (Cons bytes chunks) (+ total count) (● scanned second)))))))))

    (define (read-body (connection C) (prefix Request-Prefix))
      (→ (Result Request (Exchange-Error E)))
      (∀ (C E))
      (⊨ (Read-Port C))
      (let* ((head (● prefix head)) (expected (● head body-length))
             (initial (● prefix prefix)) (count (min expected (array-length initial))))
        (let loop ((chunks (list (subarray initial 0 count))) (received count))
          (if (= received expected)
              (Ok (new Request (head head) (body (array-concatenate (reverse chunks)))))
              (match (read-chunk connection (min 65536 (- expected received)))
                ((Err error) (Err error))
                ((Ok (None)) (Err (Truncated-Body expected received)))
                ((Ok (Some bytes))
                 (loop (Cons bytes chunks) (+ received (array-length bytes)))))))))

    (define (read-request (connection C))
      (→ (Result Request (Exchange-Error E)))
      (∀ (C E))
      (⊨ (Read-Port C))
      (match (read-head connection)
        ((Err error) (Err error))
        ((Ok prefix) (read-body connection prefix))))

    ;; ---- Complete response output ----

    (define (write-response (tcp (Tcp L C)) (connection C) (grace I32) (parts Response-Parts))
      (→ (Result Unit (Exchange-Error E)))
      (∀ (L C E))
      (⊨ (Write-Port C))
      (match (result-let* ((_ (write-all connection (● parts head)))
                           (_ (write-all connection (● parts body))))
               ((● tcp finish-connection) connection grace))
        ((Err error) (Err (Transport-Failure error)))
        ((Ok _) (Ok (unit)))))

    ;; Nothing is written unless the whole response encodes. After the
    ;; head and body, the connection finishes within `grace` milliseconds.
    ;; `method` is the request's, or None for a request that could not be
    ;; read, which is answered as a GET is: only HEAD and CONNECT change
    ;; how a response is framed.

    (define (respond (tcp (Tcp L C)) (connection C)
                     (grace I32)
                     (method (Option String))
                     (response Response))
      (→ (Result Unit (Exchange-Error E)))
      (∀ (L C E))
      (⊨ (Write-Port C))
      (match (encode-response (match method ((Some name) name) ((None) "GET"))
                              (● response status)
                              (● response headers)
                              (● response body))
        ((Err error) (Err (Protocol-Failure error)))
        ((Ok parts) (write-response tcp connection grace parts))))

    (define (exchange (tcp (Tcp L C)) (connection C)
                      (grace I32)
                      (handler (Fn Request → (Result Response E))))
      (→ (Result Unit (Exchange-Error E)))
      (∀ (L C E))
      (⊨ (Read-Port C) (Write-Port C))
      (match (read-request connection)
        ((Err error) (Err error))
        ((Ok request)
         (match (handler request)
           ((Err error) (Err (Application-Failure error)))
           ((Ok response)
            (respond tcp connection
                     grace
                     (Some (● (● request head) method))
                     response))))))

    ;; Exclusive use is a calling convention the checker does not enforce.
    ;; Returned failures close here. A trap elsewhere cannot unwind through
    ;; this code; runtime shutdown closes the remaining
    ;; native resources. Aborting active native I/O closes its socket.

    (define (serve-one (tcp (Tcp L C)) (connection C)
                       (grace I32)
                       (handler (Fn Request → (Result Response E))))
      (→ (Result Unit (Exchange-Error E)))
      (∀ (L C E))
      (⊨ (Read-Port C) (Write-Port C))
      (let ((result (exchange tcp connection grace handler)))
        (match result
          ((Err _) (ignore ((● tcp close-connection) connection)) result)
          ((Ok _) result))))))
