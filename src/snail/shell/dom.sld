;; A page's document as a capability, `Dom`, and a `Dom` over a document
;; in memory, so an interface runs, and is tested, without a page.
(define-library (snail shell dom)
  (export
   Node
   unsafe-node
   node-handle
   Listener
   unsafe-listener
   listener-id
   Capture
   Value
   Key
   Pointer
   Scroll
   Selection
   Checked
   Prevent
   Allow
   Always
   Chords
   Chord
   Event
   Event-value-set
   Event-key-set
   Event-modifiers-set
   Event-x-set
   Event-y-set
   Event-buttons-set
   Event-scroll-top-set
   Event-scroll-left-set
   Event-selection-start-set
   Event-selection-end-set
   Event-checked-set
   no-event
   Measure
   Delivery
   Fired
   Woken
   Hidden
   Save-Requested
   Closed
   control-key
   shift-key
   alt-key
   meta-key
   Dom
   capture-bits
   Memory-Document
   Cue
   Fire
   Fire-Window
   Hide
   document-trace
   document->html
   with-memory-dom)
  (import
   (snail core base)
   (snail core table)
   (only (snail core task) yield))
  (begin

    ;; ---- The document ----

    ;; A page's document as a capability, `Dom`: the primitives a user
    ;; interface needs to build and change it. A node is a handle the host keeps in a table, so no
    ;; host object crosses into `snail-scheme` and no closure crosses out. A
    ;; listener says, when it is made, what its events carry and which of them
    ;; the host prevents the default action of, since the host must decide both
    ;; synchronously, while the event is being dispatched. `(snail shell dom
    ;; page)` makes the page's `Dom`, and `(snail shell dom)` one over a
    ;; document in memory, so an interface can be tested without a page.

    ;; ---- Handles ----

    ;; A node of the document. The root is the page's container, which the
    ;; interface owns entirely; removing a node frees its handle and those
    ;; of the nodes under it.
    ;;
    ;; A node's handle and a listener's id are in cases this library does
    ;; not export, so a program holds and passes them but neither reads,
    ;; changes nor makes one. A `Dom`'s maker, the page's or the one in
    ;; memory, makes them with `unsafe-node` and `unsafe-listener`, which
    ;; trust it to name what it holds, and reads them with `node-handle` and
    ;; `listener-id`.
    (enum Node
      (Node-Of
       ((handle I32))))

    (enum Listener
      (Listener-Of
       ((id I32))))

    (define (unsafe-node (handle I32)) (→ Node)
      (Node-Of handle))

    (define (node-handle (node Node)) (→ I32)
      (match node
        ((Node-Of handle) handle)))

    (define (unsafe-listener (id I32)) (→ Listener)
      (Listener-Of id))

    (define (listener-id (listener Listener)) (→ I32)
      (match listener
        ((Listener-Of id) id)))

    ;; ---- Listeners ----

    ;; What a listener reads from its event as it fires, for the interface
    ;; to read when it handles it: the target's value, the key and its
    ;; modifiers, the pointer's position and buttons, the target's scroll
    ;; offsets, its selection, or whether it is checked.
    (enum Capture
      (Value)
      (Key)
      (Pointer)
      (Scroll)
      (Selection)
      (Checked))

    ;; Whether the host prevents an event's default action: never, always,
    ;; or for a key that matches one of the chords exactly, modifiers and
    ;; all. A listener with chords hears only those keys, so the keys an
    ;; interface leaves alone never reach it, and never a key that ends an
    ;; input method's composition, which belongs to the input method.
    (enum Prevent
      (Allow)
      (Always)
      (Chords ((chords (List Chord)))))

    ;; A key as an event names it, such as "Tab" or "s", and the modifiers
    ;; held with it, the sum of the modifier keys' bits below.
    (record Chord
      ((key String)
       (modifiers I32)))

    (define control-key (→ I32) 1)

    (define shift-key (→ I32) 2)

    (define alt-key (→ I32) 4)

    (define meta-key (→ I32) 8)

    ;; The captures as the host's bits, each kind's bit its position in
    ;; `Capture`.

    (define (capture-bits (captures (List Capture))) (→ I32)
      (fold-left + 0 (delete-duplicates = (map capture-bit captures))))

    (define (capture-bit (capture Capture)) (→ I32)
      (match capture
        ((Value) 1)
        ((Key) 2)
        ((Pointer) 4)
        ((Scroll) 8)
        ((Selection) 16)
        ((Checked) 32)))

    ;; ---- Events ----

    ;; What an event carried when it fired: each field its listener
    ;; captured, and the rest as `no-event` has them. A selection's offsets
    ;; count scalars, as a String's indices do.
    (record Event
      ((value String)
       (key String)
       (modifiers I32)
       (x F64)
       (y F64)
       (buttons I32)
       (scroll-top F64)
       (scroll-left F64)
       (selection-start I32)
       (selection-end I32)
       (checked Bool)))

    (define no-event
      (→ Event)
      (new Event
        (value "")
        (key "")
        (modifiers 0)
        (x 0.0)
        (y 0.0)
        (buttons 0)
        (scroll-top 0.0)
        (scroll-left 0.0)
        (selection-start 0)
        (selection-end 0)
        (checked #f)))

    ;; What the next event is: a listener fired, carrying what it captured;
    ;; something called `wake`; the page was hidden, so an interface
    ;; should keep what it would lose; or the document will fire no more.
    (enum Delivery
      (Fired ((listener Listener)
              (event Event)))
      (Woken)
      (Hidden)
      (Save-Requested)
      (Closed))

    ;; ---- Measuring ----

    ;; Where a node's box lies in the page's viewport and how big it is, the
    ;; size of what it shows inside its borders and scroll bars, and the
    ;; height of its lines, in CSS pixels.
    (record Measure
      ((left F64)
       (top F64)
       (width F64)
       (height F64)
       (client-width F64)
       (client-height F64)
       (line-height F64)))

    ;; ---- The capability ----

    ;; An attribute set to "" is removed. A property is the node's own
    ;; field, such as an input's `value` or `checked` or an element's
    ;; `scrollTop`, of one of three kinds; reading one the node does not
    ;; have answers "" or 0. A node inserted where it already is moves
    ;; there, before `before` or at the end. A text node's text is its
    ;; data; an element's is its only child. `next-event` waits for the
    ;; next delivery, in the order they happened. Only the task that runs
    ;; the interface waits for them; any other task calls `wake` to
    ;; have that one woken, once however many times it is called
    ;; before the wait sees it.
    ;;
    ;; A command reaches the nodes the view made by their `id` attribute,
    ;; through `element-by-id`, to do what a view cannot say: focus, select
    ;; a range of a text field or read its selection, insert text into one
    ;; as typing would, so the page can undo it, scroll through the scroll
    ;; properties, and measure, and offsets count scalars here too. A command may run after
    ;; the view has removed its node, so these find a removed node does
    ;; nothing, and reads of it answer "" or 0. `insert-text` answers
    ;; whether the field took the text; one that could not leaves it as
    ;; it was. `confirm` asks the person a question and answers whether
    ;; they agreed.
    ;;
    ;; `window-node` is the page's window, which holds the document and no
    ;; view does: the interface's window listeners are on it, for what
    ;; reaches the whole page, such as a shortcut or the page going back
    ;; online. It has no attributes or properties.
    (record Dom
      ((document-root (Fn → Node))
       (create-element (Fn String → Node))
       (create-text (Fn String → Node))
       (set-attribute (Fn Node String String → Unit))
       (set-text (Fn Node String → Unit))
       (set-string-property (Fn Node String String → Unit))
       (set-number-property (Fn Node String F64 → Unit))
       (set-flag-property (Fn Node String Bool → Unit))
       (string-property (Fn Node String → String))
       (number-property (Fn Node String → F64))
       (insert-node (Fn Node Node (Option Node) → Unit))
       (remove-node (Fn Node → Unit))
       (listen (Fn Node String (List Capture) Prevent → Listener))
       (unlisten (Fn Listener → Unit))
       (focus-node (Fn Node → Unit))
       (window-node (Fn → Node))
       (confirm (Fn String → Bool))
       (fullscreen? (Fn → Bool))
       (set-fullscreen (Fn Bool → Bool))
       (element-by-id (Fn String → (Option Node)))
       (select-range (Fn Node I32 I32 → Unit))
       (selection-range (Fn Node → (Pair I32 I32)))
       (insert-text (Fn Node I32 I32 String → Bool))
       (measure (Fn Node → Measure))
       (wake (Fn → Unit))
       (next-event (Fn → Delivery))))

    ;; ---- A document in memory ----

    ;; A `Dom` over a document in memory, so an interface runs, and is tested,
    ;; without a page. `with-memory-dom` hands its work that `Dom` and answers
    ;; the work's value with the document it left: its tree,
    ;; which `document->html` prints, and the trace of every operation, one
    ;; line each. Its events are a script, delivered in turn as the work
    ;; waits for them: firing a listener on the element with an `id` or on
    ;; the window, or hiding the page. The input events of inserted text and
    ;; then a `wake` are delivered before the script goes on, in the order a
    ;; page would queue them, and once the script is done and nothing waits,
    ;; the document is closed.
    ;; As a page delivers only between the tasks it runs, each delivery waits
    ;; until every other ready task has run, so it finds the document as they
    ;; left it.
    ;;
    ;; The document is strict where a page would forgive: a node the
    ;; reconciler uses after it was removed, a listener dropped after its node
    ;; was, a node inserted into itself, or a key fired at a listener that
    ;; does not hear it, is a panic, so the tests of an interface catch what a
    ;; page would hide. What a command may do after the view removed its node
    ;; (focus, properties, selection, inserting text and measuring) does
    ;; nothing then, as on a page, and its trace line ends "(removed)". Inserting text delivers the field's `input` event, as
    ;; typing would. The person always agrees to what `confirm` asks.

    ;; ---- Documents ----

    ;; A node: an element's tag, or "#text"; its text, when it is a text
    ;; node; its attributes and properties in the order first set; its
    ;; children; its parent, -1 when it is detached; the listeners on it;
    ;; and whether its handle is still live.
    (record Entry
      ((tag String)
       (text String)
       (attributes (List (Pair String String)))
       (properties (List (Pair String Property)))
       (children (List I32))
       (parent I32)
       (listeners (List Hearing))
       (live Bool)))

    ;; A listener: its id, its event, and its prevention, which says which
    ;; keys it hears.
    (record Hearing
      ((id I32)
       (event String)
       (prevent Prevent)))

    (enum Property
      (Text ((value String)))
      (Number ((value F64)))
      (Flag ((value Bool))))

    ;; Every node made, by handle; the node each listener is on, by its id;
    ;; the next handle and listener id; and the trace's lines, newest
    ;; first. Handle 0 is the root, and -1 the window, which holds only
    ;; listeners.
    (record Memory-Document
      ((entries (Table Entry))
       (owners (Table I32))
       (next I32)
       (next-listener I32)
       (lines (List String))))

    (define empty-document (→ Memory-Document)
      (new Memory-Document (entries (table-set (table-set (empty-table) "0" (new-entry "#root" ""))
                                               "-1"
                                               (new-entry "#window" "")))
           (owners (empty-table))
           (next 1)
           (next-listener 1)
           (lines (Nil))))

    (define (new-entry (tag String) (text String)) (→ Entry)
      (new Entry
        (tag tag)
        (text text)
        (attributes (Nil))
        (properties (Nil))
        (children (Nil))
        (parent -1)
        (listeners (Nil))
        (live #t)))

    ;; The trace, a line per operation, oldest first.

    (define (document-trace (document Memory-Document)) (→ (List String))
      (reverse (● document lines)))

    (define (entry (document Memory-Document) (handle I32)) (→ Entry)
      (match (table-ref (● document entries) (repr handle))
        ((Some found)
         (if (● found live)
             found
             (panic (string-append "the node " (repr handle) " was removed"))))
        ((None) (panic (string-append "no node has the handle " (repr handle))))))

    (define (put (document Memory-Document) (handle I32) (changed Entry)) (→ Memory-Document)
      (Memory-Document-entries-set document
                                   (table-set (● document entries) (repr handle) changed)))

    (define (traced (document Memory-Document) (words (List String))) (→ Memory-Document)
      (Memory-Document-lines-set document (Cons (string-join words " ") (● document lines))))

    (define (quoted (text String)) (→ String)
      (repr text))

    ;; ---- Operations ----

    (define (created (document Memory-Document) (tag String) (text String))
      (→ (Pair Node Memory-Document))
      (let ((made (made document tag text)))
        (Pair (● made first) (traced (● made second)
                                     (if (= tag "#text")
                                         (list "create-text"
                                               (repr (node-handle (● made first)))
                                               (quoted text))
                                         (list "create-element"
                                               (repr (node-handle (● made first)))
                                               tag))))))

    (define (made (document Memory-Document) (tag String) (text String))
      (→ (Pair Node Memory-Document))
      (let ((handle (● document next)))
        (Pair (unsafe-node handle)
              (Memory-Document-next-set (put document handle (new-entry tag text)) (+ handle 1)))))

    (define (attribute-set (document Memory-Document) (node Node) (name String) (value String))
      (→ Memory-Document)
      (let* ((handle (node-handle node)) (changed (entry document handle)))
        (traced (put document
                     handle
                     (Entry-attributes-set changed
                                           (assigned (● changed attributes)
                                                     name
                                                     (if (= value "") (None) (Some value)))))
                (list "set-attribute" (repr handle) name (quoted value)))))

    ;; `pairs` with `name` given `value`, in place when it is there and last
    ;; when it is new, or without it.

    (define (assigned (pairs (List (Pair String V))) (name String) (value (Option V)))
      (→ (List (Pair String V)))
      (∀ (V))
      (let ((others (filter (lambda (pair) (not (= (● pair first) name))) pairs)))
        (match value
          ((None) others)
          ((Some value)
           (if (any? (lambda (pair) (= (● pair first) name)) pairs)
               (map (lambda (pair)
                      (if (= (● pair first) name)
                          (Pair name value)
                          pair))
                    pairs)
               (append pairs (list (Pair name value))))))))

    ;; An element's text replaces its children, whose handles are freed,
    ;; with one text node of its own.

    (define (text-set (document Memory-Document) (node Node) (text String)) (→ Memory-Document)
      (let ((handle (node-handle node)))
        (traced (if (= (● (entry document handle) tag) "#text")
                    (put document handle (Entry-text-set (entry document handle) text))
                    (element-text-set document handle text))
                (list "set-text" (repr handle) (quoted text)))))

    (define (element-text-set (document Memory-Document) (handle I32) (text String))
      (→ Memory-Document)
      (let* ((cleared (fold-left freed document (● (entry document handle) children)))
             (child (made cleared "#text" text))
             (text-handle (node-handle (● child first)))
             (document (● child second)))
        (put (put document text-handle (Entry-parent-set (entry document text-handle) handle))
             handle
             (Entry-children-set (entry document handle) (list text-handle)))))

    (define (property-set (document Memory-Document) (node Node) (name String) (value Property))
      (→ Memory-Document)
      (commanded document
                 node
                 (list "set-property" (repr (node-handle node)) name (property->string value))
                 (lambda (changed)
                   (Entry-properties-set changed
                                         (assigned (● changed properties) name (Some value))))))

    (define (property->string (property Property)) (→ String)
      (match property
        ((Text value) (quoted value))
        ((Number value) (repr value))
        ((Flag value) (if value "true" "false"))))

    (define (property-of (document Memory-Document) (node Node) (name String)) (→ (Option Property))
      (match (live document (node-handle node))
        ((Some found)
         (match (find (lambda (pair) (= (● pair first) name)) (● found properties))
           ((Some pair) (Some (● pair second)))
           ((None) (None))))
        ((None) (None))))

    ;; A child inserted where it is, or into a node under it, would leave
    ;; the tree; a child elsewhere moves.

    (define (inserted (document Memory-Document) (parent Node) (child Node) (before (Option Node)))
      (→ Memory-Document)
      (let ((into (node-handle parent)) (moved (node-handle child)))
        (when (or (= into moved) (under? document into moved))
          (panic (string-append "the node " (repr moved) " cannot go inside itself")))
        (let* ((detached (detached document moved))
               (siblings (filter (lambda (sibling) (not (= sibling moved)))
                                 (● (entry detached into) children)))
               (placed (match before
                         ((Some node) (insert-before siblings (node-handle node) moved))
                         ((None) (append siblings (list moved))))))
          (traced (put (put detached into (Entry-children-set (entry detached into) placed))
                       moved
                       (Entry-parent-set (entry detached moved) into))
                  (append (list "insert" (repr moved) "into" (repr into))
                          (match before
                            ((Some node) (list "before" (repr (node-handle node))))
                            ((None) (Nil))))))))

    (define (insert-before (siblings (List I32)) (before I32) (moved I32)) (→ (List I32))
      (match siblings
        ((Cons first rest)
         (if (= first before)
             (Cons moved siblings)
             (Cons first (insert-before rest before moved))))
        ((Nil) (panic (string-append "the node " (repr before) " is not a child there")))))

    ;; Whether `handle` lies under `ancestor`.

    (define (under? (document Memory-Document) (handle I32) (ancestor I32)) (→ Bool)
      (let ((parent (● (entry document handle) parent)))
        (and (>= parent 0) (or (= parent ancestor) (under? document parent ancestor)))))

    (define (detached (document Memory-Document) (handle I32)) (→ Memory-Document)
      (let ((parent (● (entry document handle) parent)))
        (if (< parent 0)
            document
            (put (put document
                      parent
                      (Entry-children-set (entry document parent)
                                          (filter (lambda (child) (not (= child handle)))
                                                  (● (entry document parent) children))))
                 handle
                 (Entry-parent-set (entry document handle) -1)))))

    ;; A removed node leaves its parent, and its handle and those under it
    ;; are freed.

    (define (removed (document Memory-Document) (node Node)) (→ Memory-Document)
      (let ((handle (node-handle node)))
        (traced (freed (detached document handle) handle) (list "remove" (repr handle)))))

    (define (freed (document Memory-Document) (handle I32)) (→ Memory-Document)
      (let ((gone (entry document handle)))
        (put
         (fold-left (lambda (document child) (freed document child)) document (● gone children))
         handle
         (Entry-live-set gone #f))))

    (define (listened (document Memory-Document)
                      (node Node)
                      (event String)
                      (captures (List Capture))
                      (prevent Prevent))
      (→ (Pair Listener Memory-Document))
      (let* ((handle (node-handle node))
             (id (● document next-listener))
             (on (entry document handle)))
        (Pair (unsafe-listener id) (traced (Memory-Document-owners-set
                                            (Memory-Document-next-listener-set
                                             (put document
                                                  handle
                                                  (Entry-listeners-set on
                                                                       (append (● on listeners)
                                                                               (list (new Hearing
                                                                                       (id id)
                                                                                       (event event)
                                                                                       (prevent
                                                                                        prevent))))))
                                             (+ id 1))
                                            (table-set (● document owners) (repr id) handle))
                                           (list "listen"
                                                 (repr handle)
                                                 event
                                                 (string-append "#" (repr id))
                                                 (repr (capture-bits captures))
                                                 (prevent->string prevent))))))

    (define (prevent->string (prevent Prevent)) (→ String)
      (match prevent
        ((Allow) "allow")
        ((Always) "always")
        ((Chords chords)
         (string-append "chords"
                        (string-concatenate
                         (map (lambda (chord)
                                (string-append " "
                                               (repr (● chord modifiers))
                                               "+"
                                               (quoted (● chord key))))
                              chords))))))

    ;; A listener goes with its node, so its node must be there.

    (define (unlistened (document Memory-Document) (listener Listener)) (→ Memory-Document)
      (let* ((id (listener-id listener))
             (handle (match (table-ref (● document owners) (repr id))
                       ((Some handle) handle)
                       ((None) (panic (string-append "no listener has the id " (repr id))))))
             (on (entry document handle)))
        (traced (put document
                     handle
                     (Entry-listeners-set on
                                          (filter
                                           (lambda (hearing) (not (= (● hearing id) id)))
                                           (● on listeners))))
                (list "unlisten" (string-append "#" (repr id))))))

    ;; ---- Memory events ----

    ;; A step of the script: an event to fire at the listener for `event`
    ;; on the element whose `id` attribute is `target`, or on the window,
    ;; carrying `data`, or the page hidden.
    (enum Cue
      (Fire ((target String)
             (event String)
             (data Event)))
      (Fire-Window ((event String)
                    (data Event)))
      (Hide))

    ;; A cue's delivery.

    (define (cued (document Memory-Document) (cue Cue)) (→ (Pair Delivery Memory-Document))
      (match cue
        ((Fire target event data) (fired document target (target-entry document target) event data))
        ((Fire-Window event data) (fired document "window" (entry document -1) event data))
        ((Hide) (Pair (Hidden) (traced document (list "hide"))))))

    ;; The listener a scripted event fires, which must be there, and must
    ;; hear its key when it hears only chords.

    (define (fired (document Memory-Document)
                   (target String)
                   (on Entry)
                   (event String)
                   (data Event))
      (→ (Pair Delivery Memory-Document))
      (match (find (lambda (hearing) (= (● hearing event) event)) (● on listeners))
        ((Some hearing)
         (unless (hears? (● hearing prevent) data)
           (panic
            (string-append "the " event " listener on " target " does not hear " (● data key))))
         (Pair (Fired (unsafe-listener (● hearing id)) data) (traced document
                                                                     (list "fire"
                                                                           target
                                                                           event
                                                                           (string-append "#"
                                                                                          (repr
                                                                                           (●
                                                                                            hearing
                                                                                            id)))))))
        ((None) (panic (string-append "nothing listens for " event " on " target)))))

    (define (hears? (prevent Prevent) (data Event)) (→ Bool)
      (match prevent
        ((Chords chords)
         (any? (lambda (chord)
                 (and (= (● chord key) (● data key))
                      (= (● chord modifiers) (● data modifiers))))
               chords))
        (_ #t)))

    (define (target-entry (document Memory-Document) (target String)) (→ Entry)
      (match (element-handle document target 0)
        ((Some handle) (entry document handle))
        ((None) (panic (string-append "no element has the id " target)))))

    ;; ---- Commands ----

    ;; A node, unless it was removed.

    (define (live (document Memory-Document) (handle I32)) (→ (Option Entry))
      (match (table-ref (● document entries) (repr handle))
        ((Some found) (if (● found live) (Some found) (None)))
        ((None) (panic (string-append "no node has the handle " (repr handle))))))

    ;; A command's change to a node, traced by `words`, or the trace alone
    ;; when the node was removed.

    (define (commanded (document Memory-Document)
                       (node Node)
                       (words (List String))
                       (change (Fn Entry → Entry)))
      (→ Memory-Document)
      (let ((handle (node-handle node)))
        (match (live document handle)
          ((Some found) (traced (put document handle (change found)) words))
          ((None) (traced document (append words (list "(removed)")))))))

    ;; The first node from `handle` on whose `id` is `target`.

    (define (element-handle (document Memory-Document) (target String) (handle I32))
      (→ (Option I32))
      (cond ((>= handle (● document next)) (None))
            ((match (live document handle)
               ((Some found)
                (any? (lambda (pair)
                        (and (= (● pair first) "id")
                             (= (● pair second) target)))
                      (● found attributes)))
               ((None) #f))
             (Some handle))
            (else (element-handle document target (+ handle 1)))))

    (define (selected (document Memory-Document) (node Node) (start I32) (end I32))
      (→ Memory-Document)
      (commanded document
                 node
                 (list "select" (repr (node-handle node)) (repr start) (repr end))
                 (lambda (found) (selection-set found start end))))

    (define (selection-set (found Entry) (start I32) (end I32)) (→ Entry)
      (Entry-properties-set found
                            (assigned (assigned (● found properties)
                                                "selectionStart"
                                                (Some (Number (i32->f64 start))))
                                      "selectionEnd"
                                      (Some (Number (i32->f64 end))))))

    (define (offset-property (document Memory-Document) (node Node) (name String)) (→ I32)
      (match (property-of document node name)
        ((Some (Number offset)) (f64->i32 offset))
        (_ 0)))

    ;; The field's value with the range replaced by `text`, and the caret
    ;; after it.

    (define (text-inserted (document Memory-Document)
                           (node Node)
                           (start I32)
                           (end I32)
                           (text String))
      (→ Memory-Document)
      (commanded document
                 node
                 (list "insert-text"
                       (repr (node-handle node))
                       (repr start)
                       (repr end)
                       (quoted text))
                 (lambda (found)
                   (let* ((value (match (find (lambda (pair) (= (● pair first) "value"))
                                              (● found properties))
                                   ((Some (Pair _ (Text value))) value)
                                   (_ "")))
                          (changed (string-append (substring value 0 (i32->i64 start))
                                                  text
                                                  (substring value
                                                             (i32->i64 end)
                                                             (string-length value))))
                          (caret (+ start (i64->i32 (string-length text)))))
                     (selection-set (Entry-properties-set found
                                                          (assigned (● found properties)
                                                                    "value"
                                                                    (Some (Text changed))))
                                    caret
                                    caret)))))

    ;; The `input` event a field's listener hears after text is inserted
    ;; into it.

    (define (input-fired (document Memory-Document) (node Node)) (→ (Option Delivery))
      (match (live document (node-handle node))
        ((Some found)
         (match (find (lambda (hearing) (= (● hearing event) "input"))
                      (● found listeners))
           ((Some hearing)
            (Some (Fired (unsafe-listener (● hearing id))
                         (Event-value-set no-event
                                          (match (property-of document node "value")
                                            ((Some (Text value)) value)
                                            (_ ""))))))
           ((None) (None))))
        ((None) (None))))

    ;; A document in memory has no layout: every measure is 0.

    (define (measured (document Memory-Document) (node Node)) (→ (Pair Measure Memory-Document))
      (Pair (new Measure
              (left 0.0)
              (top 0.0)
              (width 0.0)
              (height 0.0)
              (client-width 0.0)
              (client-height 0.0)
              (line-height 0.0)) (commanded document
                                            node
                                            (list "measure" (repr (node-handle node)))
                                            (lambda (found) found))))

    ;; ---- Handling ----

    ;; The simulated host's operations share one explicit state record.
    (record Memory
      ((document Memory-Document)
       (cues (List Cue))
       (woken Bool)
       (inputs (List Delivery))))

    ;; One operation's change to the document in `state`, and its answer.

    (define (change! (state Memory) (operation (Fn Memory-Document → (Pair A Memory-Document))))
      (→ A)
      (∀ (A))
      (let ((result (operation (● state document))))
        (set! (● state document) (● result second))
        (● result first)))

    (define (alter! (state Memory) (operation (Fn Memory-Document → Memory-Document)))
      (→ Unit)
      (set! (● state document) (operation (● state document))))

    (define (with-memory-dom (script (List Cue)) (work (Fn Dom → T)))
      (→ (Pair T Memory-Document))
      (∀ (T))
      (let ((state
             (new Memory (document empty-document) (cues script) (woken #f) (inputs (Nil)))))
        (let ((value
               (work (new Dom
                       (document-root (lambda () (unsafe-node 0)))
                       (create-element
                        (lambda (tag)
                          (change! state (lambda (document) (created document tag "")))))
                       (create-text
                        (lambda (text)
                          (change! state (lambda (document) (created document "#text" text)))))
                       (set-attribute
                        (lambda (node name value)
                          (alter! state
                                  (lambda (document) (attribute-set document node name value)))))
                       (set-text
                        (lambda (node text)
                          (alter! state (lambda (document) (text-set document node text)))))
                       (set-string-property
                        (lambda (node name value)
                          (alter! state
                                  (lambda (document)
                                    (property-set document node name (Text value))))))
                       (set-number-property
                        (lambda (node name value)
                          (alter! state
                                  (lambda (document)
                                    (property-set document node name (Number value))))))
                       (set-flag-property
                        (lambda (node name value)
                          (alter! state
                                  (lambda (document)
                                    (property-set document node name (Flag value))))))
                       (string-property
                        (lambda (node name)
                          (match (property-of (● state document) node name)
                            ((Some (Text value)) value)
                            (_ ""))))
                       (number-property
                        (lambda (node name)
                          (match (property-of (● state document) node name)
                            ((Some (Number value)) value)
                            (_ 0.0))))
                       (insert-node
                        (lambda (parent child before)
                          (alter! state
                                  (lambda (document) (inserted document parent child before)))))
                       (remove-node
                        (lambda (node)
                          (alter! state (lambda (document) (removed document node)))))
                       (listen
                        (lambda (node event captures prevent)
                          (change! state
                                   (lambda (document)
                                     (listened document node event captures prevent)))))
                       (unlisten
                        (lambda (listener)
                          (alter! state (lambda (document) (unlistened document listener)))))
                       (focus-node
                        (lambda (node)
                          (alter! state
                                  (lambda (document)
                                    (commanded document
                                               node
                                               (list "focus" (repr (node-handle node)))
                                               (lambda (found) found))))))
                       (element-by-id
                        (lambda (id)
                          (match (element-handle (● state document) id 0)
                            ((Some handle) (Some (unsafe-node handle)))
                            ((None) (None)))))
                       (select-range
                        (lambda (node start end)
                          (alter!
                           state
                           (lambda (document) (selected document node start end)))))
                       (selection-range
                        (lambda (node)
                          (Pair (offset-property (● state document) node "selectionStart")
                                (offset-property (● state document) node "selectionEnd"))))
                       (window-node (lambda () (unsafe-node -1)))
                       (confirm
                        (lambda (question)
                          (alter! state
                                  (lambda (document)
                                    (traced document (list "confirm" (quoted question)))))
                          #t))
                       ;; This document has no browser window.
                       (fullscreen? (lambda () #f))
                       (set-fullscreen (lambda (enter) #f))
                       (insert-text
                        (lambda (node start end text)
                          (let ((taken (match (live (● state document) (node-handle node))
                                         ((Some _) #t)
                                         ((None) #f))))
                            (alter! state
                                    (lambda (document)
                                      (text-inserted document node start end text)))
                            (match (input-fired (● state document) node)
                              ((Some delivery)
                               (set!
                                (● state inputs)
                                (append (● state inputs) (list delivery))))
                              ((None) (unit)))
                            taken)))
                       (measure
                        (lambda (node)
                          (change! state (lambda (document) (measured document node)))))
                       (wake
                        (lambda ()
                          (set! (● state woken) #t)
                          (alter! state (lambda (document) (traced document (list "wake"))))))
                       (next-event
                        (lambda ()
                          (yield)
                          (match (● state inputs)
                            ((Cons delivery rest)
                             (set! (● state inputs) rest)
                             delivery)
                            ((Nil)
                             (if (● state woken)
                                 (begin
                                   (set! (● state woken) #f)
                                   (Woken))
                                 (match (● state cues)
                                   ((Cons cue rest)
                                    (set! (● state cues) rest)
                                    (change! state (lambda (document) (cued document cue))))
                                   ((Nil)
                                    (alter! state
                                            (lambda (document) (traced document (list "close"))))
                                    (Closed))))))))))))
          (Pair value (● state document)))))

    ;; ---- Printing ----

    ;; The tree under the root as HTML would write it, with each property
    ;; as `.name=value` and each listener as `@event` among the attributes.

    (define (document->html (document Memory-Document)) (→ String)
      (string-concatenate
       (map (lambda (child) (node->html document child)) (● (entry document 0) children))))

    (define (node->html (document Memory-Document) (handle I32)) (→ String)
      (let ((node (entry document handle)))
        (if (= (● node tag) "#text")
            (escaped (● node text))
            (string-append "<"
                           (● node tag)
                           (string-concatenate (map attribute->html (● node attributes)))
                           (string-concatenate
                            (map (lambda (pair)
                                   (string-append " ."
                                                  (● pair first)
                                                  "="
                                                  (property->string (● pair second))))
                                 (● node properties)))
                           (string-concatenate
                            (map (lambda (hearing) (string-append " @" (● hearing event)))
                                 (● node listeners)))
                           ">"
                           (string-concatenate
                            (map (lambda (child) (node->html document child))
                                 (● node children)))
                           "</"
                           (● node tag)
                           ">"))))

    (define (attribute->html (pair (Pair String String))) (→ String)
      (string-append " " (● pair first) "=\"" (escaped (● pair second)) "\""))

    (define (escaped (text String)) (→ String)
      (string-concatenate
       (map (lambda (char)
              (cond ((= char #\<) "&lt;")
                    ((= char #\>) "&gt;")
                    ((= char #\&) "&amp;")
                    ((= char #\") "&quot;")
                    (else (make-string 1 char))))
            (string->list text))))

    ))
