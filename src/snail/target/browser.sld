;; The browser target: a page, run by host/browser. `start` runs the
;; program's main as the first task of the host's scheduler. Main asks for
;; what it needs by its parameters' types, and a function here of no
;; parameters provides the type it answers. The target holds the one
;; `Host` there is, `root`, and makes each of the host's capabilities from
;; it. What every host has:
;;
;; - Host, to make a capability later or not at all;
;; - Arguments and Host-Environment, what the program was started with;
;; - Standard-Output and Standard-Error, the console;
;; - Host-Clock, the monotonic clock;
;; - Host-Resources, the files the program links;
;;
;; and the page's:
;;
;; - Host-Events, the page's input and its lifecycle;
;; - Host-Storage, the page's saved state;
;; - Host-Gpu, the page's WebGPU device;
;; - Page-Dom, the page's document;
;; - Page-Fetch, requests to a server;
;; - Page-Static-Resources, verified files from a published catalog;
;; - Page-File-Picker, the files a user chooses.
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
   (only (snail core task) Scheduler dispatch-in!)
   (only (snail shell resource) Host-Resources host-resources)
   (only (snail shell page) Host-Events Host-Storage host-events host-storage)
   (only (snail shell gpu) Host-Gpu host-gpu)

   (only (snail shell dom page) page-dom Page-Dom)

   (only (snail shell fetch page) page-fetch page-static-resources Page-Fetch Page-Static-Resources)


   (only (snail shell files page) page-file-picker Page-File-Picker))
  (begin

    (define (start (scheduler Scheduler) (main (Fn → Unit ! IO Suspend))) (→ Unit) (! IO)
      (dispatch-in! scheduler main)
      (unit))

    ;; ---- What every host has ----

    ;; A main that answers a Result ends with what went wrong, if
    ;; anything, as a failure of the program.
    (define (finish (result (Result Unit Io-Error))) (→ Unit)
      (match result
        ((Ok _) (unit))
        ((Err error) (panic (● error message)))))

    ;; The one `Host`: what makes every capability below.
    (define root (→ Host) (unsafe-host))

    (define (provide-host) (→ Host)
      root)

    (define (provide-arguments) (→ Arguments) (! IO)
      (host-arguments root))

    (define (provide-environment) (→ Host-Environment)
      (host-environment root))

    (define (provide-standard-output) (→ Standard-Output)
      (standard-output root))

    (define (provide-standard-error) (→ Standard-Error)
      (standard-error root))

    (define (provide-clock) (→ Host-Clock)
      (host-clock root))

    (define (provide-resources) (→ Host-Resources)
      (host-resources root))


    ;; ---- The page ----

    (define (provide-events) (→ Host-Events)
      (host-events root))

    (define (provide-storage) (→ Host-Storage)
      (host-storage root))

    (define (provide-gpu) (→ Host-Gpu)
      (host-gpu root))

    ;; The document delivers its events through the page's.
    (define (provide-dom) (→ Page-Dom)
      (page-dom root))

    (define (provide-static-resources) (→ Page-Static-Resources)
      (page-static-resources root))

    (define (provide-fetch) (→ Page-Fetch)
      (page-fetch root))

    (define (provide-file-picker) (→ Page-File-Picker)
      (page-file-picker root))

    ))
