;; Concrete TCP and UDP operations, as the capabilities `Tcp` and `Udp`:
;; each is a record of its operations over the types of the values it
;; hands out, so a test makes its own of its own types. A connection is a
;; port, read and written through its type's instances. The host's start
;; an operation that waits on the native host and wait for its completion
;; as a task does, by ticket ((snail core task)'s `through-host`), and
;; answer what went wrong as an Io-Error, with the host's code.
;;
;; An Endpoint is parsed once, by `endpoint`: the type is exported without
;; its case, so holding one is evidence that its address is IPv4 and its
;; port in range, and no host checks either again.
(define-library (snail shell socket)
  (export
   Tcp
   Udp
   host-tcp host-udp
   Endpoint endpoint Endpoint-address Endpoint-port
   Listener
   Connection
   Udp-Socket
   Datagram)
  (import
   (snail core base)
   (only (snail core io) Host Io-Error Read-Port read-some Write-Port write-all)
   (prefix (snail runtime native socket) host-)
   (only (snail core task) through-host))
  (begin

    ;; ---- Endpoints ----

    ;; An IPv4 address, its four octets in one number from 0 to 2^32 - 1,
    ;; most significant first, and a port from 0 to 65535. It is an enum,
    ;; as the handles below are, so no program changes either.
    (enum Endpoint
      (Ipv4-Endpoint
       ((address I64)
        (port I32))))

    ;; The Endpoint for dotted IPv4 text and a port, or EINVAL, the code a
    ;; host gives an address it cannot use.

    (define (endpoint (address String) (port I32)) (→ (Result Endpoint Io-Error))
      (match (ipv4-address address)
        ((Some octets)
         (if (and (>= port 0) (<= port 65535))
             (Ok (Ipv4-Endpoint octets port))
             (Err (invalid "the port is not from 0 to 65535"))))
        ((None) (Err (invalid "the address is not IPv4")))))

    (define (invalid (message String)) (→ Io-Error)
      (new Io-Error (code "EINVAL") (message message)))

    ;; Four decimal octets from 0 to 255 between dots, none with a leading
    ;; zero, as Node's isIPv4 reads an address.

    (define (ipv4-address (text String)) (→ (Option I64))
      (let loop ((chars (string->list text)) (dots 0) (digits 0) (octet 0) (address 0))
        (match chars
          ((Nil) (if (and (= dots 3) (> digits 0)) (Some (+ (* address 256) octet)) (None)))
          ((Cons char rest)
           (let ((next (+ (* octet 10) (digit-value char))))
             (cond ((and (char=? char #\.) (> digits 0) (< dots 3))
                    (loop rest (+ dots 1) 0 0 (+ (* address 256) octet)))
                   ((and (char-numeric? char) (not (and (= digits 1) (= octet 0))) (<= next 255))
                    (loop rest dots (+ digits 1) next address))
                   (else (None))))))))

    ;; The address as dotted text.

    (define (Endpoint-address (endpoint Endpoint)) (→ String)
      (let ((address (address-octets endpoint)))
        (string-join (map (lambda (place) (i64->string (remainder (quotient address place) 256)))
                          (list 16777216 65536 256 1))
                     ".")))

    (define (Endpoint-port (endpoint Endpoint)) (→ I32)
      (match endpoint
        ((Ipv4-Endpoint _ port) port)))

    (define (address-octets (endpoint Endpoint)) (→ I64)
      (match endpoint
        ((Ipv4-Endpoint address _) address)))

    ;; ---- Bounds ----

    ;; What the operations accept, decided here so no host decides it: a
    ;; read of 1 to 65,536 bytes, a datagram of at most 65,507, the most
    ;; an IPv4 datagram carries, and a grace that is not negative. A
    ;; listener keeps at most `accept-backlog` connections no accept has
    ;; claimed, and a UDP socket `datagram-queue` datagrams no receive has
    ;; taken; the host refuses what arrives beyond them.

    (define read-limit (→ I32) 65536)

    (define datagram-limit (→ I32) 65507)

    (define accept-backlog (→ I32) 64)

    (define datagram-queue (→ I32) 32)

    ;; ---- Public values ----

    ;; The host's listeners, connections and UDP sockets are its handles,
    ;; each in a case this library does not export, so no program reads,
    ;; changes or forges one, and a closed one names nothing the host gives
    ;; again.
    (enum Listener
      (Open-Listener
       ((handle I32)
        (port I32))))

    (enum Connection
      (Open-Connection
       ((handle I32))))

    (enum Udp-Socket
      (Open-Udp-Socket
       ((handle I32)
        (port I32))))

    (define (listener-handle (listener Listener)) (→ I32)
      (match listener
        ((Open-Listener handle _) handle)))

    (define (connection-handle (connection Connection)) (→ I32)
      (match connection
        ((Open-Connection handle) handle)))

    (define (udp-handle (socket Udp-Socket)) (→ I32)
      (match socket
        ((Open-Udp-Socket handle _) handle)))

    (record Datagram
      ((peer Endpoint)
       (bytes Bytes)))

    ;; A `Tcp` makes listeners of type L and connections of type C, which
    ;; are ports.
    (record (Tcp L C)
      ((listen (Fn Endpoint → (Result L Io-Error)))
       (listener-port (Fn L → I32))
       (connect (Fn Endpoint → (Result C Io-Error)))
       (accept (Fn L → (Result C Io-Error)))
       (finish-connection (Fn C I32 → (Result Unit Io-Error)))
       (close-listener (Fn L → (Result Unit Io-Error)))
       (close-connection (Fn C → (Result Unit Io-Error)))))

    ;; Node's TCP sockets.
    (define (host-tcp (host Host)) (→ (Tcp Listener Connection))
      (new Tcp
        (listen (lambda (endpoint)
                  (native (lambda (ticket)
                            (host-start-listen ticket
                                               (address-number endpoint)
                                               (Endpoint-port endpoint)
                                               accept-backlog))
                          listening)))
        (listener-port (lambda (listener) (match listener ((Open-Listener _ port) port))))
        (connect (lambda (endpoint)
                   (native (lambda (ticket)
                             (host-start-connect ticket
                                                 (address-number endpoint)
                                                 (Endpoint-port endpoint)))
                           connected)))
        (accept (lambda (listener)
                  (native (lambda (ticket) (host-start-accept ticket (listener-handle listener)))
                          connected)))
        (finish-connection
         (lambda (connection grace)
           (if (>= grace 0)
               (native (lambda (ticket)
                         (host-start-finish-connection ticket (connection-handle connection) grace))
                       done)
               (Err (invalid "a grace is not negative")))))
        (close-listener
         (lambda (listener) (answered (host-close-tcp (listener-handle listener)) done)))
        (close-connection (lambda (connection)
                            (answered (host-close-tcp (connection-handle connection)) done)))))

    ;; A read asks for at most `read-limit` bytes.
    (instance (Read-Port Connection)
      (define (read-some (port Connection) (maximum I64)) (→ (Result (Option Bytes) Io-Error))
        (let ((count (i64->i32 (min (max maximum 1) (i32->i64 read-limit)))))
          (native (lambda (ticket) (host-start-read ticket (connection-handle port) count))
                  held-read))))

    ;; The host may write a part, and the rest is written after it.
    (instance (Write-Port Connection)
      (define (write-all (port Connection) (bytes Bytes)) (→ (Result Unit Io-Error))
        (let loop ((rest bytes))
          (if (= (array-length rest) 0)
              (Ok (unit))
              (match (native
                      (lambda (ticket) (host-start-write ticket (connection-handle port) rest))
                      count)
                ((Ok written) (loop (subarray rest (i32->i64 written) (array-length rest))))
                ((Err error) (Err error)))))))

    ;; A `Udp` makes sockets of type S.
    (record (Udp S)
      ((bind (Fn Endpoint → (Result S Io-Error)))
       (socket-port (Fn S → I32))
       (send (Fn S Endpoint Bytes → (Result I32 Io-Error)))
       (receive (Fn S I32 → (Result Datagram Io-Error)))
       (close-udp (Fn S → (Result Unit Io-Error)))))

    ;; Node's UDP sockets.
    (define (host-udp (host Host)) (→ (Udp Udp-Socket))
      (new Udp
        (bind (lambda (endpoint)
                (native (lambda (ticket)
                          (host-start-bind ticket
                                           (address-number endpoint)
                                           (Endpoint-port endpoint)
                                           datagram-queue))
                        bound)))
        (socket-port (lambda (socket) (match socket ((Open-Udp-Socket _ port) port))))
        (send (lambda (socket peer bytes)
                (cond ((= (Endpoint-port peer) 0) (Err (invalid "a datagram's peer has no port")))
                      ((> (array-length bytes) (i32->i64 datagram-limit))
                       (Err (new Io-Error (code "EMSGSIZE") (message "the datagram is too large"))))
                      (else (native (lambda (ticket)
                                      (host-start-send ticket
                                                       (udp-handle socket)
                                                       (address-number peer)
                                                       (Endpoint-port peer)
                                                       bytes))
                                    count)))))
        (receive (lambda (socket maximum)
                   (if (and (>= maximum 0) (<= maximum datagram-limit))
                       (match (native (lambda (ticket)
                                        (host-start-receive ticket (udp-handle socket) maximum))
                                      held-datagram)
                         ((Ok datagram) datagram)
                         ((Err error) (Err error)))
                       (Err (invalid "a receive is not from 0 to 65507 bytes")))))
        (close-udp (lambda (socket) (answered (host-close-udp (udp-handle socket)) done)))))

    ;; An endpoint crosses to the host as two I32s, its port and its
    ;; address, whose octets the host reads as the I32's unsigned bits.

    (define (address-number (endpoint Endpoint)) (→ I32)
      (i64->i32 (address-octets endpoint)))

    ;; ---- Native answers ----

    ;; An operation that waits on the host: `start` starts it under its
    ;; ticket, and `success` reads its answer when it did not fail.

    (define (native (start (Fn I64 → Unit)) (success (Fn I32 → T)))
      (→ (Result T Io-Error))
      (∀ (T))
      (through-host start (lambda (ticket) (answered (host-finish ticket) success))))

    ;; What the host holds for an answer is read before the next host call
    ;; ((snail runtime native socket) has the table); a failure holds its
    ;; code and its message. A handle in an answer is the shell's from then
    ;; on.

    (define (answered (answer I32) (success (Fn I32 → T))) (→ (Result T Io-Error)) (∀ (T))
      (if (< answer 0)
          (Err (new Io-Error (code (held-text 0)) (message (held-message 1))))
          (Ok (success answer))))

    (define (held-message (position I32)) (→ String)
      (match (utf8->string (held-bytes position))
        ((Ok text) text)
        ((Err _) "")))

    (define (held-bytes (position I32)) (→ Bytes)
      (array-generate (i32->i64 (host-held-length position))
                      (lambda (index) (i32->u8 (host-held-byte position (i64->i32 index))))))

    ;; Error codes and addresses are ASCII.

    (define (held-text (position I32)) (→ String)
      (string-generate (i32->i64 (host-held-length position))
                       (lambda (index) (i32->char (host-held-byte position (i64->i32 index))))))

    (define (listening (handle I32)) (→ Listener)
      (Open-Listener handle (host-held-number)))

    (define (connected (handle I32)) (→ Connection)
      (Open-Connection handle))

    (define (bound (handle I32)) (→ Udp-Socket)
      (Open-Udp-Socket handle (host-held-number)))

    (define (held-read (answer I32)) (→ (Option Bytes))
      (if (= answer 0) (None) (Some (held-bytes 0))))

    ;; Node names a datagram's sender by its dotted text, which `endpoint`
    ;; parses as it would any other.

    (define (held-datagram (_ I32)) (→ (Result Datagram Io-Error))
      (match (endpoint (held-text 0) (host-held-number))
        ((Ok peer) (Ok (new Datagram (peer peer) (bytes (held-bytes 1)))))
        ((Err error) (Err error))))

    (define (count (written I32)) (→ I32) written)

    (define (done (_ I32)) (→ Unit) (unit))))
