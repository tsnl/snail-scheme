;; A scene run by the page's host as a script is: main runs the scene with
;; what (snail target browser) provides, as the scheduler's first task, beside
;; a sleeping child. The HUD shows the count, which tells the check what
;; the scene's state is, and the buttons the check clicks.
(import
 (snail core base)
 (only (snail shell dom page) Page-Dom)
 (snail core task)
 (snail shell app)
 (snail shell wire)
 (only (snail core io) Host-Clock)

 (only (snail shell gpu)
       Host-Gpu
       Render-Pass-Descriptor
       Color-Attachment
       Clear
       Color
       view-of
       begin-render-pass
       create-command-encoder
       current-texture
       end-pass
       finish
       request-device
       submit)
 (only (snail shell page) Host-Events Host-Storage))

(record Counter
  ((count I64)
   (hovered I32)
   (leaving? Bool)))

(define (counting (count I64)) (→ Counter)
  (new Counter (count count) (hovered 0) (leaving? #t)))

(record Save
  ((count I64))
  (deriving Serialize Deserialize))

;; A key or Press 1 counts, Press 2 traps, and Press 3 removes its own
;; button; the HUD shows the action of the button under the pointer.
(define (step (counter Counter) (input Input)) (→ Counter)
  (match input
    ((Key-Down _ _) (counting (+ (● counter count) 1)))
    ((Press 1 _) (counting (+ (● counter count) 1)))
    ((Press 2 _) (panic "a deliberate update trap"))
    ((Press 3 _)
     (new Counter (count (● counter count)) (hovered (● counter hovered)) (leaving? #f)))
    ((Hover action _)
     (new Counter (count (● counter count)) (hovered action) (leaving? (● counter leaving?))))
    (_ counter)))

;; A frame clears the canvas: the check counts the frames the page submits.
(define (cleared (gpu Host-Gpu)) (→ Unit) (! IO Suspend)
  (request-device gpu)
  (let* ((canvas (current-texture gpu))
         (encoder (create-command-encoder gpu))
         (pass (begin-render-pass gpu encoder
                                  (new Render-Pass-Descriptor
                                    (colors (list (Some (new Color-Attachment
                                                          (view (view-of gpu (● canvas texture) 1))
                                                          (resolve (None))
                                                          (load (Clear (new Color
                                                                         (red 0.06)
                                                                         (green 0.08)
                                                                         (blue 0.11)
                                                                         (alpha 1.0))))
                                                          (store #t)))))
                                    (depth (None))))))
    (end-pass gpu pass)
    (submit gpu (list (finish gpu encoder)))))

(define (panels (counter Counter)) (→ (List Panel))
  (list (new Panel (key "counter") (place (At (Top-Left) 0))
             (widgets (append (list (label "count" (i64->string (● counter count)))
                                    (label "hovered" (repr (● counter hovered)))
                                    (button "add" "Add" 1)
                                    (button "trap" "Trap" 2))
                              (if (● counter leaving?) (list (button "leave" "Leave" 3)) (Nil)))))))

(define (counter (gpu Host-Gpu)) (→ (Scene-Handler Counter Unit))
  (new Scene-Handler
    (initialize (lambda (seed width height) (counting 0)))
    (update step)
    (start (lambda () (unit)))
    (draw (lambda (counter drawn) (cleared gpu)))
    (hud panels)
    (image-url (lambda (drawing image) ""))
    (save (lambda (counter) (serialize (new Save (count (● counter count))))))
    (restore (lambda (bytes) (counting (● (ann (deserialize bytes) Save) count))))))

(define (main (gpu Host-Gpu) (dom Page-Dom) (events Host-Events) (storage Host-Storage))
  (→ Unit) (! IO Suspend)
  ;; A task keeps what it closed over across its waits.
  (let ((marker 17))
    (dispatch (lambda ()
                (yield)
                (unless (= marker 17)
                  (panic "a child lost what it closed over"))
                (sleep 100000)))
    (run-scene dom events storage (counter gpu))))
