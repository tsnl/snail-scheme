;; TCP and UDP. `Tcp` and `Udp` are classes of networks: a type that
;; listens and connects, or binds, and says what its listeners, connections
;; and sockets are, as associated types. `Host-Tcp` and `Host-Udp` are
;; Node's, and a test makes a network of its own. What a program does with
;; a connection or a socket is a class too, `Connection` or
;; `Datagram-Socket`, over the type itself, so code that only serves a
;; connection takes one and no network. A connection is a port besides,
;; read and written through its type's instances. Each of Node's operations
;; starts on the native host and waits for its completion as a task does,
;; by ticket ((snail core task)'s `through-host`), and answers what went
;; wrong as an Io-Error, with the host's code.
;;
;; An Endpoint is parsed once, by `endpoint`: the type is exported without
;; its case, so holding one is evidence that its address is IPv4 and its
;; port in range, and no host checks either again.
(define-library (snail shell socket)
  (export
   Tcp Listener-Of Connection-Of
   tcp-listen listener-port tcp-connect tcp-accept close-listener
   Host-Tcp host-tcp
   Listener
   Tcp-Connection
   Connection finish-connection close-connection
   Udp Socket-Of
   udp-bind
   Host-Udp host-udp
   Udp-Socket
   Datagram-Socket socket-port send-datagram receive-datagram close-socket
   Endpoint endpoint Endpoint-address Endpoint-port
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
             (cond ((and (= char #\.) (> digits 0) (< dots 3))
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

    (enum Tcp-Connection
      (Open-Connection
       ((handle I32))))

    (enum Udp-Socket
      (Open-Udp-Socket
       ((handle I32)
        (port I32))))

    (define (listener-handle (listener Listener)) (→ I32)
      (match listener
        ((Open-Listener handle _) handle)))

    (define (connection-handle (connection Tcp-Connection)) (→ I32)
      (match connection
        ((Open-Connection handle) handle)))

    (define (udp-handle (socket Udp-Socket)) (→ I32)
      (match socket
        ((Open-Udp-Socket handle _) handle)))

    (record Datagram
      ((peer Endpoint)
       (bytes Bytes)))

    ;; ---- TCP ----

    ;; A network that listens and connects, and says what its listeners and
    ;; its connections are. Code that serves is written over any such type,
    ;; so a test hands it a network of its own.
    (typeclass (Tcp T)
      (type (Listener-Of T))
      (type (Connection-Of T))
      (declare (tcp-listen (tcp T) (endpoint Endpoint))
        (→ (Result (Listener-Of T) Io-Error))
        (! IO Suspend))
      (declare (listener-port (tcp T) (listener (Listener-Of T))) (→ I32))
      (declare (tcp-connect (tcp T) (endpoint Endpoint))
        (→ (Result (Connection-Of T) Io-Error))
        (! IO Suspend))
      (declare (tcp-accept (tcp T) (listener (Listener-Of T)))
        (→ (Result (Connection-Of T) Io-Error)) (! IO Suspend))
      (declare (close-listener (tcp T) (listener (Listener-Of T)))
        (→ (Result Unit Io-Error))
        (! IO)))

    ;; Node's TCP, which only a Host makes.
    (enum Host-Tcp
      (The-Tcp))

    (define (host-tcp (host Host)) (→ Host-Tcp)
      (The-Tcp))

    (instance (Tcp Host-Tcp)
      (type (Listener-Of Host-Tcp) Listener)
      (type (Connection-Of Host-Tcp) Tcp-Connection)
      (define (tcp-listen (tcp Host-Tcp) (endpoint Endpoint))
        (→ (Result Listener Io-Error))
        (! IO Suspend)
        (native (lambda (ticket)
                  (host-start-listen ticket
                                     (address-number endpoint)
                                     (Endpoint-port endpoint)
                                     accept-backlog))
                listening))
      (define (listener-port (tcp Host-Tcp) (listener Listener)) (→ I32)
        (match listener
          ((Open-Listener _ port) port)))
      (define (tcp-connect (tcp Host-Tcp) (endpoint Endpoint))
        (→ (Result Tcp-Connection Io-Error)) (! IO Suspend)
        (native (lambda (ticket)
                  (host-start-connect ticket (address-number endpoint) (Endpoint-port endpoint)))
                connected))
      (define (tcp-accept (tcp Host-Tcp) (listener Listener))
        (→ (Result Tcp-Connection Io-Error))
        (! IO Suspend)
        (native (lambda (ticket) (host-start-accept ticket (listener-handle listener)))
                connected))
      (define (close-listener (tcp Host-Tcp) (listener Listener)) (→ (Result Unit Io-Error)) (! IO)
        (answered (host-close-tcp (listener-handle listener)) done)))

    ;; What a connection is besides a port: it is finished, its writes sent
    ;; within a grace in milliseconds, and closed.
    (typeclass (Connection C)
      (declare (finish-connection (connection C) (grace I32))
        (→ (Result Unit Io-Error))
        (! IO Suspend))
      (declare (close-connection (connection C)) (→ (Result Unit Io-Error)) (! IO)))

    (instance (Connection Tcp-Connection)
      (define (finish-connection (connection Tcp-Connection) (grace I32))
        (→ (Result Unit Io-Error)) (! IO Suspend)
        (if (>= grace 0)
            (native (lambda (ticket)
                      (host-start-finish-connection ticket (connection-handle connection) grace))
                    done)
            (Err (invalid "a grace is not negative"))))
      (define (close-connection (connection Tcp-Connection)) (→ (Result Unit Io-Error)) (! IO)
        (answered (host-close-tcp (connection-handle connection)) done)))

    ;; A read asks for at most `read-limit` bytes.
    (instance (Read-Port Tcp-Connection)
      (define (read-some (port Tcp-Connection) (maximum I64))
        (→ (Result (Option Bytes) Io-Error)) (! IO Suspend)
        (let ((count (i64->i32 (min (max maximum 1) (i32->i64 read-limit)))))
          (native (lambda (ticket) (host-start-read ticket (connection-handle port) count))
                  held-read))))

    ;; The host may write a part, and the rest is written after it.
    (instance (Write-Port Tcp-Connection)
      (define (write-all (port Tcp-Connection) (bytes Bytes))
        (→ (Result Unit Io-Error))
        (! IO Suspend)
        (let loop ((rest bytes))
          (if (= (array-length rest) 0)
              (Ok (unit))
              (match (native
                      (lambda (ticket) (host-start-write ticket (connection-handle port) rest))
                      count)
                ((Ok written) (loop (subarray rest (i32->i64 written) (array-length rest))))
                ((Err error) (Err error)))))))

    ;; ---- UDP ----

    ;; A network that binds sockets, and says what its sockets are.
    (typeclass (Udp U)
      (type (Socket-Of U))
      (declare (udp-bind (udp U) (endpoint Endpoint))
        (→ (Result (Socket-Of U) Io-Error))
        (! IO Suspend)))

    ;; Node's UDP, which only a Host makes.
    (enum Host-Udp
      (The-Udp))

    (define (host-udp (host Host)) (→ Host-Udp)
      (The-Udp))

    (instance (Udp Host-Udp)
      (type (Socket-Of Host-Udp) Udp-Socket)
      (define (udp-bind (udp Host-Udp) (endpoint Endpoint))
        (→ (Result Udp-Socket Io-Error))
        (! IO Suspend)
        (native (lambda (ticket)
                  (host-start-bind ticket
                                   (address-number endpoint)
                                   (Endpoint-port endpoint)
                                   datagram-queue))
                bound)))

    ;; A socket that sends and receives datagrams.
    (typeclass (Datagram-Socket S)
      (declare (socket-port (socket S)) (→ I32))
      (declare (send-datagram (socket S) (peer Endpoint) (bytes Bytes))
        (→ (Result I32 Io-Error))
        (! IO Suspend))
      (declare (receive-datagram (socket S) (maximum I32))
        (→ (Result Datagram Io-Error))
        (! IO Suspend))
      (declare (close-socket (socket S)) (→ (Result Unit Io-Error)) (! IO)))

    (instance (Datagram-Socket Udp-Socket)
      (define (socket-port (socket Udp-Socket)) (→ I32)
        (match socket
          ((Open-Udp-Socket _ port) port)))
      (define (send-datagram (socket Udp-Socket) (peer Endpoint) (bytes Bytes))
        (→ (Result I32 Io-Error)) (! IO Suspend)
        (cond ((= (Endpoint-port peer) 0) (Err (invalid "a datagram's peer has no port")))
              ((> (array-length bytes) (i32->i64 datagram-limit))
               (Err (new Io-Error (code "EMSGSIZE") (message "the datagram is too large"))))
              (else (native (lambda (ticket)
                              (host-start-send ticket
                                               (udp-handle socket)
                                               (address-number peer)
                                               (Endpoint-port peer)
                                               bytes))
                            count))))
      (define (receive-datagram (socket Udp-Socket) (maximum I32))
        (→ (Result Datagram Io-Error))
        (! IO Suspend)
        (if (and (>= maximum 0) (<= maximum datagram-limit))
            (match (native (lambda (ticket)
                             (host-start-receive ticket (udp-handle socket) maximum))
                           held-datagram)
              ((Ok datagram) datagram)
              ((Err error) (Err error)))
            (Err (invalid "a receive is not from 0 to 65507 bytes"))))
      (define (close-socket (socket Udp-Socket)) (→ (Result Unit Io-Error)) (! IO)
        (answered (host-close-udp (udp-handle socket)) done)))

    ;; An endpoint crosses to the host as two I32s, its port and its
    ;; address, whose octets the host reads as the I32's unsigned bits.

    (define (address-number (endpoint Endpoint)) (→ I32)
      (i64->i32 (address-octets endpoint)))

    ;; ---- Native answers ----

    ;; An operation that waits on the host: `start` starts it under its
    ;; ticket, and `success` reads its answer when it did not fail.

    (define (native (start (Fn I64 → Unit ! IO)) (success (Fn I32 → T ! IO)))
      (→ (Result T Io-Error)) (! IO Suspend)
      (∀ (T))
      (through-host start (lambda (ticket) (answered (host-finish ticket) success))))

    ;; What the host holds for an answer is read before the next host call
    ;; ((snail runtime native socket) has the table); a failure holds its
    ;; code and its message. A handle in an answer is the shell's from then
    ;; on.

    (define (answered (answer I32) (success (Fn I32 → T ! IO)))
      (→ (Result T Io-Error))
      (! IO)
      (∀ (T))
      (if (< answer 0)
          (Err (new Io-Error (code (held-text 0)) (message (held-message 1))))
          (Ok (success answer))))

    (define (held-message (position I32)) (→ String) (! IO)
      (match (utf8->string (held-bytes position))
        ((Ok text) text)
        ((Err _) "")))

    (define (held-bytes (position I32)) (→ Bytes) (! IO)
      (array-generate (i32->i64 (host-held-length position))
                      (lambda (index) (i32->u8 (host-held-byte position (i64->i32 index))))))

    ;; Error codes and addresses are ASCII.

    (define (held-text (position I32)) (→ String) (! IO)
      (string-generate (i32->i64 (host-held-length position))
                       (lambda (index) (i32->char (host-held-byte position (i64->i32 index))))))

    (define (listening (handle I32)) (→ Listener) (! IO)
      (Open-Listener handle (host-held-number)))

    (define (connected (handle I32)) (→ Tcp-Connection)
      (Open-Connection handle))

    (define (bound (handle I32)) (→ Udp-Socket) (! IO)
      (Open-Udp-Socket handle (host-held-number)))

    (define (held-read (answer I32)) (→ (Option Bytes)) (! IO)
      (if (= answer 0) (None) (Some (held-bytes 0))))

    ;; Node names a datagram's sender by its dotted text, which `endpoint`
    ;; parses as it would any other.

    (define (held-datagram (_ I32)) (→ (Result Datagram Io-Error)) (! IO)
      (match (endpoint (held-text 0) (host-held-number))
        ((Ok peer) (Ok (new Datagram (peer peer) (bytes (held-bytes 1)))))
        ((Err error) (Err error))))

    (define (count (written I32)) (→ I32) written)

    (define (done (_ I32)) (→ Unit) (unit))))
