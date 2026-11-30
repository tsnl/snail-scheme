;; The web as a program on Node reads it, as the capability `Web`: the
;; length of the file at a URL, and parts of it, which HTTP's ranges ask a
;; server for, so a program reads what it needs of a large file and never
;; fetches the rest. Node's fetch makes each request
;; (host/native/web-imports.mjs), over HTTPS or HTTP, following
;; redirects, while the task that asked waits and the others run.
;;
;; `web-size` answers the file's length. `web-parts` answers the
;; bytes of each span of the file, asked for together, in the order given;
;; a span the server cannot answer with exactly those bytes, as when it
;; answers with the whole file instead, is why it has none.
(define-library (snail shell web)
  (export
   Web
   web-size
   web-parts
   Span
   Host-Web
   host-web)
  (import
   (snail core base)
   (only (snail core io) Host)
   (prefix (snail runtime native web) host-)
   (only (snail core task) ticket await))
  (begin

    ;; ---- The capability ----

    ;; `count` bytes of a file, from byte `start`.
    (record Span
      ((start I64)
       (count I64)))

    ;; The length of the file at a URL, and the bytes of each span of it,
    ;; asked for together.
    (typeclass (Web W)
      (declare (web-size (web W) (url String)) (→ (Result I64 String)) (! IO Suspend))
      (declare (web-parts (web W) (url String) (spans (List Span)))
        (→ (List (Result Bytes String))) (! IO Suspend)))

    ;; Node's web, which only a Host makes.
    (enum Host-Web
      (The-Web))

    (define (host-web (host Host)) (→ Host-Web)
      (The-Web))

    (instance (Web Host-Web)
      (define (web-size (web Host-Web) (url String)) (→ (Result I64 String)) (! IO Suspend)
        (native-size url))
      (define (web-parts (web Host-Web) (url String) (spans (List Span)))
        (→ (List (Result Bytes String))) (! IO Suspend)
        (native-parts url spans)))

    ;; ---- Requests ----

    ;; A URL is sent just before the request that takes it starts, and
    ;; nothing between the two lets another task run.

    (define (send-url (url String)) (→ Unit) (! IO)
      (for-each host-argument-character (string->list url))
      (host-argument-end))

    (define (native-size (url String)) (→ (Result I64 String)) (! IO Suspend)
      (let ((id (ticket)))
        (send-url url)
        (host-start-size id)
        (await (list id))
        (answered url (host-finish id) host-held-number)))

    ;; Every part starts, under a ticket of its own, before the task waits,
    ;; once, for all of them; then each is finished in turn, and its bytes
    ;; read before the next is. An empty span asks for nothing.

    (define (native-parts (url String) (spans (List Span)))
      (→ (List (Result Bytes String)))
      (! IO Suspend)
      (let ((ids (map (lambda (span)
                        (if (= (● span count) 0)
                            (None)
                            (let ((id (ticket)))
                              (send-url url)
                              (host-start-part id (● span start) (● span count))
                              (Some id))))
                      spans)))
        (await (concatenate (map (lambda (id)
                                   (match id
                                     ((Some id) (list id))
                                     ((None) (Nil))))
                                 ids)))
        (map (lambda (id)
               (match id
                 ((Some id) (answered url (host-finish id) (lambda () (held-bytes 0))))
                 ((None) (Ok (make-array 0 (i32->u8 0))))))
             ids)))

    ;; ---- Answers ----

    (define (answered (url String) (answer I32) (success (Fn → T ! IO)))
      (→ (Result T String))
      (! IO)
      (∀ (T))
      (if (< answer 0)
          (Err (string-append "cannot read " url ": " (reason (held-text 0))))
          (Ok (success))))

    (define (reason (code String)) (→ String)
      (cond ((= code "NO_RANGES") "the server answers with the whole file, not a part of it")
            ((= code "NO_LENGTH") "the server does not say how long the file is")
            ((= code "WRONG_PART")
             "the server answers with another part than was asked for")
            ((and (> (string-length code) 5) (string-prefix? "HTTP_" code))
             (string-append "the server answers "
                            (substring code 5 (string-length code))))
            (else code)))

    (define (held-bytes (position I32)) (→ Bytes) (! IO)
      (array-generate (i32->i64 (host-held-length position))
                      (lambda (index) (i32->u8 (host-held-byte position (i64->i32 index))))))

    ;; Codes are ASCII.

    (define (held-text (position I32)) (→ String) (! IO)
      (string-generate (i32->i64 (host-held-length position))
                       (lambda (index) (i32->char (host-held-byte position (i64->i32 index))))))))
