;; The browser target: a page, run by host/browser. `start` runs the
;; program's main as the first task of the host's scheduler. Main asks for
;; what it needs by its parameters' types, and a function here of no
;; parameters provides the type it answers. The target holds the one
;; `Host` there is, `root`, and makes each of the host's capabilities from
;; it. What every host has:
;;
;; - Host, to make a capability later or not at all;
;; - Arguments and Process-Environment, what the program was started with;
;; - Standard-Output and Standard-Error, the console;
;; - Clock, the monotonic clock;
;; - Resources, the files the program links;
;;
;; and the page's:
;;
;; - Events, the page's input and its lifecycle;
;; - Page-Storage, the page's saved state;
;; - Gpu, the page's WebGPU device;
;; - Dom, the page's document;
;; - Fetch, requests to a server;
;; - Static-Resources, verified files from a published catalog;
;; - File-Picker, the files a user chooses.
(define-library (snail target browser)
  (export
   start
   provide-host
   provide-arguments
   provide-environment
   provide-standard-output
   provide-standard-error
   finish
   provide-clock
   provide-resources
   provide-events
   provide-storage
   provide-gpu
   provide-dom
   provide-fetch
   provide-static-resources
   provide-file-picker)
  (import
   (snail core base)
   (snail core io)
   (only (snail shell task) Scheduler dispatch-in)
   (only (snail shell resource) Resources host-resources)
   (only (snail shell page) Events Page-Storage host-events host-storage)
   (only (snail shell gpu) Gpu host-gpu)
   (only (snail shell dom) Dom)
   (only (snail shell dom page) page-dom)
   (only (snail shell fetch) Fetch)
   (only (snail shell fetch page) page-fetch page-static-resources)
   (only (snail shell static-resource) Static-Resources)
   (only (snail shell files) File-Picker)
   (only (snail shell files page) page-file-picker))
  (begin

    (define (start (scheduler Scheduler) (main (Fn → Unit))) (→ Unit)
      (dispatch-in scheduler main)
      (unit))

    ;; ---- What every host has ----

    ;; A main that answers a Result ends with what went wrong, if
    ;; anything, as a failure of the program.
    (define (finish (result (Result Unit E))) (→ Unit)
      (∀ (E))
      (⊨ (Show E))
      (match result
        ((Ok _) (unit))
        ((Err error) (panic (show error)))))

    ;; The one `Host`: what makes every capability below.
    (define root (→ Host) (unsafe-host))

    (define (provide-host) (→ Host)
      root)

    (define (provide-arguments) (→ Arguments)
      (host-arguments root))

    (define (provide-environment) (→ Process-Environment)
      (host-environment root))

    (define (provide-standard-output) (→ Standard-Output)
      (standard-output root))

    (define (provide-standard-error) (→ Standard-Error)
      (standard-error root))

    (define (provide-clock) (→ Clock)
      (host-clock root))

    (define (provide-resources) (→ Resources)
      (host-resources root))


    ;; ---- The page ----

    (define (provide-events) (→ Events)
      (host-events root))

    (define (provide-storage) (→ Page-Storage)
      (host-storage root))

    (define (provide-gpu) (→ Gpu)
      (host-gpu root))

    ;; The document delivers its events through the page's.
    (define (provide-dom) (→ Dom)
      (page-dom root (host-events root)))

    (define (provide-static-resources) (→ Static-Resources)
      (page-static-resources root))

    (define (provide-fetch) (→ Fetch)
      (page-fetch root))

    (define (provide-file-picker) (→ File-Picker)
      (page-file-picker root))

    ))
