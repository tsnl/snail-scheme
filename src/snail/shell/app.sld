;; Interactive applications. An application is pure functions over its
;; state, two that convert the state to and from what it saves, and two
;; that draw it, with a drawing state of their own:
;;
;;   init    : seed width height -> State
;;   update  : State Input -> State
;;   start   : -> Drawing
;;   draw    : State Drawing -> Drawing, through `gpu`
;;   hud     : State -> (List Panel)
;;   image-url : Drawing Key -> String, the address of an image the HUD shows
;;   save    : State -> Bytes
;;   restore : Bytes -> State
;;
;; A script runs one with `run-scene`, given a Scene-Handler of the eight.
;; Its loop draws each event's state; (snail shell page) owns boot,
;; restore and durable saves for both browser engines. The drawing state
;; holds what drawing keeps between frames, such as an atlas and the
;; images it has read back for the HUD's `Image` widgets; it is never
;; saved, and starts again with each page or module, as the GPU's objects
;; do.
;; Time is input, so the state decides how its simulation advances. A
;; scene draws with its `Gpu`, as Siegework does through the forward
;; renderer (`(snail shell graphics renderer)`), and a `Camera` says where
;; it is seen from, for picking; the HUD is a tree in the page's
;; document, changed through `dom` where it differs after each input
;; (after time, at most ten times a second). A durable save may be
;; much smaller than the state: a record of how to rebuild it.
(define-library (snail shell app)
  (export
   Input
   Key-Down
   Key-Up
   Pointer-Down
   Pointer-Move
   Pointer-Delta
   Pointer-Lock
   Pointer-Up
   Pointer-Cancel
   Wheel
   Resize
   Press
   Hover
   Elapsed
   key-left
   key-right
   key-up
   key-down
   key-escape
   key-enter
   key-space
   key-shift
   Vec3
   Projection
   Perspective
   Orthographic
   Camera
   Gesture
   Point
   Tap
   Drag
   Pinch
   Gestures
   no-gestures
   recognize
   Tone
   Plain
   Good
   Warning
   Danger
   Muted
   Suggested
   Control
   Enabled
   Disabled
   Selected
   Look
   Look-help-set
   Look-tone-set
   look
   Widget
   Label
   Button
   Dial
   Link
   Text
   Span
   Normal
   Strong
   Image
   label
   button
   Corner
   Top-Left
   Top-Right
   Bottom-Left
   Bottom-Right
   Place
   At
   Dialog
   Banner
   Panel
   Ray
   pointer-ray
   screen-axes
   ground-point
   Event
   Frame-Event
   Input-Event
   Hud-Event
   Files-Event
   Hidden
   Save-Requested
   Events
   next-event
   Frame-Pacer
   frame-pacer
   pace-frame!
   Page-Storage
   load-save
   Scene-Handler
   run-scene
   Game-Display
   game-display
   display-frame!
   presented!
   interrupt-display!
   meter-view
   Display-Change
   Show-Meter
   Refresh-Divisor
   display-settings
   change-display!)
  (import
   (except (snail core base) instance)
   (snail core task)
   (snail shell math)
   (snail shell page)
   (snail core table)
   (only (snail shell wire) derive-serialize derive-deserialize)
   (only (snail shell dom) Dom no-event Allow Checked Value Chords Chord document-root)
   (only (snail core io) Clock monotonic-nanoseconds)
   (rename (snail shell gpu) (Image Gpu-Image))
   (prefix (snail shell ui) ui:)
   (snail core base))
  (begin

    ;; ---- Input ----

    ;; Keys are lower-case code points, or the named codes below, and a key
    ;; pressed with Shift says so; keys pressed with Ctrl, Alt or Meta stay
    ;; with the browser and never arrive. Pointer
    ;; events name the pointer, so several fingers can be told apart; the
    ;; wheel reports pixels. A press or hover reports the action and
    ;; argument of a HUD button; hovering off a button reports action 0.
    ;; Elapsed reports the milliseconds since the last display frame.
    (enum Input
      (Key-Down ((key I32) (shift Bool)))
      (Key-Up ((key I32)))
      (Pointer-Down ((pointer I32) (x I32) (y I32) (button I32)))
      (Pointer-Move ((pointer I32) (x I32) (y I32)))
      (Pointer-Delta ((dx I32) (dy I32)))
      (Pointer-Lock ((locked Bool)))
      (Pointer-Up ((pointer I32) (x I32) (y I32)))
      (Pointer-Cancel ((pointer I32)))
      (Wheel ((pixels I32)))
      (Resize ((width I32) (height I32)))
      (Press ((action I32) (argument I32)))
      (Hover ((action I32) (argument I32)))
      (Elapsed ((milliseconds I32))))

    (define key-left (→ I32) 1)

    (define key-right (→ I32) 2)

    (define key-up (→ I32) 3)

    (define key-down (→ I32) 4)

    (define key-escape (→ I32) 27)

    (define key-enter (→ I32) 13)

    (define key-shift (→ I32) 16)

    (define key-space (→ I32) 32)

    ;; The kinds match the input encoding in host/browser/host.mjs. A press
    ;; or hover is no kind: a HUD listener's function makes it.

    (define (decode-input (kind I32) (a I32) (b I32) (c I32) (d I32)) (→ Input)
      (case kind
        ((1) (Key-Down a (= b 1)))
        ((2) (Key-Up a))
        ((3) (Pointer-Down a b c d))
        ((4) (Pointer-Move a b c))
        ((5) (Pointer-Up a b c))
        ((6) (Pointer-Cancel a))
        ((7) (Wheel a))
        ((8) (Resize a b))
        ((18) (Pointer-Delta a b))
        ((19) (Pointer-Lock (= a 1)))
        (else (Elapsed a))))

    ;; ---- Gestures ----

    ;; What pointers mean, the same for a mouse, a pen and fingers: a press
    ;; released within eight pixels is a tap, one that moves farther drags,
    ;; two fingers pinch, and a pointer moving with nothing pressed points.
    ;; A pinch reports how much the fingers' distance shrank, as a ratio.
    (enum Gesture
      (Point ((x I32) (y I32)))
      (Tap ((x I32) (y I32) (button I32)))
      (Drag ((dx I32) (dy I32)))
      (Pinch ((ratio F32))))

    ;; A pressed pointer is held until it moves eight pixels from where it
    ;; went down, and then drags. One that shared the screen with another is
    ;; part of a pinch for good: it never taps or drags, so lifting one
    ;; finger of a pinch does not pan.
    (enum Mode
      (Holding)
      (Dragging)
      (Pinched))

    ;; A pressed pointer: where it went down, and where it was last.
    (record Contact
      ((pointer I32)
       (button I32)
       (start-x I32)
       (start-y I32)
       (x I32)
       (y I32)
       (mode Mode)))

    ;; The pressed pointers, in the order they went down.
    (record Gestures
      ((contacts (List Contact))))

    (define no-gestures (→ Gestures) (new Gestures (contacts (Nil))))

    ;; Reads one input, returning the pointers still pressed and what the
    ;; input meant. Inputs other than pointers mean nothing here.

    (define (recognize (gestures Gestures) (input Input)) (→ (Pair Gestures (List Gesture)))
      (let ((contacts (● gestures contacts)))
        (match input
          ((Pointer-Down pointer x y button)
           (Pair (new Gestures
                   (contacts (press-contact contacts
                                            (new Contact
                                              (pointer pointer)
                                              (button button)
                                              (start-x x)
                                              (start-y y)
                                              (x x)
                                              (y y)
                                              (mode (Holding)))))) (Nil)))
          ((Pointer-Move pointer x y) (move-contact contacts pointer x y))
          ((Pointer-Up pointer x y) (release-contact contacts pointer x y))
          ((Pointer-Cancel pointer)
           (Pair (new Gestures (contacts (without-contact contacts pointer))) (Nil)))
          (_ (Pair gestures (Nil))))))

    ;; A pointer that goes down again replaces its old press, which also
    ;; recovers from a release that never arrived.

    (define (press-contact (contacts (List Contact)) (contact Contact)) (→ (List Contact))
      (let ((pressed (append (without-contact contacts (● contact pointer)) (list contact))))
        (match pressed
          ((Cons _ (Nil)) pressed)
          (_ (map (lambda (c) (Contact-mode-set c (Pinched))) pressed)))))

    (define (without-contact (contacts (List Contact)) (pointer I32)) (→ (List Contact))
      (filter (lambda (c) (not (= (● c pointer) pointer))) contacts))

    ;; A pointer pressed alone may drag; among others, moves pinch. A moving
    ;; pointer that is not pressed points.

    (define (move-contact (contacts (List Contact)) (pointer I32) (x I32) (y I32))
      (→ (Pair Gestures (List Gesture)))
      (match (find (lambda (c) (= (● c pointer) pointer)) contacts)
        ((Some contact) (if (match contacts ((Cons _ (Nil)) #t) (_ #f))
                            (lone-move contact x y)
                            (let ((moved (map (lambda (c)
                                                (if (= (● c pointer) pointer)
                                                    (Contact-y-set (Contact-x-set c x) y)
                                                    c))
                                              contacts)))
                              (Pair (new Gestures (contacts moved)) (pinch contacts moved)))))
        ((None) (Pair (new Gestures (contacts contacts)) (list (Point x y))))))

    ;; A held pointer drags once it is eight pixels from where it went down,
    ;; and its first drag covers the whole way from there.

    (define (lone-move (contact Contact) (x I32) (y I32)) (→ (Pair Gestures (List Gesture)))
      (let ((moved (Contact-y-set (Contact-x-set contact x) y)))
        (match (● contact mode)
          ((Dragging)
           (Pair (new Gestures (contacts (list moved)))
                 (list (Drag (- x (● contact x)) (- y (● contact y))))))
          ((Holding) (if (far? contact x y)
                         (Pair (new Gestures (contacts (list (Contact-mode-set moved (Dragging)))))
                               (list (Drag (- x (● contact start-x))
                                           (- y (● contact start-y)))))
                         (Pair (new Gestures (contacts (list moved))) (Nil))))
          ((Pinched) (Pair (new Gestures (contacts (list moved))) (Nil))))))

    (define (far? (contact Contact) (x I32) (y I32)) (→ Bool)
      (let ((dx (- x (● contact start-x))) (dy (- y (● contact start-y))))
        (> (+ (* dx dx) (* dy dy)) 64)))

    (define (pinch (before (List Contact)) (after (List Contact))) (→ (List Gesture))
      (let ((old (spread before)) (updated (spread after)))
        (if (and (> old 0.0) (> updated 0.0) (not (= old updated)))
            (list (Pinch (/ old updated)))
            (Nil))))

    ;; The distance between the first two pointers.

    (define (spread (contacts (List Contact))) (→ F32)
      (match contacts
        ((Cons a (Cons b _))
         (let ((dx (i32->f32 (- (● a x) (● b x))))
               (dy (i32->f32 (- (● a y) (● b y)))))
           (sqrt (+ (* dx dx) (* dy dy)))))
        (_ 0.0)))

    ;; Only a pointer still held, near where it went down, taps.

    (define (release-contact (contacts (List Contact)) (pointer I32) (x I32) (y I32))
      (→ (Pair Gestures (List Gesture)))
      (match (find (lambda (c) (= (● c pointer) pointer)) contacts)
        ((Some contact)
         (Pair (new Gestures (contacts (without-contact contacts pointer))) (match (● contact mode)
                                                                              ((Holding)
                                                                               (if
                                                                                (far? contact x y)
                                                                                (Nil)
                                                                                (list (Tap x
                                                                                           y
                                                                                           (●
                                                                                            contact
                                                                                            button)))))
                                                                              (_ (Nil)))))
        ((None) (Pair (new Gestures (contacts contacts)) (Nil)))))

    ;; ---- HUD ----

    ;; `Suggested` marks the control to use next.
    (enum Tone
      (Plain)
      (Good)
      (Warning)
      (Danger)
      (Muted)
      (Suggested))

    (enum Control
      (Enabled)
      (Disabled)
      (Selected))

    ;; How a widget appears: `key` identifies it from one update to the next
    ;; and names it for the page's style, `icon` names a symbol the style
    ;; draws, `help` is its tooltip and accessible description, and `badge`
    ;; marks a corner of it.
    (record Look
      ((key String)
       (icon String)
       (help String)
       (tone Tone)
       (badge String)))

    (define (look (key String)) (→ Look)
      (new Look (key key) (icon "") (help "") (tone (Plain)) (badge "")))

    ;; A button reports its action and argument through `Press`, with a
    ;; caption beneath its text and a ring around it filled to a fraction,
    ;; when the fraction is not negative. A dial is a round readout. A link
    ;; opens `url` in a new page and reports nothing. A text is a label
    ;; whose words may be strong in places. An image shows the
    ;; application's image `image`, `width` by `height` texels, each
    ;; `scale` pixels wide; the scene's `image-url` gives its address.
    (enum Widget
      (Label ((look Look) (text String)))
      (Button ((look Look)
               (text String)
               (caption String)
               (action I32)
               (argument I32)
               (control Control)
               (ring F32)))
      (Dial ((look Look) (text String) (fraction F32)))
      (Link ((look Look) (text String) (url String)))
      (Text ((look Look) (spans (List Span))))
      (Image ((look Look) (image I32) (width I32) (height I32) (scale I32))))

    (enum Span
      (Normal ((words String)))
      (Strong ((words String))))

    ;; The widgets most panels are made of: a plain label, and an enabled
    ;; button without caption or ring that presses `action` with argument
    ;; 0.

    (define (label (key String) (text String)) (→ Widget)
      (Label (look key) text))

    (define (button (key String) (text String) (action I32)) (→ Widget)
      (Button (look key) text "" action 0 (Enabled) -1.0))

    (enum Corner
      (Top-Left)
      (Top-Right)
      (Bottom-Left)
      (Bottom-Right))

    ;; Panels in a corner stack in columns: column 0 against the side of the
    ;; screen, later ones farther in, each running from the corner in the
    ;; order given. A dialog sits in the middle over a backdrop that presses
    ;; `dismiss` when touched. A banner sits across the top and lets input
    ;; through to the game beneath it, except on its links.
    (enum Place
      (At ((corner Corner) (column I32)))
      (Dialog ((dismiss I32)))
      (Banner))

    (record Panel
      ((key String)
       (place Place)
       (widgets (List Widget))))

    ;; ---- The HUD's document ----

    ;; The HUD as the trees the page's overlay holds: each corner with its
    ;; panels in columns, the banner with its, and the dialogs with theirs
    ;; over a backdrop that presses the last dialog's `dismiss`. The page's
    ;; style lays them out (host/browser/style.css), and an application's
    ;; own colors widgets by their data-key, data-icon, data-tone and
    ;; data-badge. A panel or widget keeps its node while its key and tag
    ;; stay, so hover and focus survive the updates; siblings' keys differ,
    ;; as (snail shell ui) requires. A listener's function makes the input
    ;; its event is. `url` gives the address of the application's image
    ;; by its key.

    (define (hud-html (panels (List Panel)) (url (Fn I32 → String))) (→ (List (ui:Html Input)))
      (append (map (lambda (corner) (corner-html corner panels url))
                   (list "top-left" "top-right" "bottom-left" "bottom-right"))
              (list (ui:Element "div"
                                (list (ui:Attr "class" "banner"))
                                (map (lambda (panel) (panel-html panel url))
                                     (placed "banner" panels)))
                    (dialogs-html (placed "dialog" panels) url))))

    ;; Where a panel goes: a corner by its class in the page's style, the
    ;; banner or the dialogs.

    (define (place-name (place Place)) (→ String)
      (match place
        ((At (Top-Left) _) "top-left")
        ((At (Top-Right) _) "top-right")
        ((At (Bottom-Left) _) "bottom-left")
        ((At (Bottom-Right) _) "bottom-right")
        ((Dialog _) "dialog")
        ((Banner) "banner")))

    (define (placed (name String) (panels (List Panel))) (→ (List Panel))
      (filter (lambda (panel) (= (place-name (● panel place)) name)) panels))

    (define (panel-column (panel Panel)) (→ I32)
      (match (● panel place)
        ((At _ column) column)
        (_ 0)))

    ;; A corner's columns, column 0 first, each holding its panels in the
    ;; order given.

    (define (corner-html (corner String) (panels (List Panel)) (url (Fn I32 → String)))
      (→ (ui:Html Input))
      (let ((here (placed corner panels)))
        (ui:Element "div"
                    (list (ui:Attr "class" (string-append "corner " corner)))
                    (map (lambda (column)
                           (ui:Element "div"
                                       (list (ui:Keyed (repr column)) (ui:Attr "class" "column"))
                                       (map (lambda (panel) (panel-html panel url))
                                            (filter (lambda (panel) (= (panel-column panel) column))
                                                    here))))
                         (list-sort < (delete-duplicates = (map panel-column here)))))))

    (define (dialogs-html (dialogs (List Panel)) (url (Fn I32 → String))) (→ (ui:Html Input))
      (let ((dismiss (fold-left (lambda (dismiss panel)
                                  (match (● panel place)
                                    ((Dialog action) action)
                                    (_ dismiss)))
                                0
                                dialogs)))
        (ui:Element "div"
                    (list (ui:Attr "class" (if (null? dialogs) "dialogs" "dialogs open")))
                    (Cons (ui:Element "div"
                                      (list (ui:Attr "class" "backdrop")
                                            (ui:On "click"
                                                   (Nil)
                                                   (Allow)
                                                   (lambda (_) (Press dismiss 0))))
                                      (Nil))
                          (map (lambda (panel) (panel-html panel url)) dialogs)))))

    (define (panel-html (panel Panel) (url (Fn I32 → String))) (→ (ui:Html Input))
      (ui:Element "div"
                  (list (ui:Keyed (● panel key))
                        (ui:Attr "class" "panel")
                        (ui:Attr "data-key" (● panel key)))
                  (map (lambda (widget) (widget-html widget url)) (● panel widgets))))

    ;; ---- Widgets ----

    ;; A widget is an icon the style draws and its text, a button also its
    ;; caption; a text's words are spans, strong in places.

    (define (widget-html (widget Widget) (url (Fn I32 → String))) (→ (ui:Html Input))
      (match widget
        ((Label face text)
         (ui:Element "div" (faced "label" face text) (list (part "icon" "") (part "text" text))))
        ((Button face text caption action argument control ring)
         (ui:Element "button"
                     (append (faced "button" face text) (pressing action argument control ring))
                     (list (part "icon" "") (part "text" text) (part "caption" caption))))
        ((Dial face text fraction)
         (ui:Element "div"
                     (Cons (filled fraction) (faced "dial" face text))
                     (list (part "icon" "") (part "text" text))))
        ((Link face text url)
         (ui:Element "a"
                     (append (faced "link" face text)
                             (list (ui:Attr "target" "_blank")
                                   (ui:Attr "rel" "noopener")
                                   (ui:Attr "href" url)))
                     (list (part "icon" "") (part "text" text))))
        ((Text face spans)
         (ui:Element "div"
                     (faced "label" face "")
                     (list (part "icon" "")
                           (ui:Element "span"
                                       (list (ui:Attr "class" "text"))
                                       (map span-html spans)))))
        ((Image face image width height scale) (image-html face (url image) width height scale))))

    ;; What every widget but an image says of itself: its class, the key
    ;; that keeps its node, its look for the page's style, and for
    ;; assistive technology its help after its text. An attribute given ""
    ;; is absent.

    (define (faced (class String) (face Look) (text String)) (→ (List (ui:Attribute Input)))
      (let ((help (● face help)))
        (list (ui:Keyed (● face key))
              (ui:Attr "class" class)
              (ui:Attr "data-key" (● face key))
              (ui:Attr "data-icon" (● face icon))
              (ui:Attr "data-badge" (● face badge))
              (ui:Attr "data-tone" (tone-name (● face tone)))
              (ui:Attr "title" help)
              (ui:Attr "aria-label"
                       (cond ((= help "") "")
                             ((= text "") help)
                             (else (string-append text " " help)))))))

    (define (tone-name (tone Tone)) (→ String)
      (match tone
        ((Plain) "plain")
        ((Good) "good")
        ((Warning) "warning")
        ((Danger) "danger")
        ((Muted) "muted")
        ((Suggested) "suggested")))

    ;; A part of a widget, empty when it has no text, so the style can hide
    ;; it.

    (define (part (class String) (text String)) (→ (ui:Html Input))
      (ui:Element "span"
                  (list (ui:Attr "class" class))
                  (if (= text "") (Nil) (list (ui:Text text)))))

    (define (span-html (span Span)) (→ (ui:Html Input))
      (match span
        ((Normal words) (ui:Element "span" (Nil) (list (ui:Text words))))
        ((Strong words) (ui:Element "strong" (Nil) (list (ui:Text words))))))

    ;; A button's state, its ring, and its listeners: a click presses it,
    ;; and the pointer entering and leaving it hover on and off it.

    (define (pressing (action I32) (argument I32) (control Control) (ring F32))
      (→ (List (ui:Attribute Input)))
      (list (ui:Flag-Property "disabled" (match control ((Disabled) #t) (_ #f)))
            (ui:Attr "aria-pressed" (match control ((Selected) "true") (_ "")))
            (ui:Attr "data-ring" (if (>= ring 0.0) "true" ""))
            (filled ring)
            (ui:On "click" (Nil) (Allow) (lambda (_) (Press action argument)))
            (ui:On "pointerenter" (Nil) (Allow) (lambda (_) (Hover action argument)))
            (ui:On "pointerleave" (Nil) (Allow) (lambda (_) (Hover 0 0)))))

    ;; How full a dial or ring is, for the style's gradients: a fraction
    ;; within 0 and 1 as a percentage to a tenth.

    (define (filled (fraction F32)) (→ (ui:Attribute Input))
      (let ((tenths (f32->i32 (round (* 1000.0 (max 0.0 (min 1.0 fraction)))))))
        (ui:Attr "style"
                 (string-append "--fraction: "
                                (repr (quotient tenths 10))
                                "."
                                (repr (remainder tenths 10))
                                "%"))))

    ;; An image's texels stay crisp at its scale. Until it has a URL, its
    ;; box is empty.

    (define (image-html (face Look) (url String) (width I32) (height I32) (scale I32))
      (→ (ui:Html Input))
      (ui:Element "div"
                  (list (ui:Keyed (● face key))
                        (ui:Attr "class" "image")
                        (ui:Attr "data-key" (● face key))
                        (ui:Attr "title" (● face help))
                        (ui:Attr "style" (box-style (* width scale) (* height scale))))
                  (if (= url "")
                      (Nil)
                      (list (ui:Element "img"
                                        (list (ui:Attr "src" url)
                                              (ui:Attr "style"
                                                       (string-append
                                                        (box-style (* width scale) (* height scale))
                                                        "; image-rendering: pixelated")))
                                        (Nil))))))

    (define (box-style (width I32) (height I32)) (→ String)
      (string-append "width: " (repr width) "px; height: " (repr height) "px"))

    ;; ---- Cameras and picking ----

    (record Vec3
      ((x F32)
       (y F32)
       (z F32))
      (deriving Serialize Deserialize))

    ;; A perspective projection with a vertical field of view, or an
    ;; orthographic one showing `height` world units from the bottom of the
    ;; screen to the top.
    (enum Projection
      (Perspective ((fov F32)))
      (Orthographic ((height F32)))
      (deriving Serialize Deserialize))

    ;; Where a scene is seen from and looked at, up being +y.
    (record Camera
      ((eye Vec3)
       (target Vec3)
       (projection Projection))
      (deriving Serialize Deserialize))


    ;; A ray from `origin` along the unit array `direction`.
    (record Ray
      ((origin Vec3)
       (direction Vec3)))

    ;; The ray through the center of pixel (x, y), using the same projection
    ;; as the host. A perspective ray leaves the eye; an orthographic one
    ;; leaves the pixel's point on the plane through the eye.

    (define (pointer-ray (view Camera) (x I32) (y I32) (width I32) (height I32)) (→ Ray)
      (let* ((eye (● view eye)) (forward (normalize (subtract (● view target) eye)))
             (axes (screen-axes view)) (right (● axes first)) (up (● axes second))
             (aspect (/ (i32->f32 width) (i32->f32 (max height 1))))
             (px (- (* 2.0 (/ (+ (i32->f32 x) 0.5) (i32->f32 (max width 1)))) 1.0))
             (py (- 1.0 (* 2.0 (/ (+ (i32->f32 y) 0.5) (i32->f32 (max height 1)))))))
        (match (● view projection)
          ((Perspective fov)
           (let ((half (f64->f32 (tan (/ (f32->f64 fov) 2.0)))))
             (new Ray (origin eye)
                  (direction (normalize (add forward
                                             (add (scale right (* px (* half aspect)))
                                                  (scale up (* py half)))))))))
          ((Orthographic height)
           (let ((half (/ height 2.0)))
             (new Ray
               (origin (add eye (add (scale right (* px (* half aspect))) (scale up (* py half)))))
               (direction forward)))))))

    ;; The directions of the screen's right and up in the world. A camera
    ;; looking straight down has up toward -z, so it shows the ground as a
    ;; map with the far side at the top, as a camera tilted down from +z
    ;; would; the renderer uses the same rule.

    (define (screen-axes (view Camera)) (→ (Pair Vec3 Vec3))
      (let* ((forward (normalize (subtract (● view target) (● view eye))))
             (sky (if (> (abs (● forward y)) 0.999)
                      (new Vec3 (x 0.0) (y 0.0) (z -1.0))
                      (new Vec3 (x 0.0) (y 1.0) (z 0.0))))
             (right (normalize (cross forward sky))))
        (Pair right (cross right forward))))

    ;; Where the ray through pixel (x, y) meets the ground plane y = 0.

    (define (ground-point (view Camera) (x I32) (y I32) (width I32) (height I32)) (→ (Option Vec3))
      (let* ((ray (pointer-ray view x y width height))
             (origin (● ray origin))
             (direction (● ray direction)))
        (if (>= (● direction y) 0.0)
            (None)
            (Some (add origin (scale direction (/ (negate (● origin y)) (● direction y))))))))

    (define (add (a Vec3) (b Vec3)) (→ Vec3)
      (new Vec3 (x (+ (● a x) (● b x))) (y (+ (● a y) (● b y))) (z (+ (● a z) (● b z)))))

    (define (subtract (a Vec3) (b Vec3)) (→ Vec3)
      (new Vec3 (x (- (● a x) (● b x))) (y (- (● a y) (● b y))) (z (- (● a z) (● b z)))))

    (define (scale (v Vec3) (k F32)) (→ Vec3)
      (new Vec3 (x (* (● v x) k)) (y (* (● v y) k)) (z (* (● v z) k))))

    (define (cross (a Vec3) (b Vec3)) (→ Vec3)
      (new Vec3 (x (- (* (● a y) (● b z)) (* (● a z) (● b y))))
           (y (- (* (● a z) (● b x)) (* (● a x) (● b z))))
           (z (- (* (● a x) (● b y)) (* (● a y) (● b x))))))

    (define (normalize (v Vec3)) (→ Vec3)
      (scale v
             (/ 1.0
                (sqrt (+ (* (● v x) (● v x))
                         (+ (* (● v y) (● v y)) (* (● v z) (● v z))))))))

    ;; ---- Application events ----

    ;; Frame already names the drawing data above; Frame-Event names a tick.
    ;; Files-Event says the user dropped or picked files, which `chosen-files` lists
    ;; ((snail shell files)).
    (enum Event
      (Frame-Event ((elapsed I32)))
      (Input-Event ((input Input)))
      (Hud-Event ((listener I32)))
      (Files-Event ((count I32)))
      (Hidden)
      (Save-Requested))

    (define (next-event (events E)) (→ Event) (! IO Suspend) (∀ (E)) (⊨ (Events E))
      (match (poll-event events)
        (0 (wait-event events) (next-event events))
        (11 (Frame-Event (event-field events 0)))
        (12 (Hidden))
        (14 (Hud-Event (event-field events 0)))
        (16 (Save-Requested))
        (17 (Files-Event (event-field events 0)))
        (kind (Input-Event (decode-input kind
                                         (event-field events 0)
                                         (event-field events 1)
                                         (event-field events 2)
                                         (event-field events 3))))))

    ;; Frame events carry display time. Count thousandths of a presentation
    ;; slot so rates such as 30 Hz do not accumulate integer-millisecond drift.
    (record Frame-Pacer
      ((rate I64)
       (phase I64)
       (elapsed I64)))
    (define (frame-pacer (fps I64)) (→ Frame-Pacer)
      (unless (and (> fps 0) (<= fps 1000)) (panic "frame rate must be 1 to 1000"))
      (new Frame-Pacer (rate fps) (phase (min fps 500)) (elapsed -1)))
    (define (pace-frame! (p Frame-Pacer) (ms I32)) (→ (Option I32))
      (let* ((dt (max 0 (i32->i64 ms))) (rate (● p rate))
             (phase (+ (● p phase) (* dt rate))) (elapsed (+ (● p elapsed) dt)))
        (cond ((< (● p elapsed) 0) (set! (● p elapsed) 0) (Some 0))
              ((< phase 1000) (set! (● p phase) phase) (set! (● p elapsed) elapsed) (None))
              (else
               ;; One millisecond covers the host's timestamp rounding. After a
               ;; missed refresh longer than a slot, start a new period here.
               (set! (● p phase)
                     (if (> (* dt rate) (+ 1000 rate)) (min rate 500) (modulo phase 1000)))
               (set! (● p elapsed) 0)
               (Some (i64->i32 (min elapsed 2147483647)))))))

    ;; ---- Running a scene ----

    ;; A scene is a handler, in the style of winit's: a record of the
    ;; functions over its state and its drawing state, which a script hands
    ;; to `run-scene` as its last statement.

    (record (Scene-Handler S D)
      ((initialize (Fn I32 I32 I32 → S))
       (update (Fn S Input → S))
       (start (Fn → D ! IO))
       (draw (Fn S D → D ! IO Suspend))
       (hud (Fn S → (List Panel)))
       (image-url (Fn D I32 → String))
       (save (Fn S → Bytes))
       (restore (Fn Bytes → S ! Suspend))))

    ;; The page's state, from its save or `initialize` with a seed and the
    ;; canvas's size, then the scene's loop, which never returns, over the
    ;; page's document.

    (define (run-scene
             (dom O)
             (events E)
             (storage T)
             (scene (Scene-Handler S D)))
      (→ Unit) (! IO Suspend)
      (∀ (S D E T O)) (⊨ (Events E) (Page-Storage T) (Dom O))
      (run-page events storage (lambda ()
                                 ((● scene initialize)
                                  (random-seed events)
                                  (canvas-width events)
                                  (canvas-height events)))
                (● scene save)
                (● scene restore)
                (lambda (state save)
                  (scene-loop dom events scene
                              save
                              state
                              ((● scene start))
                              (new Hud (shown (Nil)) (hovered (None)))))))

    ;; Each event's state is drawn: a frame draws the scene and, at most ten
    ;; times a second, the HUD; an input shows its HUD. Saves share the
    ;; same queue, independently of display frames. A HUD listener that
    ;; fired gives its input; one the HUD has since dropped gives none.

    (define (scene-loop (dom O)
                        (events E)
                        (scene (Scene-Handler S D))
                        (save (Fn S → Unit ! IO Suspend))
                        (state S)
                        (drawing D)
                        (hud Hud))
      (→ Unit) (! IO Suspend)
      (∀ (S D E O)) (⊨ (Events E) (Dom O))
      (let loop ((state state) (drawing drawing) (hud hud) (since-hud 0))
        (match (next-event events)
          ((Frame-Event elapsed)
           (let* ((next ((● scene update) state (Elapsed elapsed)))
                  (drawn ((● scene draw) next drawing))
                  (show-hud? (>= (+ since-hud elapsed) 100))
                  (shown (if show-hud?
                             (show-hud dom scene next drawn hud)
                             (Pair next hud))))
             (report-ready events)
             (loop (● shown first)
                   drawn
                   (● shown second)
                   (if show-hud? 0 (+ since-hud elapsed)))))
          ((Input-Event input)
           (match (scene-input dom scene state drawing hud input)
             ((Pair state hud) (loop state drawing hud 0))))
          ((Hud-Event listener)
           (match (table-ref (ui:listener-table (● hud shown)) (repr listener))
             ((Some message)
              (let ((input (message no-event)))
                (match (scene-input dom scene state drawing (hovering hud listener input) input)
                  ((Pair state hud) (loop state drawing hud 0)))))
             ((None) (loop state drawing hud since-hud))))
          ((Hidden)
           (save state)
           (loop state drawing hud since-hud))
          ((Save-Requested)
           (save state)
           (loop state drawing hud since-hud))
          ((Files-Event _) (loop state drawing hud since-hud)))))

    (define (scene-input (dom O)
                         (scene (Scene-Handler S D))
                         (state S)
                         (drawing D)
                         (hud Hud)
                         (input Input))
      (→ (Pair S Hud)) (! IO)
      (∀ (S D O)) (⊨ (Dom O))
      (show-hud dom scene ((● scene update) state input) drawing hud))

    ;; ---- Showing the HUD ----

    ;; The HUD as the document holds it, and the listener of the button
    ;; under the pointer, the one that heard the pointer enter.
    (record Hud
      ((shown (List (ui:Shown Input)))
       (hovered (Option I32))))

    (define (hovering (hud Hud) (listener I32) (input Input)) (→ Hud)
      (match input
        ((Hover 0 _) (new Hud (shown (● hud shown)) (hovered (None))))
        ((Hover _ _) (new Hud (shown (● hud shown)) (hovered (Some listener))))
        (_ hud)))

    ;; The state's HUD shown, in place where it differs. A button removed
    ;; while the pointer is over it never hears the pointer leave, so the
    ;; state is told, and its HUD shown.

    (define (show-hud (dom O) (scene (Scene-Handler S D)) (state S) (drawing D) (hud Hud))
      (→ (Pair S Hud)) (! IO)
      (∀ (S D O)) (⊨ (Dom O))
      (let ((shown (ui:patch-children dom (document-root dom)
                                      (● hud shown)
                                      (hud-html ((● scene hud) state)
                                                (lambda (image)
                                                  ((● scene image-url) drawing image))))))
        (if (match (● hud hovered)
              ((Some listener) (not (table-contains? (ui:listener-table shown) (repr listener))))
              ((None) #f))
            (show-hud dom scene
                      ((● scene update) state (Hover 0 0))
                      drawing
                      (new Hud (shown shown) (hovered (None))))
            (Pair state (new Hud (shown shown) (hovered (● hud hovered)))))))

    ;; ---- Frame pacing ----

    ;; Measure intervals between camera frames submitted to the surface. Simulation
    ;; ticks and browser callbacks can both keep running while the picture stalls.

    (record (Game-Display C S)
      ((clock C)
       (storage S)
       (visible Bool)
       (divisor I32)
       (remaining I32)
       (elapsed I64)
       (entry String)
       (last I64)
       (report I64)
       (frames I64)
       (peaks (Array I64))
       (reading String)
       (graph String)))
    (define (game-display (clock C) (storage S))
      (→ (Game-Display C S)) (! IO)
      (∀ (C S))
      (⊨ (Clock C) (Page-Storage S))
      (let ((divisor (max 1 (read-setting storage "refresh-divisor" 1))))
        (new Game-Display (clock clock) (storage storage)
             (visible (= 1 (read-setting storage "frame-meter" 1)))
             (divisor divisor) (remaining 0) (elapsed 0) (entry (repr divisor))
             (last -1) (report 0) (frames 0) (peaks (make-array 32 0))
             (reading "— FPS") (graph ""))))

    ;; ---- Display refresh ----

    ;; Physics still receives each host tick. The camera receives all the time
    ;; since its last draw, including the callbacks that this divisor skipped.
    (define (interrupt-display! (d (Game-Display C S))) (→ Unit) (∀ (C S))
      (set! (● d last) -1) (set! (● d remaining) 0) (set! (● d elapsed) 0))
    (define (display-frame! (d (Game-Display C S)) (ms I32) (paused Bool) (redraw Bool))
      (→ (Option I32))
      (∀ (C S))
      (⊨ (Clock C))
      (let ((elapsed (min 2147483647 (+ (● d elapsed) (i32->i64 ms)))))
        (cond (paused (interrupt-display! d) (if redraw (Some ms) (None)))
              ((and (not redraw) (> (● d remaining) 0))
               (set! (● d remaining) (- (● d remaining) 1)) (set! (● d elapsed) elapsed) (None))
              (else (set! (● d remaining) (- (● d divisor) 1)) (set! (● d elapsed) 0)
                    (Some (i64->i32 elapsed))))))

    ;; ---- Pause settings ----

    (enum Display-Change (Show-Meter ((on Bool))) (Refresh-Divisor ((text String))))
    (define (positive-divisor (text String)) (→ (Option I32))
      (match (string->i64 text)
        ((Some n) (if (and (> n 0) (<= n 2147483647)) (Some (i64->i32 n)) (None)))
        (_ (None))))
    (define (change-display! (d (Game-Display C S)) (change Display-Change))
      (→ Unit) (! IO)
      (∀ (C S))
      (⊨ (Page-Storage S))
      (match change
        ((Show-Meter on)
         (set! (● d visible) on) (set! (● d last) -1)
         (write-setting (● d storage) "frame-meter" (if on 1 0)))
        ((Refresh-Divisor text)
         (set! (● d entry) text)
         (match (positive-divisor text)
           ((Some n) (set! (● d divisor) n) (set! (● d remaining) 0)
            (write-setting (● d storage) "refresh-divisor" n))
           (_ (unit))))))
    (define (setting (name String) (attrs (List (ui:Attribute M)))) (→ (ui:Html M)) (∀ (M))
      (ui:Element "label" (list (ui:Attr "class" "setting display-setting"))
                  (list (ui:Element "span" (Nil) (list (ui:Text name)))
                        (ui:Element "input" attrs (Nil)))))
    (define (display-settings (d (Game-Display C S)) (message (Fn Display-Change → M)) (resume M))
      (→ (List (ui:Html M)))
      (∀ (C S M))
      (let ((dismiss (ui:On "keydown" (Nil)
                            (Chords (list (new Chord (key "Escape") (modifiers 0))
                                          (new Chord (key "p") (modifiers 0))))
                            (lambda (_) resume)))
            (toggle (ui:On "change"
                           (list (Checked))
                           (Allow)
                           (lambda (e) (message (Show-Meter (● e checked))))))
            (divide (ui:On "input"
                           (list (Value))
                           (Allow)
                           (lambda (e) (message (Refresh-Divisor (● e value))))))
            (invalid (match (positive-divisor (● d entry)) ((Some _) "false") (_ "true"))))
        (list (setting "FPS and frame times"
                       (list (ui:Attr "class" "show-frame-meter") (ui:Attr "type" "checkbox")
                             (ui:Flag-Property "checked" (● d visible)) toggle dismiss))
              (setting "Refresh divisor (1 = full)"
                       (list (ui:Attr "class" "refresh-divisor") (ui:Attr "type" "text")
                             (ui:Attr "inputmode" "numeric") (ui:Attr "aria-invalid" invalid)
                             (ui:Attr "title"
                                      "Draw every Nth display refresh. Enter a positive whole number.")
                             (ui:String-Property "value" (● d entry)) divide dismiss)))))

    ;; ---- Frame times ----

    ;; Each four-pixel column keeps the worst interval in a quarter second.
    ;; The vertical scale stays fixed at 100 ms. The readout retains the full peak.
    (define (graph-column (i I64) (us I64)) (→ String)
      (let ((y (string-append (repr (- 100 (min 100 (quotient (+ us 500) 1000)))) "%")))
        (string-append (repr (* i 4)) "px " y "," (repr (* (+ i 1) 4)) "px " y)))
    (define (report! (m (Game-Display C S)) (now I64) (bucket I64)) (→ Unit) (∀ (C S))
      (let* ((peaks (● m peaks))
             (peak (array-fold (lambda (a b) (max a b)) 0 peaks))
             (duration (- now (● m report)))
             (fps (quotient (+ (* (● m frames) 1000000) (quotient duration 2)) duration))
             (columns
              (map (lambda (i) (graph-column i (array-ref peaks (modulo (+ (+ bucket 1) i) 32))))
                   (iota 32))))
        (set! (● m reading)
              (string-append (repr fps) " FPS · " (repr (quotient (+ peak 500) 1000)) " ms max"))
        (set! (● m graph)
              (string-append "clip-path:polygon(0 100%," (string-join columns ",") ",100% 100%)"))
        (set! (● m report) now) (set! (● m frames) 0)))
    (define (clear-buckets! (peaks (Array I64)) (bucket I64) (count I64)) (→ Unit)
      (let loop ((n count))
        (when (> n 0)
          (array-set! peaks (modulo (- (+ bucket 1) n) 32) 0) (loop (- n 1)))))
    (define (presented! (m (Game-Display C S))) (→ Unit) (! IO) (∀ (C S)) (⊨ (Clock C))
      (when (● m visible)
        (let* ((now (quotient (monotonic-nanoseconds (● m clock)) 1000)) (last (● m last))
               (bucket (quotient now 250000)) (slot (modulo bucket 32)) (peaks (● m peaks)))
          (set! (● m last) now)
          (if (< last 0)
              (begin (set! (● m report) now) (set! (● m frames) 0) (clear-buckets! peaks bucket 32))
              (let ((gap (- now last)))
                (clear-buckets! peaks bucket (min 32 (- bucket (quotient last 250000))))
                (array-set! peaks slot (max gap (array-ref peaks slot)))
                (set! (● m frames) (+ 1 (● m frames)))
                (when (>= (- now (● m report)) 250000) (report! m now bucket)))))))
    (define (meter-view (m (Game-Display C S))) (→ (ui:Html M)) (∀ (C S M))
      (ui:Element "aside"
                  (list (ui:Attr "class" "frame-meter")
                        (ui:Flag-Property "hidden" (not (● m visible)))
                        (ui:Attr "aria-label" "Frame pacing")
                        (ui:Attr "title"
                                 "Peak frame time in each quarter second over the last 8 seconds. The guide marks 16.7 ms."))
                  (list (ui:Text (● m reading))
                        (ui:Element "span"
                                    (list (ui:Attr "class" "frame-plot")
                                          (ui:Attr "aria-hidden" "true"))
                                    (list (ui:Element "i"
                                                      (list (ui:Attr "style" (● m graph)))
                                                      (Nil)))))))

    ))
