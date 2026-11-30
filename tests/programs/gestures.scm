;; What pointer events mean: pointing, a tap, a drag past eight pixels, a
;; two-finger pinch and a cancelled touch.
(import
 (snail core base)
 (snail core io)
 (snail shell app))

(define (gesture-text (gesture Gesture)) (→ String)
  (match gesture
    ((Point x y) (string-append "point " (show x) "," (show y)))
    ((Tap x y button) (string-append "tap " (show x) "," (show y) " button " (show button)))
    ((Drag dx dy) (string-append "drag " (show dx) "," (show dy)))
    ((Pinch ratio) (string-append "pinch " (show ratio)))))

;; Feeds the inputs in order and prints what each one meant.
(define (play (out Standard-Output) (name String) (inputs (List Input))) (→ (Result Unit Io-Error))
  (write-line out (string-append name ": "
                                 (string-join (● (fold-left (lambda (state input)
                                                              (match (recognize
                                                                      (● state first)
                                                                      input)
                                                                ((Pair gestures meanings)
                                                                 (new Pair (first gestures)
                                                                      (second (append
                                                                               (● state second)
                                                                               (map gesture-text
                                                                                    meanings)))))))
                                                            (new Pair
                                                              (first no-gestures)
                                                              (second (Nil)))
                                                            inputs)
                                                 second)
                                              "; "))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (play out "pointing" (list (Pointer-Move 1 10 10) (Pointer-Move 1 12 11))))
                (_ (play out
                         "tap"
                         (list (Pointer-Down 1 10 10 0)
                               (Pointer-Move 1 13 12)
                               (Pointer-Up 1 13 12))))
                (_ (play out "right tap" (list (Pointer-Down 1 10 10 2) (Pointer-Up 1 10 10))))
                (_ (play out "drag"
                         (list (Pointer-Down 1 10 10 0)
                               (Pointer-Move 1 15 10)
                               (Pointer-Move 1 20 10)
                               (Pointer-Move 1 24 13)
                               (Pointer-Up 1 24 13))))
                (_ (play out "pinch"
                         (list (Pointer-Down 1 0 0 0)
                               (Pointer-Down 2 100 0 0)
                               (Pointer-Move 2 50 0)
                               (Pointer-Move 1 -50 0)
                               (Pointer-Up 2 50 0)
                               (Pointer-Up 1 -50 0))))
                (_ (play out "cancel"
                         (list (Pointer-Down 1 10 10 0)
                               (Pointer-Cancel 1)
                               (Pointer-Up 1 10 10)
                               (Pointer-Move 1 11 11))))
                (_ (play out "lifting a finger from a pinch"
                         (list (Pointer-Down 1 0 0 0)
                               (Pointer-Down 2 100 0 0)
                               (Pointer-Up 2 100 0)
                               (Pointer-Move 1 40 0)
                               (Pointer-Up 1 40 0))))
                (_ (play out "a press that never released"
                         (list (Pointer-Down 1 0 0 0)
                               (Pointer-Down 1 50 50 0)
                               (Pointer-Up 1 51 50)))))
    (Ok (unit))))
