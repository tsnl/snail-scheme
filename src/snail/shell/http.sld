;; Bounded HTTP/1.1: head syntax and framing, and one complete exchange
;; over a connection. This deliberately supports a subset: ASCII heads,
;; origin-form targets, Content-Length, one exchange, and response streams
;; that end when the connection closes.
(define-library (snail shell http)
  (export
   Header
   Request-Head
   Parsed-Head
   Response-Parts
   Target
   Http-Error
   Malformed
   Unsupported
   Head-Too-Large
   Body-Too-Large
   Invalid-Response
   head-limit
   body-limit
   parse-request-head
   parse-target
   encode-response
   encode-stream-head
   header-values
   Request
   Response
   Exchange-Error
   Protocol-Failure
   Transport-Failure
   Truncated-Head
   Truncated-Body
   Application-Failure
   read-request
   respond
   serve-one)
  (import
   (snail core base)
   (only (snail core io) Io-Error Read-Port read-some Write-Port write-all)
   (snail shell socket))
  (begin

    ;; ---- Public values ----

    (record Header
      ((name String)
       (value String)))

    (record Request-Head
      ((method String)
       (target String)
       (headers (List Header))
       (body-length I64)))

    (record Parsed-Head
      ((request Request-Head)
       (end I64)))

    (record Response-Parts
      ((head Bytes)
       (body Bytes)))

    ;; A decoded origin-form target. The path is its segments after the
    ;; first `/`, each percent-decoded, so `/` is ("") and `/a%2Fb/` is
    ;; ("a/b" ""); the query is its name and value pairs in order.
    (record Target
      ((path (List String))
       (query (List (Pair String String)))))

    (enum Http-Error
      (Malformed ((reason String)))
      (Unsupported ((feature String)))
      (Head-Too-Large)
      (Body-Too-Large)
      (Invalid-Response ((reason String))))

    (define head-limit (→ I64) 16384)

    (define body-limit (→ I64) 8388608)

    ;; ---- Request syntax ----

    (define (digit? (char Char)) (→ Bool)
      (let ((code (char->integer char))) (and (>= code 48) (<= code 57))))

    (define (letter? (char Char)) (→ Bool)
      (let ((code (char->integer char)))
        (or (and (>= code 65) (<= code 90)) (and (>= code 97) (<= code 122)))))

    (define (contains-char? (text String) (char Char)) (→ Bool)
      (match (string-index text char) ((Some _) #t) ((None) #f)))

    (define (token? (text String)) (→ Bool)
      (and (> (string-length text) 0)
           (every? (lambda (char)
                     (or (letter? char) (digit? char) (contains-char? "!#$%&'*+-.^_`|~" char)))
                   (string->list text))))

    (define (lower-ascii (text String)) (→ String)
      (list->string (map (lambda (char)
                           (let ((code (char->integer char)))
                             (integer->char (if (and (>= code 65) (<= code 90)) (+ code 32) code))))
                         (string->list text))))

    (define (field-value? (text String)) (→ Bool)
      (every? (lambda (char)
                (let ((code (char->integer char)))
                  (or (= code 9) (and (>= code 32) (<= code 126)))))
              (string->list text)))

    (define (ows? (char Char)) (→ Bool) (or (= char #\space) (= char #\tab)))

    (define (trim-ows (text String)) (→ String)
      (list->string (reverse (drop-ows (reverse (drop-ows (string->list text)))))))

    (define (drop-ows (chars (List Char))) (→ (List Char))
      (match chars
        ((Cons char rest) (if (ows? char) (drop-ows rest) chars))
        ((Nil) chars)))

    ;; Inspect only the bounded head prefix. Binary body bytes after the empty
    ;; line are not syntax, and even a large supplied body cannot enlarge it.

    (define (head-end (bytes Bytes)) (→ (Result (Option I64) Http-Error))
      (let loop ((index 0))
        (cond ((= index head-limit) (Err (Head-Too-Large)))
              ((= index (array-length bytes)) (Ok (None)))
              (else
               (let ((byte (u8->i32 (array-ref bytes index)))
                     (previous (if (= index 0) 0 (u8->i32 (array-ref bytes (- index 1))))))
                 (cond ((and (= previous 13) (not (= byte 10))) (Err (Malformed "CR without LF")))
                       ((and (= byte 10) (not (= previous 13))) (Err (Malformed "LF without CR")))
                       ((not
                         (or (= byte 9) (= byte 13) (= byte 10) (and (>= byte 32) (<= byte 126))))
                        (Err (Malformed "non-ASCII or control byte in head")))
                       ((and (>= index 3) (= byte 10) (= previous 13)
                             (= (u8->i32 (array-ref bytes (- index 2))) 10)
                             (= (u8->i32 (array-ref bytes (- index 3))) 13))
                        (Ok (Some (+ index 1))))
                       (else (loop (+ index 1)))))))))

    ;; head-end established CRLF and ASCII. Exclude the final empty line.

    (define (head-lines (bytes Bytes) (end I64)) (→ (List String))
      (let loop ((first 0) (index 0) (lines (Nil)))
        (cond ((= first (- end 2)) (reverse lines))
              ((= (u8->i32 (array-ref bytes index)) 13)
               (let ((line (string-generate (- index first)
                                            (lambda (offset)
                                              (i32->char
                                               (u8->i32 (array-ref bytes (+ first offset))))))))
                 (loop (+ index 2) (+ index 2) (Cons line lines))))
              (else (loop first (+ index 1) lines)))))

    (define (hex? (char Char)) (→ Bool)
      (or (digit? char) (contains-char? "abcdefABCDEF" char)))

    ;; RFC 3986's unreserved and sub-delimiter characters, and those a path
    ;; or query may hold besides; `%` begins an escape.

    (define (uri-char? (char Char)) (→ Bool)
      (or (letter? char) (digit? char) (contains-char? "-._~!$&'()*+,;=:@/?" char)))

    (define (target? (text String)) (→ Bool)
      (let ((chars (string->utf32-array text)))
        (let loop ((index 0))
          (if (= index (array-length chars))
              #t
              (let ((char (array-ref chars index)))
                (cond ((= char #\%)
                       (and (< (+ index 2) (array-length chars))
                            (hex? (array-ref chars (+ index 1)))
                            (hex? (array-ref chars (+ index 2))) (loop (+ index 3))))
                      ((uri-char? char) (loop (+ index 1)))
                      (else #f)))))))

    (define (request-line (line String)) (→ (Result (Pair String String) Http-Error))
      (match (string-index line #\space)
        ((None) (Err (Malformed "request line")))
        ((Some first)
         (let ((method (substring line 0 first))
               (rest (substring line (+ first 1) (string-length line))))
           (match (string-index rest #\space)
             ((None) (Err (Malformed "request line")))
             ((Some second)
              (request-target method
                              (substring rest 0 second)
                              (substring rest (+ second 1) (string-length rest)))))))))

    (define (request-target (method String) (target String) (version String))
      (→ (Result (Pair String String) Http-Error))
      (cond ((or (not (token? method)) (= (string-length target) 0))
             (Err (Malformed "method or target")))
            ((not (let ((chars (string->utf32-array version)))
                    (and (= (array-length chars) 8) (string-prefix? "HTTP/" version)
                         (digit? (array-ref chars 5))
                         (= (array-ref chars 6) #\.)
                         (digit? (array-ref chars 7)))))
             (Err (Malformed "HTTP version")))
            ((not (= version "HTTP/1.1")) (Err (Unsupported "HTTP version")))
            ((or (= method "CONNECT") (not (string-prefix? "/" target)))
             (Err (Unsupported "request target form")))
            ((not (target? target)) (Err (Malformed "request target")))
            (else (Ok (Pair method target)))))

    (define (request-headers (lines (List String))) (→ (Result (List Header) Http-Error))
      (let loop ((lines lines) (headers (Nil)))
        (match lines
          ((Nil) (Ok (reverse headers)))
          ((Cons line rest)
           (match (string-index line #\:)
             ((None) (Err (Malformed "header has no colon")))
             ((Some colon)
              (let ((name (substring line 0 colon))
                    (value (trim-ows (substring line (+ colon 1) (string-length line)))))
                (if (token? name)
                    (loop rest (Cons (new Header (name (lower-ascii name)) (value value)) headers))
                    (Err (Malformed "header name"))))))))))

    ;; ---- Request framing ----

    ;; Parsed names are lowercase. Preserve all occurrences in wire order.

    (define (header-values (headers (List Header)) (name String)) (→ (List String))
      (let ((name (lower-ascii name)))
        (map (lambda (record) (● record value))
             (filter (lambda (header) (= (● header name) name)) headers))))

    ;; The check precedes arithmetic, including for thousands of digits.

    (define (decimal (text String) (maximum I64) (excessive Http-Error)) (→ (Result I64 Http-Error))
      (if (= (string-length text) 0)
          (Err (Malformed "empty decimal"))
          (let loop ((digits (string->list text)) (value 0))
            (match digits
              ((Nil) (Ok value))
              ((Cons digit rest)
               (cond ((not (digit? digit)) (Err (Malformed "invalid decimal")))
                     ((> value (quotient (- maximum (digit-value digit)) 10)) (Err excessive))
                     (else (loop rest (+ (* value 10) (digit-value digit))))))))))

    (define (host-name? (name String)) (→ Bool)
      (and (> (string-length name) 0)
           (every? (lambda (char) (or (letter? char) (digit? char) (contains-char? ".-_" char)))
                   (string->list name))))

    (define (host-value (text String)) (→ (Result Unit Http-Error))
      (if (string-prefix? "[" text)
          (Err (Unsupported "IPv6 Host literal"))
          (match (string-index text #\:)
            ((None) (if (host-name? text) (Ok (unit)) (Err (Malformed "Host name"))))
            ((Some colon)
             (if (not (host-name? (substring text 0 colon)))
                 (Err (Malformed "Host name"))
                 (match (decimal (substring text (+ colon 1) (string-length text))
                                 65535
                                 (Malformed "Host port"))
                   ((Err error) (Err error))
                   ((Ok _) (Ok (unit)))))))))

    (define (content-length (headers (List Header))) (→ (Result I64 Http-Error))
      (let ((lengths (header-values headers "content-length"))
            (codings (header-values headers "transfer-encoding")))
        (cond ((and (not (null? lengths)) (not (null? codings)))
               (Err (Malformed "ambiguous body framing")))
              ((not (null? codings)) (Err (Unsupported "Transfer-Encoding")))
              ((not (null? (header-values headers "expect"))) (Err (Unsupported "Expect")))
              (else (match lengths
                      ((Nil) (Ok 0))
                      ((Cons value rest)
                       (if (null? rest) (decimal value body-limit (Body-Too-Large))
                           (Err (Malformed "duplicate Content-Length")))))))))

    (define (framed-request (line (Pair String String)) (headers (List Header)))
      (→ (Result Request-Head Http-Error))
      (match (header-values headers "host")
        ((Cons host rest)
         (if (not (null? rest))
             (Err (Malformed "duplicate Host"))
             (match (host-value host)
               ((Err error) (Err error))
               ((Ok _) (match (content-length headers)
                         ((Err error) (Err error))
                         ((Ok count)
                          (Ok
                           (new Request-Head
                             (method (● line first))
                             (target (● line second))
                             (headers headers)
                             (body-length count)))))))))
        ((Nil) (Err (Malformed "missing Host")))))

    (define (complete-head (lines (List String))) (→ (Result Request-Head Http-Error))
      (match lines
        ((Nil) (Err (Malformed "missing request line")))
        ((Cons first rest)
         (match (request-line first)
           ((Err error) (Err error))
           ((Ok line) (match (request-headers rest)
                        ((Err error) (Err error))
                        ((Ok headers) (framed-request line headers))))))))

    (define (parse-request-head (bytes Bytes)) (→ (Result (Option Parsed-Head) Http-Error))
      (match (head-end bytes)
        ((Err error) (Err error))
        ((Ok end) (match end
                    ((None) (Ok (None)))
                    ((Some end) (match (complete-head (head-lines bytes end))
                                  ((Err error) (Err error))
                                  ((Ok request)
                                   (Ok (Some (new Parsed-Head (request request) (end end)))))))))))

    ;; ---- Request targets ----

    ;; Every piece between separators, empty ones included.

    (define (split-on (text String) (separator Char)) (→ (List String))
      (match (string-index text separator)
        ((Some at) (Cons (substring text 0 at)
                         (split-on (substring text (+ at 1) (string-length text)) separator)))
        ((None) (list text))))

    (define (hex-value (char Char)) (→ I32)
      (let ((code (char->i32 char)))
        (cond ((<= code 57) (- code 48))
              ((<= code 70) (- code 55))
              (else (- code 87)))))

    ;; The byte that the `%` at `index` escapes, if two hex digits follow it.

    (define (escaped-byte (chars (Array Char)) (index I64)) (→ (Option U8))
      (if (and (< (+ index 2) (array-length chars))
               (hex? (array-ref chars (+ index 1)))
               (hex? (array-ref chars (+ index 2))))
          (Some (i32->u8 (+ (* 16 (hex-value (array-ref chars (+ index 1))))
                            (hex-value (array-ref chars (+ index 2))))))
          (None)))

    ;; Strict percent-decoding: each `%` begins two hex digits, every other
    ;; character is a URI character, and the bytes are UTF-8. In a query's
    ;; form encoding `+` is a space, decided before decoding, so `%2B` is
    ;; still a plus.

    (define (percent-decode (text String) (form Bool)) (→ (Result String Http-Error))
      (let ((chars (string->utf32-array text)))
        (let loop ((index 0) (bytes (Nil)))
          (if (= index (array-length chars))
              (match (utf8->string (list->array (reverse bytes)))
                ((Ok decoded) (Ok decoded))
                ((Err _) (Err (Malformed "request target is not UTF-8"))))
              (let ((char (array-ref chars index)))
                (cond ((= char #\%) (match (escaped-byte chars index)
                                      ((Some byte) (loop (+ index 3) (Cons byte bytes)))
                                      ((None) (Err (Malformed "percent escape")))))
                      ((not (uri-char? char)) (Err (Malformed "request target")))
                      ((and form (= char #\+)) (loop (+ index 1) (Cons (i32->u8 32) bytes)))
                      (else (loop (+ index 1) (Cons (i32->u8 (char->i32 char)) bytes)))))))))

    ;; The URL standard's path rules, which `new URL` applies: after
    ;; decoding, so that `%2e%2e` is one too, `..` removes the segment before
    ;; it and `.` removes itself, and either one, last, leaves an empty
    ;; final segment, so `/a/b/..` is `/a/`.

    (define (dot-step (segment String) (final Bool) (segments (List String))) (→ (List String))
      (cond ((= segment ".") (if final (Cons "" segments) segments))
            ((= segment "..")
             (if final (Cons "" (list-drop segments 1)) (list-drop segments 1)))
            (else (Cons segment segments))))

    (define (path-segments (text String)) (→ (Result (List String) Http-Error))
      (let loop ((pieces (split-on text #\/)) (segments (Nil)))
        (match pieces
          ((Nil) (Ok (reverse segments)))
          ((Cons piece rest)
           (match (percent-decode piece #f)
             ((Err error) (Err error))
             ((Ok segment) (loop rest (dot-step segment (null? rest) segments))))))))

    ;; The first `=` separates a name from its value; with none, the value
    ;; is empty.

    (define (query-pair (piece String)) (→ (Result (Pair String String) Http-Error))
      (let* ((length (string-length piece))
             (equals (match (string-index piece #\=) ((Some index) index) ((None) length))))
        (match (percent-decode (substring piece 0 equals) #t)
          ((Err error) (Err error))
          ((Ok name) (match (percent-decode (substring piece (min (+ equals 1) length) length) #t)
                       ((Err error) (Err error))
                       ((Ok value) (Ok (Pair name value))))))))

    ;; The URL standard's form decoding, which URLSearchParams applies: `&`
    ;; separates pairs, and empty pieces are skipped.

    (define (query-pairs (text String)) (→ (Result (List (Pair String String)) Http-Error))
      (let loop ((pieces (filter (lambda (piece) (> (string-length piece) 0)) (split-on text #\&)))
                 (pairs (Nil)))
        (match pieces
          ((Nil) (Ok (reverse pairs)))
          ((Cons piece rest)
           (match (query-pair piece)
             ((Err error) (Err error))
             ((Ok pair) (loop rest (Cons pair pairs))))))))

    ;; The path runs to the first `?`, and the query follows it. A target
    ;; with no `/` first is not origin-form, as the head parser decides too.

    (define (parse-target (text String)) (→ (Result Target Http-Error))
      (if (not (string-prefix? "/" text))
          (Err (Unsupported "request target form"))
          (let* ((length (string-length text))
                 (end (match (string-index text #\?) ((Some index) index) ((None) length))))
            (match (path-segments (substring text 1 end))
              ((Err error) (Err error))
              ((Ok path) (match (query-pairs (substring text (min (+ end 1) length) length))
                           ((Err error) (Err error))
                           ((Ok query) (Ok (new Target (path path) (query query))))))))))

    ;; ---- Response encoding ----

    (define (controlled-header? (name String)) (→ Bool)
      (member? name (list "content-length" "transfer-encoding" "connection" "trailer" "upgrade")))

    (define (response-fields (headers (List Header)) (remaining I64))
      (→ (Result (List String) Http-Error))
      (let loop ((headers headers) (remaining remaining) (lines (Nil)))
        (match headers
          ((Nil) (Ok (reverse lines)))
          ((Cons header rest)
           (let ((name (● header name)) (value (● header value)))
             (cond ((or (> (string-length name) remaining)
                        (> (string-length value) (- (- remaining (string-length name)) 4)))
                    (Err (Head-Too-Large)))
                   ((or (not (token? name)) (not (field-value? value)))
                    (Err (Invalid-Response "header name or value")))
                   (else (let ((name (lower-ascii name)))
                           (if (controlled-header? name)
                               (Err (Invalid-Response "application framing header"))
                               (loop rest
                                     (- (- (- remaining (string-length name)) (string-length value))
                                        4)
                                     (Cons (string-append name ": " value "\r\n") lines)))))))))))

    ;; The status line and the one connection field every response has.

    (define (status-lines (status I32)) (→ String)
      (string-append "HTTP/1.1 " (repr status) " \r\nConnection: close\r\n"))

    (define (response-prefix (status I32) (count I64)) (→ String)
      (string-append (status-lines status)
                     (if (or (= status 204) (= status 304)) ""
                         (string-append "Content-Length: "
                                        (repr (if (= status 205) 0 count))
                                        "\r\n"))))

    (define (response-body (method String) (status I32) (bytes Bytes)) (→ Bytes)
      (if (or (= method "HEAD") (= status 204) (= status 205) (= status 304)) #u8() bytes))

    ;; The head after `prefix`: the fields, then the empty line. Every
    ;; character is ASCII, which response-fields established, so each is
    ;; one byte.

    (define (head-bytes (prefix String) (headers (List Header))) (→ (Result Bytes Http-Error))
      (match (response-fields headers (- (- head-limit (string-length prefix)) 2))
        ((Err error) (Err error))
        ((Ok fields)
         (let ((head (string-concatenate (Cons prefix (append fields (list "\r\n"))))))
           (Ok (string->utf8 head))))))

    (define (encode-response (method String) (status I32) (headers (List Header)) (bytes Bytes))
      (→ (Result Response-Parts Http-Error))
      (cond ((or (not (token? method)) (< status 200) (> status 599))
             (Err (Invalid-Response "method or final status")))
            ((and (= method "CONNECT") (< status 300)) (Err (Unsupported "CONNECT tunnel")))
            (else
             (match (head-bytes (response-prefix status (array-length bytes)) headers)
               ((Err error) (Err error))
               ((Ok head)
                (Ok
                 (new Response-Parts (head head) (body (response-body method status bytes)))))))))

    ;; ---- Streaming responses ----

    ;; A head with no Content-Length, for a body that is every byte written
    ;; after it until the server closes the connection (RFC 9112 §6.3, rule
    ;; 8), as an event stream's is. Statuses that forbid a body have no
    ;; stream, and neither does HEAD, which the caller answers with
    ;; encode-response instead.

    (define (encode-stream-head (status I32) (headers (List Header))) (→ (Result Bytes Http-Error))
      (if (or (< status 200) (> status 599) (member? status (list 204 205 304)))
          (Err (Invalid-Response "streaming status"))
          (head-bytes (status-lines status) headers)))

    ;; ---- Exchanges ----

    ;; One complete request/response exchange over a connection: any port
    ;; read and written through its instances, which is a `Connection`
    ;; besides, so that it is finished and closed. `serve-one` is the whole exchange with one handler. A server
    ;; that decides between reading and answering calls its halves,
    ;; `read-request` and `respond`, itself; a failure either returns leaves
    ;; the connection open, and the caller closes it, as `serve-one` does.
    ;; `respond` needs only the request's method, so a server can answer a
    ;; request it could not read.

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
      (→ (Result (Option Bytes) (Exchange-Error E))) (! IO Suspend)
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
            (Pair index state)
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
      (→ (Result Request-Prefix (Exchange-Error E))) (! IO Suspend)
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
      (→ (Result Request (Exchange-Error E))) (! IO Suspend)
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
      (→ (Result Request (Exchange-Error E))) (! IO Suspend)
      (∀ (C E))
      (⊨ (Read-Port C))
      (match (read-head connection)
        ((Err error) (Err error))
        ((Ok prefix) (read-body connection prefix))))

    ;; ---- Complete response output ----

    (define (write-response (connection C) (grace I32) (parts Response-Parts))
      (→ (Result Unit (Exchange-Error E))) (! IO Suspend)
      (∀ (C E))
      (⊨ (Write-Port C) (Connection C))
      (match (result-let* ((_ (write-all connection (● parts head)))
                           (_ (write-all connection (● parts body))))
               (finish-connection connection grace))
        ((Err error) (Err (Transport-Failure error)))
        ((Ok _) (Ok (unit)))))

    ;; Nothing is written unless the whole response encodes. After the
    ;; head and body, the connection finishes within `grace` milliseconds.
    ;; `method` is the request's, or None for a request that could not be
    ;; read, which is answered as a GET is: only HEAD and CONNECT change
    ;; how a response is framed.

    (define (respond (connection C)
                     (grace I32)
                     (method (Option String))
                     (response Response))
      (→ (Result Unit (Exchange-Error E))) (! IO Suspend)
      (∀ (C E))
      (⊨ (Write-Port C) (Connection C))
      (match (encode-response (match method ((Some name) name) ((None) "GET"))
                              (● response status)
                              (● response headers)
                              (● response body))
        ((Err error) (Err (Protocol-Failure error)))
        ((Ok parts) (write-response connection grace parts))))

    (define (exchange (connection C)
                      (grace I32)
                      (handler (Fn Request → (Result Response E) ! Suspend)))
      (→ (Result Unit (Exchange-Error E))) (! IO Suspend)
      (∀ (C E))
      (⊨ (Read-Port C) (Write-Port C) (Connection C))
      (match (read-request connection)
        ((Err error) (Err error))
        ((Ok request)
         (match (handler request)
           ((Err error) (Err (Application-Failure error)))
           ((Ok response)
            (respond connection
                     grace
                     (Some (● (● request head) method))
                     response))))))

    ;; Exclusive use is a calling convention the checker does not enforce.
    ;; Returned failures close here. A trap elsewhere cannot unwind through
    ;; this code; runtime shutdown closes the remaining
    ;; native resources. Aborting active native I/O closes its socket.

    (define (serve-one (connection C)
                       (grace I32)
                       (handler (Fn Request → (Result Response E) ! Suspend)))
      (→ (Result Unit (Exchange-Error E))) (! IO Suspend)
      (∀ (C E))
      (⊨ (Read-Port C) (Write-Port C) (Connection C))
      (let ((result (exchange connection grace handler)))
        (match result
          ((Err _) (ignore (close-connection connection)) result)
          ((Ok _) result))))

    ))
