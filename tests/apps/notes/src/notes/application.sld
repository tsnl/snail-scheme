(define-library (notes application)
  (export notes)
  (import
   (snail core base)
   (only (snail shell dom page) Page-Dom)
   (only (snail shell fetch page) Page-Fetch)
   (snail core task)
   (snail shell dom)
   (snail shell fetch)
   (snail shell ui)
   (snail shell ui page)
   (snail shell wire))
  (begin
    (record Note
      ((id I64)
       (text String))
      (deriving Serialize Deserialize))

    (record Notes
      ((notes (List Note))
       (draft String)
       (next I64)
       (added I64)
       (server Server)))

    ;; What the server said: its greeting, its answer to the shared notes, and
    ;; the events heard from it.
    (record Server
      ((greeting String)
       (shared String)
       (heard (List String))))

    (define (no-server) (→ Server) (new Server (greeting "") (shared "") (heard (Nil))))

    (record Save
      ((notes (List Note))
       (next I64))
      (deriving Serialize Deserialize))

    (enum Message
      (Typed ((text String)))
      (Pressed ((key String) (at I32)))
      (Add)
      (Bullet)
      (Clear)
      (Cleared)
      (Added ((count I64)))
      (Remove ((id I64)))
      (Load)
      (Loaded ((text String)))
      (Share)
      (Shared ((text String)))
      (Listen)
      (Heard ((stream Stream) (text String)))
      (Ended))

    (define (start (seed I32)) (→ Notes)
      (new Notes (notes (Nil)) (draft "") (next 0) (added 0) (server (no-server))))

    (define (update (model Notes) (message Message))
      (→ (Pair Notes (List (Command Page-Dom Page-Fetch Message))))
      (match message
        ((Typed text) (Pair (Notes-draft-set model text) (Nil)))
        ((Pressed key at) (pressed model key at))
        ((Add) (added model))
        ((Bullet) (Pair model (list (lambda (dom fetch) (bullet dom)))))
        ((Clear) (Pair model (list (lambda (dom fetch) (clear dom)))))
        ((Cleared) (Pair (Notes-notes-set model (Nil)) (Nil)))
        ((Added count) (Pair (Notes-added-set model count) (Nil)))
        ((Remove id)
         (Pair (Notes-notes-set model
                                (filter (lambda (note) (not (= (● note id) id)))
                                        (● model notes))) (Nil)))
        ((Load) (Pair model (list (lambda (dom fetch) (load fetch)))))
        ((Loaded text)
         (Pair (Notes-server-set model (Server-greeting-set (● model server) text)) (Nil)))
        ((Share)
         (Pair model (list (lambda (dom fetch) (share fetch (● model notes) (● model next))))))
        ((Shared text)
         (Pair (Notes-server-set model (Server-shared-set (● model server) text)) (Nil)))
        ((Listen)
         (Pair model (list
                      (lambda (dom fetch)
                        (hear fetch
                              (stream-open fetch "/api/events" (list "message" "note")))))))
        ((Heard stream text)
         (Pair (heard model text) (list (lambda (dom fetch) (hear fetch stream)))))
        ((Ended) (Pair (heard model "ended") (Nil)))))

    (define (pressed (model Notes) (key String) (at I32))
      (→ (Pair Notes (List (Command Page-Dom Page-Fetch Message))))
      (cond ((= key "Enter") (update model (Add)))
            ((= key "Tab")
             (Pair model (list (lambda (dom fetch)
                                 (with-draft dom
                                             (lambda (node)
                                               (insert-text dom node at at "  ")
                                               (unit)))
                                 (Pressed "" 0)))))
            (else (Pair model (Nil)))))

    (define (clear (dom Page-Dom)) (→ Message) (! IO)
      (if (confirm dom "Remove every note?") (Cleared) (Pressed "" 0)))

    (define (heard (model Notes) (text String)) (→ Notes)
      (let ((server (● model server)))
        (Notes-server-set model
                          (Server-heard-set server (append (● server heard) (list text))))))

    ;; ---- The server ----

    (define (load (fetch Page-Fetch)) (→ Message) (! IO Suspend)
      (Loaded (replied (fetch-request fetch "GET" "/api/greeting" (Nil) ""))))

    ;; The notes, a line each, sent with the next id the server should expect.
    (define (share (fetch Page-Fetch) (notes (List Note)) (next I64)) (→ Message) (! IO Suspend)
      (Shared (replied (fetch-request fetch "POST"
                                      "/api/notes"
                                      (list (new Header (name "Content-Type") (value "text/plain"))
                                            (new Header (name "If-Match") (value (repr next))))
                                      (string-join (map (lambda (record) (● record text)) notes)
                                                   (make-string 1 #\newline))))))

    (define (replied (result (Result Reply String))) (→ String)
      (match result
        ((Ok reply) (string-append (repr (● reply status)) " " (● reply body)))
        ((Err why) (string-append "failed: " why))))

    ;; The next event, which the update that hears it waits past.
    (define (hear (fetch Page-Fetch) (stream Stream)) (→ Message) (! IO Suspend)
      (match (stream-next fetch stream)
        ((Some event)
         (Heard stream (string-append (● event kind) ":" (● event data))))
        ((None) (Ended))))

    ;; A note from the draft, unless it is empty, and the command that counts
    ;; it once it has yielded.
    (define (added (model Notes)) (→ (Pair Notes (List (Command Page-Dom Page-Fetch Message))))
      (if (= (● model draft) "")
          (Pair model (Nil))
          (let ((count (+ (● model added) 1)))
            (Pair (new Notes
                    (notes (append (● model notes)
                                   (list (new Note (id (● model next)) (text (● model draft))))))
                    (draft "")
                    (next (+ (● model next) 1))
                    (added (● model added))
                    (server (● model server))) (list (lambda (dom fetch)
                                                       (yield)
                                                       (with-draft dom
                                                                   (lambda (node)
                                                                     (focus-node dom node)))
                                                       (Added count)))))))

    ;; Does `act` to the draft field, if the view still shows it.
    (define (with-draft (dom Page-Dom) (act (Fn Node → Unit ! IO))) (→ Unit) (! IO)
      (match (element-by-id dom "draft")
        ((Some node) (act node))
        ((None) (unit))))

    ;; The field's input event, which inserting fires, carries the new draft;
    ;; the command's own answer leaves it as it is.
    (define (bullet (dom Page-Dom)) (→ Message) (! IO)
      (with-draft dom (lambda (node) (insert-text dom node 0 0 "- ") (unit)))
      (Pressed "" 0))

    (define (view (model Notes)) (→ (Html Message))
      (Element "main"
               (Nil)
               (list (Element "input"
                              (list (Attr "id" "draft")
                                    (Attr "placeholder" "A note")
                                    (String-Property "value" (● model draft))
                                    (On "input"
                                        (list (Value))
                                        (Allow)
                                        (lambda (event) (Typed (● event value))))
                                    (On "keydown"
                                        (list (Key) (Selection))
                                        (Chords (list (new Chord (key "Enter") (modifiers 0))
                                                      (new Chord (key "Tab") (modifiers 0))))
                                        (lambda (event)
                                          (Pressed (● event key)
                                                   (● event selection-start)))))
                              (Nil))
                     (Element "button"
                              (list (Attr "id" "add")
                                    (On "click" (Nil) (Allow) (lambda (event) (Add))))
                              (list (Text "Add")))
                     (Element "button"
                              (list (Attr "id" "bullet")
                                    (On "click" (Nil) (Allow) (lambda (event) (Bullet))))
                              (list (Text "Bullet")))
                     (Element "ul" (list (Attr "id" "notes")) (map note-view (● model notes)))
                     (Element "div"
                              (Nil)
                              (list (button "share" "Share" (Share))
                                    (button "listen" "Listen" (Listen))
                                    (button "clear" "Clear" (Clear))))
                     (Element "p"
                              (list (Attr "id" "greeting"))
                              (list (Text (● (● model server) greeting))))
                     (Element "p"
                              (list (Attr "id" "shared"))
                              (list (Text (● (● model server) shared))))
                     (Element "p"
                              (list (Attr "id" "heard"))
                              (list (Text (string-join (● (● model server) heard) ","))))
                     (Element "p"
                              (list (Attr "id" "added"))
                              (list (Text (string-append (repr (● model added)) " added")))))))

    (define (button (id String) (label String) (message Message)) (→ (Html Message))
      (Element "button"
               (list (Attr "id" id) (On "click" (Nil) (Allow) (lambda (event) message)))
               (list (Text label))))

    (define (note-view (note Note)) (→ (Html Message))
      (Element "li"
               (list (Keyed (repr (● note id))))
               (list (Text (● note text))
                     (Element "button"
                              (list (Attr "id" (string-append "remove-" (repr (● note id))))
                                    (On "click"
                                        (Nil)
                                        (Allow)
                                        (lambda (event) (Remove (● note id)))))
                              (list (Text "Remove"))))))

    (define (save (model Notes)) (→ Save)
      (new Save (notes (● model notes)) (next (● model next))))

    (define (restore (saved Save)) (→ Notes)
      (new Notes
        (notes (● saved notes))
        (draft "")
        (next (● saved next))
        (added 0)
        (server (no-server))))

    (define (window (model Notes)) (→ (List (Attribute Message)))
      (list (On "keydown"
                (Nil)
                (Chords (list (new Chord (key "Escape") (modifiers 0))))
                (lambda (event) (Typed "")))))

    (define (notes) (→ (Interface-Handler Page-Dom Page-Fetch Notes Message))
      (new Interface-Handler
        (initialize start)
        (update update)
        (view view)
        (window window)
        (messages (lambda (model) (list (Load))))
        (save (lambda (model) (serialize (save model))))
        (restore (lambda (bytes) (restore (deserialize bytes))))))))
