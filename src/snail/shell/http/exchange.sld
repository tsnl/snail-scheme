;; One complete request/response exchange over a `Tcp`.
;; `serve-one` is the whole exchange with one handler. A server that decides
;; between reading and answering calls its halves, `read-request` and
;; `respond`, itself; a failure either returns leaves the connection open,
;; and the caller closes it, as `serve-one` does. `respond` needs only the
;; request's method, so a server can answer a request it could not read.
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
      (Transport-Failure ((error Socket-Error)))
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

    (define (read-chunk (tcp Tcp) (connection Connection) (maximum I64))
      (→ (Result (Option Bytes) (Exchange-Error E)))
      (∀ (E))
      (match ((● tcp read) connection (i64->i32 maximum))
        ((Err error) (Err (Transport-Failure error)))
        ((Ok (None)) (Ok (None)))
        ((Ok (Some bytes))
         (if (and (> (array-length bytes) 0) (<= (array-length bytes) maximum))
             (Ok (Some bytes))
             (Err (Transport-Failure (new Socket-Error (code "EIO"))))))))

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

    (define (read-head (tcp Tcp) (connection Connection))
      (→ (Result Request-Prefix (Exchange-Error E)))
      (∀ (E))
      (let loop ((chunks (ann (Nil) (List Bytes))) (total 0) (state (ann 0 I32)))
        (if (= total head-limit)
            (Err (Protocol-Failure (Head-Too-Large)))
            (match (read-chunk tcp connection (- head-limit total))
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

    (define (read-body (tcp Tcp) (connection Connection) (prefix Request-Prefix))
      (→ (Result Request (Exchange-Error E)))
      (∀ (E))
      (let* ((head (● prefix head)) (expected (● head body-length))
             (initial (● prefix prefix)) (count (min expected (array-length initial))))
        (let loop ((chunks (list (subarray initial 0 count))) (received count))
          (if (= received expected)
              (Ok (new Request (head head) (body (array-concatenate (reverse chunks)))))
              (match (read-chunk tcp connection (min 65536 (- expected received)))
                ((Err error) (Err error))
                ((Ok (None)) (Err (Truncated-Body expected received)))
                ((Ok (Some bytes))
                 (loop (Cons bytes chunks) (+ received (array-length bytes)))))))))

    (define (read-request (tcp Tcp) (connection Connection))
      (→ (Result Request (Exchange-Error E)))
      (∀ (E))
      (match (read-head tcp connection)
        ((Err error) (Err error))
        ((Ok prefix) (read-body tcp connection prefix))))

    ;; ---- Complete response output ----

    (define (write-bytes (tcp Tcp) (connection Connection) (bytes Bytes))
      (→ (Result Unit (Exchange-Error E)))
      (∀ (E))
      ;; Slice sizes follow actual progress: at most 65536 + twice the sent
      ;; bytes are copied, even when a replacement `Tcp` accepts tiny writes.
      (let loop ((offset 0) (limit 65536))
        (if (= offset (array-length bytes))
            (Ok (unit))
            (let ((end (min (array-length bytes) (+ offset limit))))
              (match ((● tcp write) connection (subarray bytes offset end))
                ((Err error) (Err (Transport-Failure error)))
                ((Ok written)
                 (let ((count (i32->i64 written)))
                   (if (or (<= count 0) (> count (- end offset)))
                       (Err (Transport-Failure (new Socket-Error (code "EIO"))))
                       (loop (+ offset count) (min 65536 (* 2 count)))))))))))

    (define (write-response (tcp Tcp) (connection Connection) (grace I32) (parts Response-Parts))
      (→ (Result Unit (Exchange-Error E)))
      (∀ (E))
      (match (write-bytes tcp connection (● parts head))
        ((Err error) (Err error))
        ((Ok _)
         (match (write-bytes tcp connection (● parts body))
           ((Err error) (Err error))
           ((Ok _)
            (match ((● tcp finish-connection) connection grace)
              ((Err error) (Err (Transport-Failure error)))
              ((Ok _) (Ok (unit)))))))))

    ;; Nothing is written unless the whole response encodes. After the
    ;; head and body, the connection finishes within `grace` milliseconds.
    ;; `method` is the request's, or None for a request that could not be
    ;; read, which is answered as a GET is: only HEAD and CONNECT change
    ;; how a response is framed.

    (define (respond (tcp Tcp) (connection Connection)
                     (grace I32)
                     (method (Option String))
                     (response Response))
      (→ (Result Unit (Exchange-Error E)))
      (∀ (E))
      (match (encode-response (match method ((Some name) name) ((None) "GET"))
                              (● response status)
                              (● response headers)
                              (● response body))
        ((Err error) (Err (Protocol-Failure error)))
        ((Ok parts) (write-response tcp connection grace parts))))

    (define (exchange (tcp Tcp) (connection Connection)
                      (grace I32)
                      (handler (Fn Request → (Result Response E))))
      (→ (Result Unit (Exchange-Error E)))
      (∀ (E))
      (match (read-request tcp connection)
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

    (define (serve-one (tcp Tcp) (connection Connection)
                       (grace I32)
                       (handler (Fn Request → (Result Response E))))
      (→ (Result Unit (Exchange-Error E)))
      (∀ (E))
      (let ((result (exchange tcp connection grace handler)))
        (match result
          ((Err _) (ignore ((● tcp close-connection) connection)) result)
          ((Ok _) result))))))
