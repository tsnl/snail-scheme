;; The page's document as a `Dom`: the instance for `Page-Dom`, which
;; `page-dom` makes, binds each operation to the browser host's document (host/browser/dom.mjs), which
;; keeps the interface's nodes and listeners in tables by handle, under the
;; container the page gives it. Deliveries come from the page's event queue
;; ((snail shell page)): a listener's event as a kind the host fires with
;; what it captured, a wake, the page hidden, and a save's timer. A page's
;; document never closes. One task, the interface's loop, waits for the
;; next delivery; `wake` reaches the host from any task.
(define-library (snail shell dom page)
  (export
   Page-Dom
   page-dom
   fired-event)
  (import
   (snail core base)
   (only (snail core io) Host)
   (prefix (snail runtime browser dom) host-)
   (snail core task)
   (snail shell page)
   (snail shell dom))
  (begin

    ;; ---- Handling ----

    ;; The page's document, which only a Host makes. It keeps the page's
    ;; events, which bring its deliveries.
    (enum Page-Dom
      (The-Dom ((events Host-Events))))

    (define (page-dom (host Host)) (→ Page-Dom)
      (The-Dom (host-events host)))

    (define (page-events (dom Page-Dom)) (→ Host-Events)
      (match dom
        ((The-Dom events) events)))

    (instance (Dom Page-Dom)
      (define (document-root (dom Page-Dom)) (→ Node) (! IO)
        (unsafe-node (host-root)))
      (define (create-element (dom Page-Dom) (tag String)) (→ Node) (! IO)
        (unsafe-node (host-create-element (string->utf8 tag))))
      (define (create-text (dom Page-Dom) (text String)) (→ Node) (! IO)
        (unsafe-node (host-create-text (string->utf8 text))))
      (define (set-attribute (dom Page-Dom) (node Node) (name String) (value String))
        (→ Unit)
        (! IO)
        (host-set-attribute (node-handle node) (named name value)))
      (define (set-text (dom Page-Dom) (node Node) (text String)) (→ Unit) (! IO)
        (host-set-text (node-handle node) (string->utf8 text)))
      (define (set-string-property (dom Page-Dom) (node Node) (name String) (value String))
        (→ Unit)
        (! IO)
        (host-set-string-property (node-handle node) (named name value)))
      (define (set-number-property (dom Page-Dom) (node Node) (name String) (value F64))
        (→ Unit)
        (! IO)
        (host-set-number-property (node-handle node) value (string->utf8 name)))
      (define (set-flag-property (dom Page-Dom) (node Node) (name String) (value Bool))
        (→ Unit)
        (! IO)
        (host-set-flag-property (node-handle node) (if value 1 0) (string->utf8 name)))
      (define (string-property (dom Page-Dom) (node Node) (name String)) (→ String) (! IO)
        (host-reply (host-string-property (node-handle node) (string->utf8 name))))
      (define (number-property (dom Page-Dom) (node Node) (name String)) (→ F64) (! IO)
        (host-number-property (node-handle node) (string->utf8 name)))
      (define (insert-node (dom Page-Dom) (parent Node) (child Node) (before (Option Node)))
        (→ Unit) (! IO)
        (host-insert (node-handle parent)
                     (node-handle child)
                     (match before
                       ((Some node) (node-handle node))
                       ((None) -1))))
      (define (remove-node (dom Page-Dom) (node Node)) (→ Unit) (! IO)
        (host-remove (node-handle node)))
      (define (listen (dom Page-Dom)
                      (node Node)
                      (event String)
                      (captures (List Capture))
                      (prevent Prevent))
        (→ Listener) (! IO)
        (listen-node node event captures prevent))
      (define (unlisten (dom Page-Dom) (listener Listener)) (→ Unit) (! IO)
        (host-unlisten (listener-id listener)))
      (define (focus-node (dom Page-Dom) (node Node)) (→ Unit) (! IO)
        (host-focus (node-handle node)))
      (define (window-node (dom Page-Dom)) (→ Node)
        (unsafe-node -1))
      (define (confirm (dom Page-Dom) (question String)) (→ Bool) (! IO)
        (= (host-confirm (string->utf8 question)) 1))
      (define (fullscreen? (dom Page-Dom)) (→ Bool) (! IO)
        (= 1 (host-fullscreen)))
      (define (set-fullscreen (dom Page-Dom) (enter Bool)) (→ Bool) (! IO Suspend)
        (= 1
           (through-host (lambda (ticket) (host-start-fullscreen ticket (if enter 1 0)))
                         host-finish-fullscreen)))
      (define (element-by-id (dom Page-Dom) (id String)) (→ (Option Node)) (! IO)
        (let ((handle (host-element-by-id (string->utf8 id))))
          (if (< handle 0) (None) (Some (unsafe-node handle)))))
      (define (select-range (dom Page-Dom) (node Node) (start I32) (end I32)) (→ Unit) (! IO)
        (host-select-range (node-handle node) start end))
      (define (selection-range (dom Page-Dom) (node Node)) (→ (Pair I32 I32)) (! IO)
        (Pair (host-selection-start (node-handle node)) (host-selection-end (node-handle node))))
      (define (insert-text (dom Page-Dom) (node Node) (start I32) (end I32) (text String))
        (→ Bool)
        (! IO)
        (= (host-insert-text (node-handle node) start end (string->utf8 text)) 1))
      (define (measure (dom Page-Dom) (node Node)) (→ Measure) (! IO)
        (measure-node (node-handle node)))
      (define (wake (dom Page-Dom)) (→ Unit) (! IO)
        (host-wake))
      (define (next-event (dom Page-Dom)) (→ Delivery) (! IO Suspend)
        (page-delivery (page-events dom))))

    ;; ---- Deliveries ----

    ;; The kinds of event the host fires for an interface. A fired event's
    ;; fields are the listener's id, the modifier keys, the pointer's
    ;; buttons, the selection's start and end, and whether the target is
    ;; checked; its numbers, the pointer's position and the target's
    ;; scroll offsets, and its texts, the target's value and the key, are
    ;; read beside it.

    (define fired-kind (→ I32) 14)

    (define woken-kind (→ I32) 15)

    ;; The next delivery, skipping the display frames and resizes an
    ;; interface has no use for.

    (define (page-delivery (events E)) (→ Delivery) (! IO Suspend) (∀ (E)) (⊨ (Events E))
      (let ((kind (poll-event events)))
        (cond ((= kind 0) (wait-event events) (page-delivery events))
              ((= kind fired-kind)
               (Fired (unsafe-listener (event-field events 0)) (fired-event events)))
              ((= kind woken-kind) (Woken))
              ((= kind hidden-kind) (Hidden))
              ((= kind save-kind) (Save-Requested))
              (else (page-delivery events)))))

    ;; A frame-driven page can read the current listener payload after a
    ;; Hud-Event. Read it before polling the page queue again.
    (define (fired-event (events E)) (→ Event) (! IO) (∀ (E)) (⊨ (Events E))
      (new Event (value (host-reply (host-event-text 0)))
           (key (host-reply (host-event-text 1)))
           (modifiers (event-field events 1))
           (x (host-event-number 0))
           (y (host-event-number 1))
           (buttons (event-field events 2))
           (scroll-top (host-event-number 2))
           (scroll-left (host-event-number 3))
           (selection-start (event-field events 3))
           (selection-end (event-field events 4))
           (checked (= (event-field events 5) 1))))

    ;; ---- The browser host ----

    ;; A measure crosses a number at a time, in the order of its fields.

    (define (measure-node (handle I32)) (→ Measure) (! IO)
      (host-measure handle)
      (new Measure (left (host-measured 0))
           (top (host-measured 1))
           (width (host-measured 2))
           (height (host-measured 3))
           (client-width (host-measured 4))
           (client-height (host-measured 5))
           (line-height (host-measured 6))))

    (define (named (name String) (value String)) (→ Bytes)
      (string->utf8 (string-append name (make-string 1 #\null) value)))

    (define (host-reply (count I32)) (→ String) (! IO)
      (string-generate (i32->i64 count)
                       (lambda (index)
                         (integer->char (i32->i64 (host-reply-scalar (i64->i32 index)))))))

    ;; A listener prevents by kind: 0 never, 1 always, 2 for its chords,
    ;; which follow it.

    (define (listen-node (node Node) (event String) (captures (List Capture)) (prevent Prevent))
      (→ Listener) (! IO)
      (let ((id (host-listen (node-handle node)
                             (capture-bits captures)
                             (match prevent
                               ((Allow) 0)
                               ((Always) 1)
                               ((Chords _) 2))
                             (string->utf8 event))))
        (match prevent
          ((Chords chords)
           (for-each (lambda (chord)
                       (host-listen-chord id
                                          (● chord modifiers)
                                          (string->utf8 (● chord key))))
                     chords))
          (_ (unit)))
        (unsafe-listener id)))))
