;; What a page's program shares, whether it draws a scene ((snail shell
;; app)) or shows a document ((snail shell ui page)): the host's queue of
;; events, the storage of one save, and `run-page`, which boots from that
;; save. A trap ends the page; it keeps its last save
;; (host/browser/runtime.mjs).
;;
;; An event is a kind and fields of I32. The kinds 11, 12 and 16, a
;; display frame, the page hidden and a save's timer, are the host's own;
;; each program numbers the rest, which match its host's encoding. A
;; display frame matters only to a scene, which matches its kind itself.
(define-library (snail shell page)
  (export
   Events
   poll-event
   wait-event
   event-field
   random-seed
   canvas-width
   canvas-height
   report-boot
   report-ready
   Host-Events
   host-events
   hidden-kind
   save-kind
   Page-Storage
   read-setting
   write-setting
   load-count
   loaded-byte
   store-save
   Host-Storage
   host-storage
   load-save
   read-saved
   run-page)
  (import
   (snail core base)
   (only (snail core io) Host)
   (prefix (snail runtime browser events) host-)
   (prefix (snail runtime browser storage) host-)
   (snail core task))
  (begin

    ;; ---- Events ----

    (define hidden-kind (→ I32) 12)

    (define save-kind (→ I32) 16)

    ;; Waiting for an event, like loading and storing a save below, starts
    ;; on the host and waits by ticket ((snail core task)'s `through-host`).
    (typeclass (Events E)
      (declare (poll-event (events E)) (→ I32) (! IO))
      (declare (wait-event (events E)) (→ Unit) (! IO Suspend))
      (declare (event-field (events E) (index I32)) (→ I32) (! IO))
      (declare (random-seed (events E)) (→ I32) (! IO))
      (declare (canvas-width (events E)) (→ I32) (! IO))
      (declare (canvas-height (events E)) (→ I32) (! IO))
      (declare (report-boot (events E) (stage I32)) (→ Unit) (! IO))
      (declare (report-ready (events E)) (→ Unit) (! IO)))

    ;; The page's events, through the browser host, which only a Host makes.
    (enum Host-Events
      (The-Events))

    (define (host-events (host Host)) (→ Host-Events)
      (The-Events))

    (instance (Events Host-Events)
      (define (poll-event (events Host-Events)) (→ I32) (! IO)
        (host-poll))
      (define (wait-event (events Host-Events)) (→ Unit) (! IO Suspend)
        (through-host host-start-wait host-finish-wait))
      (define (event-field (events Host-Events) (index I32)) (→ I32) (! IO)
        (host-field index))
      (define (random-seed (events Host-Events)) (→ I32) (! IO)
        (host-seed))
      (define (canvas-width (events Host-Events)) (→ I32) (! IO)
        (host-width))
      (define (canvas-height (events Host-Events)) (→ I32) (! IO)
        (host-height))
      (define (report-boot (events Host-Events) (stage I32)) (→ Unit) (! IO)
        (host-boot stage))
      (define (report-ready (events Host-Events)) (→ Unit) (! IO)
        (host-ready)))

    ;; ---- Storage ----

    ;; One save slot. A store answers whether the transaction committed.
    (typeclass (Page-Storage S)
      (declare (read-setting (storage S) (name String) (fallback I32)) (→ I32) (! IO))
      (declare (write-setting (storage S) (name String) (value I32)) (→ Unit) (! IO))
      (declare (load-count (storage S)) (→ I32) (! IO Suspend))
      (declare (loaded-byte (storage S) (index I32)) (→ U8) (! IO))
      (declare (store-save (storage S) (bytes Bytes)) (→ Bool) (! IO Suspend)))

    ;; The page's saved state, through the browser host, which only a Host
    ;; makes.
    (enum Host-Storage
      (The-Storage))

    (define (host-storage (host Host)) (→ Host-Storage)
      (The-Storage))

    (instance (Page-Storage Host-Storage)
      (define (read-setting (storage Host-Storage) (name String) (fallback I32)) (→ I32) (! IO)
        (host-read-setting fallback (string->utf8 name)))
      (define (write-setting (storage Host-Storage) (name String) (value I32)) (→ Unit) (! IO)
        (host-write-setting value (string->utf8 name)))
      (define (load-count (storage Host-Storage)) (→ I32) (! IO Suspend)
        (through-host host-start-load host-finish-load))
      (define (loaded-byte (storage Host-Storage) (index I32)) (→ U8) (! IO)
        (host-byte index))
      (define (store-save (storage Host-Storage) (bytes Bytes)) (→ Bool) (! IO Suspend)
        (= 1 (through-host (lambda (ticket) (host-start-store ticket bytes)) host-finish-store))))

    (define (load-save (storage S)) (→ (Option Bytes)) (! IO Suspend) (∀ (S)) (⊨ (Page-Storage S))
      (let ((count (load-count storage)))
        (if (< count 0)
            (None)
            (Some
             (array-generate (i32->i64 count)
                             (lambda (index) (loaded-byte storage (i64->i32 index))))))))

    ;; A manual Load returns the decoded value only when the whole save is readable.
    (define (read-saved (storage T) (read (Fn Bytes → (Result S String) ! Suspend)))
      (→ (Result S String)) (! IO Suspend) (∀ (S T)) (⊨ (Page-Storage T))
      (match (load-save storage)
        ((None) (Err "No saved game available."))
        ((Some bytes) (match (read bytes)
                        ((Ok state) (Ok state))
                        ((Err _) (Err "This save is unreadable."))))))

    ;; ---- Running a page ----

    ;; A page's state is its save's, when it has one, and otherwise
    ;; `initialize`'s; the boot report tells the host which, 1 or 2. A save
    ;; `decode` cannot read traps before the report, and the host starts the
    ;; page again without it. `run` takes the state and a function that saves
    ;; one, which a loop calls when the page is hidden or the host's timer
    ;; asks: five seconds after the boot or the last save.

    (define (run-page (events E) (storage T) (initialize (Fn → S ! IO))
                      (encode (Fn S → Bytes))
                      (decode (Fn Bytes → S ! Suspend))
                      (run (Fn S (Fn S → Unit ! IO Suspend) → Unit ! IO Suspend)))
      (→ Unit) (! IO Suspend)
      (∀ (S E T)) (⊨ (Events E) (Page-Storage T))
      (let ((booted (match (load-save storage)
                      ((Some bytes) (Pair (decode bytes) 1))
                      ((None) (Pair (initialize) 2)))))
        (report-boot events (● booted second))
        (run (● booted first) (lambda (state) (store-save storage (encode state)) (unit)))))

    ))
