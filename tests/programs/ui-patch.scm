(import
 (snail core base)
 (snail core io)
 (snail shell task)
 (snail shell dom)
 (snail shell dom memory)
 (snail shell ui))

;; The reconciler's cases, a view per step, each click on "next" moving to
;; the next. The trace after each "fire" line is what one step changed:
;; an attribute removed and a flag property cleared (step 1), keyed
;; children inserted at the front (1) and in the middle (2), an element
;; whose tag changed replaced and a text replaced by an element (2), a
;; listener made again when its captures change (3), and keyed children
;; removed and reordered (4). In step 5 the view is visually identical.
;; The same listener calls the new closure without a single DOM operation.

(enum Msg
  (Next ((from I64))))

(define (update (step I64) (message Msg)) (→ (Pair I64 (List (Fn → Msg))))
  (match message ((Next from)
                  (unless (= from step) (panic "listener captured a stale model"))
                  (new Pair (first (+ from 1)) (second (Nil))))))

(define (view (step I64)) (→ (Html Msg))
  (Element "div"
           (Nil)
           (list (Element "button"
                          (list (Attr "id" "next")
                                (On "click"
                                    (if (>= step 3) (list (Pointer)) (Nil))
                                    (Allow)
                                    (lambda (event) (Next step))))
                          (list (Text "next")))
                 (if (>= step 2)
                     (Element "span" (Nil) (list (Text "two")))
                     (Element "p"
                              (if (= step 0) (list (Attr "class" "first")) (Nil))
                              (list (Text (if (= step 0) "zero" "one")))))
                 (if (>= step 2) (Element "em" (Nil) (list (Text "tail"))) (Text "tail"))
                 (Element "input" (if (= step 0) (list (Flag-Property "disabled" #t)) (Nil)) (Nil))
                 (Element "ul" (Nil) (map item (items step))))))

(define (items (step I64)) (→ (List String))
  (cond ((= step 0) (list "b" "c"))
        ((= step 1) (list "a" "b" "c"))
        ((< step 4) (list "a" "x" "b" "c"))
        (else (list "c" "b"))))

(define (item (name String)) (→ (Html Msg))
  (Element "li" (list (Keyed name)) (list (Text name))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (dispatch
   (lambda ()
     (let ((result (with-memory-dom (list (Fire "next" "click" no-event)
                                          (Fire "next" "click" no-event)
                                          (Fire "next" "click" no-event)
                                          (Fire "next" "click" no-event)
                                          (Fire "next" "click" no-event))
                                    (lambda (dom)
                                      (run-ui dom 0
                                              (Nil)
                                              (lambda (model message) (update model message))
                                              view
                                              (lambda (step) (Nil))
                                              (lambda (step) (unit))
                                              (lambda (step) (unit)))))))
       (ok-or-panic (write-line out (string-append "step " (show (● result first)))))
       (ok-or-panic (write-line out (document->html (● result second))))
       (for-each (lambda (text) (ok-or-panic (write-line out text)))
                 (document-trace (● result second))))))
  (Ok (unit)))
