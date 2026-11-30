(import
 (snail core base)
 (snail core io)
 (snail shell task)
 (snail shell dom)
 (snail shell dom memory)
 (snail shell ui))

;; A checkpoint may suspend, as a storage write does. A command still
;; running finishes meanwhile, and its answer reaches the model before the
;; document closes.
(record Model
  ((text String)))

(enum Msg
  (Start)
  (Finished ((text String))))

(define (update (model Model) (message Msg)) (→ (Pair Model (List (Fn → Msg))))
  (match message
    ((Start)
     (new Pair
       (first (new Model (text "working")))
       (second (list (lambda () (yield) (Finished "finished"))))))
    ((Finished text) (new Pair (first (new Model (text text))) (second (Nil))))))

(define (view (model Model)) (→ (Html Msg))
  (Element "p" (Nil) (list (Text (● model text)))))

(define (window (model Model)) (→ (List (Attribute Msg)))
  (Nil))

(define (checkpoint (model Model)) (→ Unit)
  (yield))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (match (with-memory-dom (list (Hide) (Hide))
                                           (lambda (dom)
                                             (run-ui dom (new Model (text "idle"))
                                                     (list (Start))
                                                     (lambda (model message) (update model message))
                                                     (lambda (model) (view model))
                                                     (lambda (model) (window model))
                                                     (lambda (model) (unit))
                                                     (lambda (model) (checkpoint model)))))
                     ((Pair model document) (result-let* ((_ (write-line out (● model text))))
                                              (write-line out
                                                          (document->html
                                                           document)))))))
    (Ok (unit))))
