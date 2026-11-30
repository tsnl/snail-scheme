;; Requests to a server and the streams of events it sends, as a
;; capability, `Fetch`, so an interface's commands can ask and a test can
;; answer for the server. (snail shell fetch page) makes the one over the
;; page's `fetch` and `EventSource`.
(define-library (snail shell fetch)
  (export
   Header
   Reply
   Stream
   unsafe-stream
   stream-id
   Stream-Event
   Fetch
   fetch-request
   fetch-all-bytes
   page-address
   stream-open
   stream-next
   stream-close
   fetch-bytes)
  (import
   (snail core base))
  (begin

    ;; ---- Requests ----

    (record Header
      ((name String)
       (value String)))

    ;; A server's reply, whatever its status, and its body as text.
    (record Reply
      ((status I32)
       (body String)))

    ;; The events a server sends at one URL, as the host receives them. Its
    ;; id is in a case this library does not export, as a DOM node's
    ;; handle is: the `Fetch`'s maker makes one with `unsafe-stream` and
    ;; reads it with `stream-id`.
    (enum Stream
      (Stream-Of
       ((id I32))))

    (define (unsafe-stream (id I32)) (→ Stream)
      (Stream-Of id))

    (define (stream-id (stream Stream)) (→ I32)
      (match stream
        ((Stream-Of id) id)))

    ;; An event a stream heard: its kind, the name the server gave it, or
    ;; "message" when it gave none, and its data.
    (record Stream-Event
      ((kind String)
       (data String)))

    ;; ---- The capability ----

    ;; `request method url headers body` answers the server's reply, or
    ;; why there was none, such as a failed connection. `stream-open url
    ;; kinds` hears the events of the kinds named, and buffers them from
    ;; when it is opened; `stream-next` waits for the next, and answers none
    ;; once the stream is closed, by `stream-close` or for good by the
    ;; server. A dropped connection is not the end: the host connects
    ;; again, as `EventSource` does, and a stream that names the kind
    ;; "error" hears one, with no data, each time. One
    ;; task at a time waits on a stream, so a program reading events keeps
    ;; one command waiting on it, and issues the next from the update that
    ;; handles the event. `fetch-all-bytes urls` answers the body of a GET
    ;; of each URL as bytes, such as a scene's buffers and images, or why
    ;; there was none, a status other than OK among the reasons; the
    ;; requests are made together, and the answers are in the URLs' order.
    ;; `page-address` is the URL
    ;; of the page the program runs in, which relative URLs resolve
    ;; against and whose query can choose what it shows.
    (typeclass (Fetch F)
      (declare (fetch-request (fetch F)
                              (method String)
                              (url String)
                              (headers (List Header))
                              (body String))
        (→ (Result Reply String)) (! IO Suspend))
      (declare (fetch-all-bytes (fetch F) (urls (List String)))
        (→ (List (Result Bytes String)))
        (! IO Suspend))
      (declare (page-address (fetch F)) (→ String) (! IO))
      (declare (stream-open (fetch F) (url String) (kinds (List String))) (→ Stream) (! IO))
      (declare (stream-next (fetch F) (stream Stream)) (→ (Option Stream-Event)) (! IO Suspend))
      (declare (stream-close (fetch F) (stream Stream)) (→ Unit) (! IO)))

    (define (fetch-bytes (fetch F) (url String))
      (→ (Result Bytes String))
      (! IO Suspend)
      (∀ (F))
      (⊨ (Fetch F))
      (list-ref (fetch-all-bytes fetch (list url)) 0))))
