;; A document engine over the shared page lifecycle. An Interface-Handler
;; describes pure model transitions and commands; `run-interface` makes
;; the page's document and fetch, runs the ordinary UI loop over them, and
;; hands them to each command.
(define-library (snail shell ui page)
  (export
   Command
   Interface-Handler
   run-interface)
  (import
   (snail core base)
   (snail core task)
   (snail shell page)
   (snail shell dom)
   (snail shell fetch)
   (snail shell ui))
  (begin

    ;; ---- Interfaces ----

    ;; What an update starts: it acts on the page's document and fetch,
    ;; which the loop gives it, and answers a message. D and F are their
    ;; types.
    (type (Command D F M) (Fn D F → M ! IO Suspend))

    ;; An interface is a handler, in the style of winit's: a record of
    ;; pure model transitions and views, and the commands an update
    ;; starts, which a script hands to `run-interface` as its last
    ;; statement.

    (record (Interface-Handler D F Model Message)
      ((initialize (Fn I32 → Model))
       (update (Fn Model Message → (Pair Model (List (Command D F Message)))))
       (view (Fn Model → (Html Message)))
       (window (Fn Model → (List (Attribute Message))))
       (messages (Fn Model → (List Message)))
       (save (Fn Model → Bytes))
       (restore (Fn Bytes → Model ! Suspend))))

    ;; The page's model, from its save or `initialize` with a seed, then
    ;; the interface's loop over the page's document and fetch.

    (define (run-interface
             (dom D)
             (fetch F)
             (events E)
             (storage S)
             (interface (Interface-Handler D F Model Message)))
      (→ Unit) (! IO Suspend)
      (∀ (Model Message E S F D)) (⊨ (Events E) (Page-Storage S) (Fetch F) (Dom D))
      (run-page events storage (lambda () ((● interface initialize) (random-seed events)))
                (● interface save)
                (● interface restore)
                (lambda (model save)
                  (present-interface dom fetch events interface model save))))

    ;; The loop runs a command as a thunk, so each of the update's commands
    ;; is handed the document and fetch here, where the loop has them.

    (define (present-interface
             (dom D)
             (fetch F)
             (events E)
             (interface (Interface-Handler D F Model Message))
             (model Model)
             (save (Fn Model → Unit ! IO Suspend)))
      (→ Unit) (! IO Suspend)
      (∀ (Model Message E F D)) (⊨ (Events E) (Fetch F) (Dom D))
      (run-ui dom
              model
              ((● interface messages) model)
              (lambda (model message)
                (match ((● interface update) model message)
                  ((Pair next commands)
                   (Pair next (map (lambda (command) (lambda () (command dom fetch)))
                                   commands)))))
              (● interface view)
              (● interface window)
              (lambda (model) (report-ready events))
              save)
      (unit))

    ))
