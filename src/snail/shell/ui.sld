;; User interfaces in the shape Elm gave them. An interface is a model, a
;; `view` from the model to a tree of `Html`, and an `update` from the
;; model and a message to the next model and the commands it starts. The
;; tree is plain data: `run-ui` shows it in the document through a `Dom`,
;; and after each update changes only what differs from the tree
;; it showed before, so a node keeps its identity, and with it the focus,
;; selection and scroll the page gave it, for as long as the view keeps it.
;; Events come back as messages: a listener holds a function from what its
;; event carried to a message, which stays in `snail-scheme`, as the host sees
;; only the listener's id. A command is work, run as a task, whose
;; answer is a message: it sends the answer to the interface's stream and
;; wakes the interface's task, the only one that waits on the document.
;; The window is no node of the tree, so the listeners on it, for what
;; reaches the whole page, are a list of their own the model gives; and an
;; interface may start with messages, to start the commands it needs
;; before anything happens.
;;
;; A program with a loop of its own, as a scene has for its HUD ((snail
;; shell app)), shows trees itself: `patch-children` keeps a node's
;; children equal to a list of trees, and `listener-table` finds the
;; function of a listener that fired.
(define-library (snail shell ui)
  (export
   Html
   Element
   Text
   Attribute
   Attr
   String-Property
   Number-Property
   Flag-Property
   On
   Keyed
   map-html
   Shown
   patch-children
   listener-table
   Root
   render-root
   render!
   root-message
   run-ui)
  (import
   (snail core base)
   (snail core table)
   (snail core task)
   (only (snail runtime channel) channel-sender channel-stream
         Channel
         Sender
         make-channel
         send
         close-sender
         stream-poll
         Stream-Item)
   (snail shell dom))
  (begin

    ;; ---- Trees ----

    ;; An element, or a text. An element's `Keyed` attribute tells it apart
    ;; from its siblings from one view to the next, so it keeps its node
    ;; when they move; siblings' keys differ. Children without one are
    ;; matched by their place among the others without one.
    (enum (Html M)
      (Element ((tag String)
                (attributes (List (Attribute M)))
                (children (List (Html M)))))
      (Text ((text String))))

    ;; An attribute, a property of one of the three kinds, a listener, or
    ;; the element's key. An attribute or property the view leaves out is
    ;; cleared: an attribute removed, a property set to "", 0 or false.
    (enum (Attribute M)
      (Attr ((name String) (value String)))
      (String-Property ((name String) (value String)))
      (Number-Property ((name String) (value F64)))
      (Flag-Property ((name String) (value Bool)))
      (On ((event String)
           (captures (List Capture))
           (prevent Prevent)
           (message (Fn Event → M))))
      (Keyed ((key String))))

    ;; A component keeps its own message type. Only its event listeners need
    ;; wrapping when its tree is embedded in a larger application.

    (define (map-html (wrap (Fn A → B)) (html (Html A))) (→ (Html B)) (∀ (A B))
      (match html
        ((Text text) (Text text))
        ((Element tag attributes children)
         (Element tag (map (lambda (attribute) (map-attribute wrap attribute)) attributes)
                  (map (lambda (child) (map-html wrap child)) children)))))

    (define (map-attribute (wrap (Fn A → B)) (attribute (Attribute A)))
      (→ (Attribute B))
      (∀ (A B))
      (match attribute
        ((Attr name value) (Attr name value))
        ((String-Property name value) (String-Property name value))
        ((Number-Property name value) (Number-Property name value))
        ((Flag-Property name value) (Flag-Property name value))
        ((Keyed key) (Keyed key))
        ((On name captures prevent message)
         (On name captures prevent (lambda (event) (wrap (message event)))))))

    ;; ---- What is shown ----

    ;; The tree as the document holds it: each node's handle beside what
    ;; the view said of it, and an element's listeners by event.
    (enum (Shown M)
      (Shown-Element ((node Node)
                      (tag String)
                      (attributes (List (Attribute M)))
                      (listeners (List (Pair String Listener)))
                      (children (List (Shown M)))))
      (Shown-Text ((node Node) (text String))))

    ;; A game owns its event loop. Its root keeps the last view between draws.
    (record (Root D M)
      ((dom D)
       (parent Node)
       (shown (List (Shown M)))))
    (define (render-root (dom D) (parent Node)) (→ (Root D M)) (∀ (M D)) (⊨ (Dom D))
      (new Root (dom dom) (parent parent) (shown (Nil))))
    (define (render! (root (Root D M)) (children (List (Html M))))
      (→ Unit)
      (! IO)
      (∀ (M D))
      (⊨ (Dom D))
      (set! (● root shown) (patch-children (● root dom) (● root parent) (● root shown) children)))
    (define (root-message (root (Root D M)) (id I32) (event Event)) (→ (Option M)) (∀ (M D))
      (match (table-ref (listener-table (● root shown)) (repr id))
        ((Some message) (Some (message event)))
        (_ (None))))

    (define (shown-node (shown (Shown M))) (→ Node) (∀ (M))
      (match shown
        ((Shown-Element node _ _ _ _) node)
        ((Shown-Text node _) node)))

    ;; A shown node's handle as a table's key.

    (define (node-name (shown (Shown M))) (→ String) (∀ (M))
      (repr (node-handle (shown-node shown))))

    (define (key-of (attributes (List (Attribute M)))) (→ String) (∀ (M))
      (match attributes
        ((Cons (Keyed key) _) key)
        ((Cons _ rest) (key-of rest))
        ((Nil) "")))

    ;; ---- Creating ----

    (define (create (dom D) (html (Html M))) (→ (Shown M)) (! IO) (∀ (M D)) (⊨ (Dom D))
      (match html
        ((Text text) (Shown-Text (create-text dom text) text))
        ((Element tag attributes children)
         (check-keys children)
         (let ((node (create-element dom tag)))
           (for-each (lambda (attribute) (apply-attribute dom node attribute)) attributes)
           (let ((shown (map (lambda (html) (create dom html)) children)))
             (for-each (lambda (child) (insert-node dom node (shown-node child) (None))) shown)
             (Shown-Element node tag attributes (listen-all dom node attributes) shown))))))

    (define (apply-attribute (dom D) (node Node) (attribute (Attribute M)))
      (→ Unit) (! IO)
      (∀ (M D)) (⊨ (Dom D))
      (match attribute
        ((Attr name value) (set-attribute dom node name value))
        ((String-Property name value) (set-string-property dom node name value))
        ((Number-Property name value) (set-number-property dom node name value))
        ((Flag-Property name value) (set-flag-property dom node name value))
        (_ (unit))))

    (define (listen-all (dom D) (node Node) (attributes (List (Attribute M))))
      (→ (List (Pair String Listener))) (! IO)
      (∀ (M D)) (⊨ (Dom D))
      (match attributes
        ((Cons (On event captures prevent _) rest)
         (Cons (Pair event (listen dom node event captures prevent))
               (listen-all dom node rest)))
        ((Cons _ rest) (listen-all dom node rest))
        ((Nil) (Nil))))

    ;; ---- Patching ----

    ;; Tags and keys already match. Keep the DOM handles and install the new
    ;; message functions even when every visible property is unchanged.
    (define (patch-matched (dom D) (shown (Shown M)) (html (Html M)))
      (→ (Shown M)) (! IO)
      (∀ (M D))
      (⊨ (Dom D))
      (match (Pair shown html)
        ((Pair (Shown-Text node text) (Text updated))
         (unless (= text updated) (set-text dom node updated))
         (Shown-Text node updated))
        ((Pair (Shown-Element node tag attributes listeners children)
               (Element _ new-attributes new-children))
         (patch-attributes dom node attributes new-attributes)
         (Shown-Element node
                        tag
                        new-attributes
                        (patch-listeners dom node attributes listeners new-attributes)
                        (patch-children dom node children new-children)))
        (_ (panic "internal error: a match of different kinds"))))

    (define (matches? (shown (Shown M)) (html (Html M))) (→ Bool) (∀ (M))
      (match (Pair shown html)
        ((Pair (Shown-Text _ _) (Text _)) #t)
        ((Pair (Shown-Element _ tag attributes _ _) (Element new-tag new-attributes _))
         (and (= tag new-tag) (= (key-of attributes) (key-of new-attributes))))
        (_ #f)))

    ;; Each attribute and property the view now gives a value other than
    ;; the one it gave is set, and each it no longer gives is cleared.

    (define (patch-attributes (dom D)
                              (node Node)
                              (old (List (Attribute M)))
                              (updated (List (Attribute M))))
      (→ Unit) (! IO)
      (∀ (M D)) (⊨ (Dom D))
      (for-each (lambda (attribute)
                  (unless (any? (lambda (before) (same-value? before attribute)) old)
                    (apply-attribute dom node attribute)))
                updated)
      (for-each (lambda (attribute)
                  (unless (any? (lambda (after) (same-name? attribute after)) updated)
                    (clear-attribute dom node attribute)))
                old))

    (define (same-name? (a (Attribute M)) (b (Attribute M))) (→ Bool) (∀ (M))
      (match (Pair a b)
        ((Pair (Attr x _) (Attr y _)) (= x y))
        ((Pair (String-Property x _) (String-Property y _)) (= x y))
        ((Pair (Number-Property x _) (Number-Property y _)) (= x y))
        ((Pair (Flag-Property x _) (Flag-Property y _)) (= x y))
        (_ #f)))

    (define (same-value? (a (Attribute M)) (b (Attribute M))) (→ Bool) (∀ (M))
      (and (same-name? a b)
           (match (Pair a b)
             ((Pair (Attr _ x) (Attr _ y)) (= x y))
             ((Pair (String-Property _ x) (String-Property _ y)) (= x y))
             ((Pair (Number-Property _ x) (Number-Property _ y)) (= x y))
             ((Pair (Flag-Property _ x) (Flag-Property _ y)) (= x y))
             (_ #f))))

    (define (clear-attribute (dom D) (node Node) (attribute (Attribute M)))
      (→ Unit) (! IO)
      (∀ (M D)) (⊨ (Dom D))
      (match attribute
        ((Attr name _) (set-attribute dom node name ""))
        ((String-Property name _) (set-string-property dom node name ""))
        ((Number-Property name _) (set-number-property dom node name 0.0))
        ((Flag-Property name _) (set-flag-property dom node name #f))
        (_ (unit))))

    ;; A listener stays while the view keeps its event, captures and
    ;; prevention; its function may change, since only the table holds it.

    (define (patch-listeners (dom D) (node Node)
                             (old (List (Attribute M)))
                             (listeners (List (Pair String Listener)))
                             (updated (List (Attribute M))))
      (→ (List (Pair String Listener))) (! IO)
      (∀ (M D)) (⊨ (Dom D))
      (for-each (lambda (pair)
                  (unless (kept-listener? (● pair first) old updated)
                    (unlisten dom (● pair second))))
                listeners)
      (append (filter (lambda (pair) (kept-listener? (● pair first) old updated)) listeners)
              (listen-all dom node
                          (filter (lambda (attribute)
                                    (match attribute
                                      ((On event _ _ _) (not (kept-listener? event old updated)))
                                      (_ #f)))
                                  updated))))

    (define (kept-listener? (event String)
                            (old (List (Attribute M)))
                            (updated (List (Attribute M))))
      (→ Bool)
      (∀ (M))
      (match (Pair (listening event old) (listening event updated))
        ((Pair (Some (On _ captures prevent _)) (Some (On _ new-captures new-prevent _)))
         (and (= (capture-bits captures) (capture-bits new-captures))
              (same-prevent? prevent new-prevent)))
        (_ #f)))

    (define (listening (event String) (attributes (List (Attribute M))))
      (→ (Option (Attribute M)))
      (∀ (M))
      (find (lambda (attribute)
              (match attribute
                ((On name _ _ _) (= name event))
                (_ #f)))
            attributes))

    (define (same-prevent? (a Prevent) (b Prevent)) (→ Bool)
      (match (Pair a b)
        ((Pair (Allow) (Allow)) #t)
        ((Pair (Always) (Always)) #t)
        ((Pair (Chords x) (Chords y))
         (and (= (length x) (length y)) (every? same-chord? (zip x y))))
        (_ #f)))

    (define (same-chord? (pair (Pair Chord Chord))) (→ Bool)
      (match pair
        ((Pair a b)
         (and (= (● a key) (● b key)) (= (● a modifiers) (● b modifiers))))))

    ;; ---- Children ----

    ;; A child with a key takes the old child with that key, and one
    ;; without takes the old child at its place among those without, when
    ;; they match; any other is new. The old children not taken are
    ;; removed, which leaves the document holding the taken ones in their
    ;; old order, and then the children are put in their new order.

    (define (patch-children (dom D)
                            (parent Node)
                            (old (List (Shown M)))
                            (updated (List (Html M))))
      (→ (List (Shown M))) (! IO)
      (∀ (M D)) (⊨ (Dom D))
      (if (aligned? old updated) (patch-aligned dom old updated)
          (place-children dom parent old updated)))

    ;; When the same tags and keys occupy the same slots there is no placement
    ;; work. Diff their properties and descendants without building a key index.
    (define (aligned? (old (List (Shown M))) (updated (List (Html M)))) (→ Bool) (∀ (M))
      (match old
        ((Nil) (null? updated))
        ((Cons child rest)
         (match updated ((Cons html tail) (and (matches? child html) (aligned? rest tail)))
                ((Nil) #f)))))
    (define (patch-aligned (dom D) (old (List (Shown M))) (updated (List (Html M))))
      (→ (List (Shown M))) (! IO) (∀ (M D)) (⊨ (Dom D))
      (match old
        ((Nil) (Nil))
        ((Cons child rest)
         (match updated
           ((Cons html tail) (Cons (patch-matched dom child html) (patch-aligned dom rest tail)))
           ((Nil) (panic "internal error: missing aligned child"))))))

    (define (place-children (dom D)
                            (parent Node)
                            (old (List (Shown M)))
                            (updated (List (Html M))))
      (→ (List (Shown M))) (! IO) (∀ (M D)) (⊨ (Dom D))
      (let* ((pairs (taking old updated))
             (taken (taken-names pairs))
             (children (map (lambda (pair)
                              (match (● pair first)
                                ((Some shown) (patch-matched dom shown (● pair second)))
                                ((None) (create dom (● pair second)))))
                            pairs)))
        (for-each (lambda (shown)
                    (unless (table-contains? taken (node-name shown))
                      (remove-node dom (shown-node shown))))
                  old)
        (order dom parent
               (reverse children)
               (reverse (filter (lambda (shown) (table-contains? taken (node-name shown))) old))
               taken
               (None))
        children))

    ;; Each new child with the old child it takes: the one with its key,
    ;; or for a child without one, the next old child without one, when
    ;; it matches.

    (define (check-keys (children (List (Html M)))) (→ Unit) (∀ (M))
      (let ((keys (filter (lambda (key) (not (= key ""))) (map html-key children))))
        (unless (= (length keys) (length (delete-duplicates = keys)))
          (panic "two children have the same key"))))
    (define (taking (old (List (Shown M))) (updated (List (Html M))))
      (→ (List (Pair (Option (Shown M)) (Html M))))
      (∀ (M))
      (check-keys updated)
      (taking-from (fold-left (lambda (keyed shown)
                                (if (= (shown-key shown) "")
                                    keyed
                                    (table-set keyed (shown-key shown) shown)))
                              (empty-table)
                              old)
                   (filter (lambda (shown) (= (shown-key shown) "")) old)
                   updated))

    (define (taking-from (keyed (Table (Shown M)))
                         (unkeyed (List (Shown M)))
                         (updated (List (Html M))))
      (→ (List (Pair (Option (Shown M)) (Html M))))
      (∀ (M))
      (match updated
        ((Cons html rest)
         (if (= (html-key html) "")
             (match unkeyed
               ((Cons first others)
                (Cons (Pair (matching first html) html)
                      (taking-from keyed others rest)))
               ((Nil)
                (Cons (Pair (None) html) (taking-from keyed unkeyed rest))))
             (Cons (Pair (match (table-ref keyed (html-key html))
                           ((Some shown) (matching shown html))
                           ((None) (None))) html)
                   (taking-from keyed unkeyed rest))))
        ((Nil) (Nil))))

    (define (matching (shown (Shown M)) (html (Html M))) (→ (Option (Shown M))) (∀ (M))
      (if (matches? shown html) (Some shown) (None)))

    (define (taken-names (pairs (List (Pair (Option (Shown M)) (Html M))))) (→ (Table Bool)) (∀ (M))
      (fold-left (lambda (taken pair)
                   (match (● pair first)
                     ((Some shown) (table-set taken (node-name shown) #t))
                     ((None) taken)))
                 (empty-table)
                 pairs))

    (define (shown-key (shown (Shown M))) (→ String) (∀ (M))
      (match shown
        ((Shown-Element _ _ attributes _ _) (key-of attributes))
        ((Shown-Text _ _) "")))

    (define (html-key (html (Html M))) (→ String) (∀ (M))
      (match html
        ((Element _ attributes _) (key-of attributes))
        ((Text _) "")))

    (define (same-node? (a (Shown M)) (b (Shown M))) (→ Bool) (∀ (M))
      (= (node-handle (shown-node a)) (node-handle (shown-node b))))

    ;; From the last child to the first, each goes before the one after it
    ;; unless it already is there. The document holds the taken children
    ;; not yet placed, `unplaced`, in their old order, before those placed;
    ;; so a child already is where it goes when it is the last of them.

    (define (order (dom D) (parent Node)
                   (children (List (Shown M)))
                   (unplaced (List (Shown M)))
                   (taken (Table Bool))
                   (next (Option Node)))
      (→ Unit) (! IO)
      (∀ (M D)) (⊨ (Dom D))
      (match children
        ((Cons child rest)
         (order dom parent
                rest
                (placed dom parent child unplaced taken next)
                taken
                (Some (shown-node child))))
        ((Nil) (unit))))

    ;; `child` placed before `next`, and the taken children left unplaced,
    ;; last first. Only a taken child that moves leaves them out of turn.

    (define (placed (dom D) (parent Node)
                    (child (Shown M))
                    (unplaced (List (Shown M)))
                    (taken (Table Bool))
                    (next (Option Node)))
      (→ (List (Shown M))) (! IO)
      (∀ (M D)) (⊨ (Dom D))
      (match unplaced
        ((Cons last others)
         (if (same-node? last child) others (moved dom parent child unplaced taken next)))
        ((Nil) (moved dom parent child unplaced taken next))))

    (define (moved (dom D) (parent Node)
                   (child (Shown M))
                   (unplaced (List (Shown M)))
                   (taken (Table Bool))
                   (next (Option Node)))
      (→ (List (Shown M))) (! IO)
      (∀ (M D)) (⊨ (Dom D))
      (insert-node dom parent (shown-node child) next)
      (if (table-contains? taken (node-name child))
          (filter (lambda (shown) (not (same-node? shown child))) unplaced)
          unplaced))

    ;; ---- The window ----

    ;; The window is shown as an element without attributes or children:
    ;; only the listeners given it are patched, so any other attribute is
    ;; ignored.

    (define (window-shown (dom D) (attributes (List (Attribute M))))
      (→ (Shown M)) (! IO)
      (∀ (M D))
      (⊨ (Dom D))
      (let ((node (window-node dom)))
        (Shown-Element node "#window" attributes (listen-all dom node attributes) (Nil))))

    (define (patch-window (dom D) (shown (Shown M)) (attributes (List (Attribute M))))
      (→ (Shown M)) (! IO)
      (∀ (M D)) (⊨ (Dom D))
      (match shown
        ((Shown-Element node tag old listeners _)
         (Shown-Element node
                        tag
                        attributes
                        (patch-listeners dom node old listeners attributes)
                        (Nil)))
        ((Shown-Text _ _) (panic "internal error: the window shown as text"))))

    ;; ---- Listeners ----

    ;; Each listener's function in the trees, by the listener's id.

    (define (listener-table (trees (List (Shown M)))) (→ (Table (Fn Event → M))) (∀ (M))
      (fold-left (lambda (table pair)
                   (table-set table (repr (listener-id (● pair second))) (● pair first)))
                 (empty-table)
                 (concatenate (map listener-functions trees))))

    (define (listener-functions (shown (Shown M)))
      (→ (List (Pair (Fn Event → M) Listener)))
      (∀ (M))
      (match shown
        ((Shown-Text _ _) (Nil))
        ((Shown-Element _ _ attributes listeners children)
         (append (concatenate
                  (map (lambda (pair)
                         (match (listening (● pair first) attributes)
                           ((Some (On _ _ _ message))
                            (list (Pair message (● pair second))))
                           (_ (Nil))))
                       listeners))
                 (concatenate (map listener-functions children))))))

    ;; ---- Running ----

    ;; The interface between deliveries: its model, the tree shown, the
    ;; window's listeners, and the listeners' functions by listener id,
    ;; which only `showing` builds, so they agree.
    (record (Running Model M)
      ((model Model)
       (shown (Shown M))
       (window (Shown M))
       (listeners (Table (Fn Event → M)))))

    (define (showing (model Model) (shown (Shown M)) (window (Shown M)))
      (→ (Running Model M))
      (∀ (Model M))
      (new Running
        (model model)
        (shown shown)
        (window window)
        (listeners (listener-table (list window shown)))))

    ;; Shows the view of `model` in the document's root, with the listeners
    ;; `window` gives the window, updates it with each message in `start`,
    ;; and runs the interface, a delivery at a time, until the document
    ;; closes, then answers the last model. An event at a listener the view
    ;; has since dropped is ignored. `commit` publishes complete
    ;; presentations; `checkpoint` saves on request, hiding and close. A
    ;; command still running then never answers.

    (define (run-ui (dom D) (model Model)
                    (start (List M))
                    (update (Fn Model M → (Pair Model (List (Fn → M ! IO Suspend)))))
                    (view (Fn Model → (Html M)))
                    (window (Fn Model → (List (Attribute M))))
                    (commit (Fn Model → Unit ! IO))
                    (checkpoint (Fn Model → Unit ! IO Suspend)))
      (→ Model) (! IO Suspend)
      (∀ (Model M D)) (⊨ (Dom D))
      (let ((answers (make-channel)) (shown (create dom (view model))))
        (insert-node dom (document-root dom) (shown-node shown) (None))
        (serve dom answers
               update
               view
               window
               commit checkpoint
               (fold-left (lambda (running message)
                            (updated dom answers update view window running message))
                          (showing model shown (window-shown dom (window model)))
                          start))))

    (define (serve (dom D) (answers (Channel M))
                   (update (Fn Model M → (Pair Model (List (Fn → M ! IO Suspend)))))
                   (view (Fn Model → (Html M)))
                   (window (Fn Model → (List (Attribute M))))
                   (commit (Fn Model → Unit ! IO))
                   (checkpoint (Fn Model → Unit ! IO Suspend))
                   (running (Running Model M)))
      (→ Model) (! IO Suspend)
      (∀ (Model M D)) (⊨ (Dom D))
      (commit (● running model))
      (match (next-event dom)
        ((Fired listener event)
         (serve dom answers
                update
                view
                window
                commit checkpoint
                (match (table-ref (● running listeners) (repr (listener-id listener)))
                  ((Some message) (updated dom answers update view window running (message event)))
                  (_ running))))
        ((Woken)
         (serve dom answers
                update
                view
                window
                commit
                checkpoint
                (answered dom answers update view window commit running)))
        ((Hidden)
         (checkpoint (● running model))
         (serve dom answers update view window commit checkpoint running))
        ((Save-Requested)
         (checkpoint (● running model))
         (serve dom answers update view window commit checkpoint running))
        ((Closed)
         (close-sender (channel-sender answers))
         (checkpoint (● running model))
         (● running model))))

    ;; The interface after every answer the stream holds.

    (define (answered (dom D) (answers (Channel M))
                      (update
                       (Fn Model M → (Pair Model (List (Fn → M ! IO Suspend)))))
                      (view (Fn Model → (Html M)))
                      (window (Fn Model → (List (Attribute M))))
                      (commit (Fn Model → Unit ! IO))
                      (running (Running Model M)))
      (→ (Running Model M)) (! IO)
      (∀ (Model M D)) (⊨ (Dom D))
      (match (stream-poll (channel-stream answers))
        ((Stream-Item message)
         (let ((next (updated dom answers update view window running message)))
           (commit (● next model))
           (answered dom answers update view window commit next)))
        (_ running)))

    ;; The update for one message, the commands it started dispatched, and
    ;; the view and window of the next model shown.

    (define (updated (dom D) (answers (Channel M))
                     (update (Fn Model M → (Pair Model (List (Fn → M ! IO Suspend)))))
                     (view (Fn Model → (Html M)))
                     (window (Fn Model → (List (Attribute M))))
                     (running (Running Model M))
                     (message M))
      (→ (Running Model M)) (! IO)
      (∀ (Model M D)) (⊨ (Dom D))
      (match (update (● running model) message)
        ((Pair model commands)
         (start-commands dom (channel-sender answers) commands)
         (showing model
                  (patch-root dom (● running shown) (view model))
                  (patch-window dom (● running window) (window model))))))

    (define (start-commands (dom D) (sender (Sender M)) (commands (List (Fn → M ! IO Suspend))))
      (→ Unit) (! IO)
      (∀ (M D)) (⊨ (Dom D))
      (match commands
        ((Cons command rest)
         (dispatch (lambda () (answer dom sender command)))
         (start-commands dom sender rest))
        ((Nil) (unit))))

    (define (answer (dom D) (sender (Sender M)) (command (Fn → M ! IO Suspend)))
      (→ Unit) (! IO Suspend)
      (∀ (M D)) (⊨ (Dom D))
      (match (send sender (command))
        ((Ok _) (wake dom))
        ((Err _) (unit))))

    ;; The root's one child, patched, or replaced by a new one.

    (define (patch-root (dom D) (shown (Shown M)) (html (Html M)))
      (→ (Shown M)) (! IO)
      (∀ (M D))
      (⊨ (Dom D))
      (if (matches? shown html) (patch-matched dom shown html)
          (let ((next (create dom html)))
            (insert-node dom (document-root dom) (shown-node next) (None))
            (remove-node dom (shown-node shown))
            next)))))
