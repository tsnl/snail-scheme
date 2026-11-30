(define-library (apps iygtw hud)
  (export Hud
          make-hud
          show!
          loading-screen
          Ride-Key
          Save-Ride
          Load-Ride
          Set-Samples
          Adjust-Display
          Focus-Control
          focus-control!
          start-sound!
          bell!
          coast!)
  (import
   (snail core base)
   (only (snail core io) Host-Clock)
   (only (snail shell page) Host-Storage)
   (only (snail shell app) Game-Display game-display meter-view Display-Change display-settings)
   (snail shell dom)
   (prefix (snail shell ui) ui:)
   (snail shell static-resource)
   (snail shell base64)
   (except (snail shell game) Rider)
   (apps iygtw ride)
   (apps iygtw rider)
   (apps iygtw render))
  (begin
    (define (mib (bytes I64)) (→ String)
      (let ((n (quotient (* bytes 10) 1048576)))
        (string-append (repr (quotient n 10)) "." (repr (remainder n 10)))))
    (define (download-view (s Static-Progress)) (→ (ui:Html Unit))
      (let* ((done (+ (● s downloaded) (● s cached))) (total (● s total))
             (detail (string-append (mib done) " / " (mib total) " MiB"
                                    (if (> (● s cached) 0)
                                        (string-append " · " (mib (● s cached)) " cached")
                                        "")
                                    (if (and (> total 0) (= done total))
                                        " · Preparing the valley"
                                        "")))
             (bar (list (ui:Attr "class" "download-bar") (ui:Attr "aria-label" "Village download")
                        (ui:Attr "max" (repr (max 1 total))) (ui:Attr "value" (repr done)))))
        (ui:Element "div" (list (ui:Attr "class" "download"))
                    (list (ui:Element "progress" bar (Nil))
                          (ui:Element "span"
                                      (list (ui:Attr "class" "download-size"))
                                      (list (ui:Text detail)))))))
    (define (loading-screen (d Dom)) (→ (Fn Static-Progress → Unit))
      (let ((root (ui:render-root d ((● d document-root)))))
        (define (progress (state Static-Progress))
          (→ Unit)
          (ui:render! root (list (download-view state))))
        (progress (new Static-Progress (downloaded 0) (cached 0) (total 0))) progress))

    (enum Hud-Action
      (Adjust-Display ((change Display-Change)))
      (Ride-Key ((key I32)))
      (Save-Ride)
      (Load-Ride)
      (Set-Samples ((samples I32)))
      (Focus-Control ((id String))))
    (record Hud
      ((view (ui:Root Hud-Action))
       (display (Game-Display Host-Clock Host-Storage))
       (paused Bool)
       (save-status String)
       (hub-url String)
       (bell-url String)
       (hub (Option Node))
       (bell (Option Node))))
    (define (make-hud (d Dom) (clock Host-Clock) (storage Host-Storage) (hub Bytes) (bell Bytes))
      (→ Hud)
      (new Hud
        (view (ui:render-root d ((● d document-root))))
        (display (game-display clock storage))
        (paused #f) (save-status "")
        (hub-url (data-url "audio/wav" hub)) (bell-url (data-url "audio/wav" bell))
        (hub (None)) (bell (None))))

    ;; ---- Pause menu ----

    (define (focus-control! (d Dom) (id String)) (→ Unit)
      (match ((● d element-by-id) id) ((Some node) ((● d focus-node) node)) (_ (unit))))
    (define (chord (key String) (mods I32)) (→ Chord) (new Chord (key key) (modifiers mods)))
    (define (sample-picker (samples I32)) (→ (ui:Html Hud-Action))
      (let* ((keys (Chords (list (chord "Tab" shift-key) (chord "p" 0) (chord "Escape" 0))))
             (keydown (ui:On "keydown" (list (Key)) keys (lambda (e)
                                                           (if (= (● e key) "Tab")
                                                               (Focus-Control "ride-reset")
                                                               (Ride-Key 112)))))
             (change (ui:On "change" (list (Value)) (Allow)
                            (lambda (e) (Set-Samples (if (= (● e value) "4") 4 1)))))
             (options (map (lambda (n)
                             (ui:Element "option" (list (ui:Flag-Property "selected" (= n samples)))
                                         (list (ui:Text (repr n))))) (list 1 4)))
             (field (list (ui:Attr "class" "msaa") (ui:Attr "id" "ride-samples") change keydown)))
        (ui:Element "label" (list (ui:Attr "class" "setting"))
                    (list (ui:Element "span" (Nil) (list (ui:Text "Raster samples (MSAA)")))
                          (ui:Element "select" field options)))))
    (define (pause-actions) (→ (ui:Html Hud-Action))
      (let ((wrap (ui:On "keydown" (list (Key)) (Chords (list (chord "Tab" 0)))
                         (lambda (_) (Focus-Control "ride-samples")))))
        (ui:Element "div" (list (ui:Attr "class" "pause-actions"))
                    (list (button "resume"
                                  (Ride-Key 112)
                                  "Resume ride"
                                  (list (ui:Attr "id" "ride-resume")))
                          (button "save-game" (Save-Ride) "Save game" (Nil))
                          (button "load-game" (Load-Ride) "Load game" (Nil))
                          (button "reset"
                                  (Ride-Key 114)
                                  "Reset to Lantern Row"
                                  (list (ui:Attr "id" "ride-reset") wrap))))))
    (define (pause-panel (samples I32)
                         (paused Bool)
                         (display (Game-Display Host-Clock Host-Storage))
                         (status String))
      (→ (ui:Html Hud-Action))
      (let* ((dialog (list (ui:Attr "class" "pause-screen")
                           (ui:Attr "role" "dialog")
                           (ui:Attr "aria-modal" "true")
                           (ui:Attr "aria-label" "Ride paused")
                           (ui:Flag-Property "hidden" (not paused))))
             (title (ui:Element "h2" (Nil) (list (ui:Text "Ride paused"))))
             (legend (ui:Element "legend" (Nil) (list (ui:Text "Rendering"))))
             (settings (ui:Element "fieldset"
                                   (Nil)
                                   (append (list legend (sample-picker samples))
                                           (display-settings display
                                                             (lambda (a) (Adjust-Display a))
                                                             (Ride-Key 112)))))
             (panel (ui:Element "div"
                                (list (ui:Attr "class" "pause-panel"))
                                (list title settings (pause-actions)
                                      (ui:Element "p"
                                                  (list (ui:Attr "class" "save-status")
                                                        (ui:Attr "role" "status"))
                                                  (list (ui:Text status)))))))
        (ui:Element "section" dialog (list panel))))


    ;; ---- Live dashboard ----

    (define (surface-reading (v Valley) (s Ride) (speed F64)) (→ String)
      (match (● s travel)
        ((Getting-Off _ _) "Getting off")
        ((Getting-On _ _) "Getting on")
        ((Slowing) "Braking to get off")
        ((On-Foot _) (cond
                      ((> speed 2.7) "Running")
                      ((> speed 0.15) "Walking")
                      (else "On foot")))
        (_ (cond ((can-remount? (● s rider)) "E · Get back on")
                 ((fallen? (● s rider)) "Taking a tumble")
                 ((< (signed-speed (● s bike)) -0.06) "Walking bike back")
                 (else (surface-name (surface-at v (● (player-body s) position))))))))
    (define (bicycle-action (v Valley) (s Ride)) (→ String)
      (match (● s travel)
        ((Astride) (cond ((can-remount? (● s rider)) "Get back on · F")
                         ((fallen? (● s rider)) "") (else "Get off · F")))
        ((Slowing) "Cancel stop · F")
        ((On-Foot w) (if (nearby-bicycle? v s w) "Ride · F" ""))
        (_ "")))
    (define (waymark (v Valley) (s Ride)) (→ (ui:Html Hud-Action))
      (let* ((speed (pace (player-body s))) (name (place-at v (● (player-body s) position)))
             (title (ui:Element "h1" (list (ui:Attr "class" "place")) (list (ui:Text name))))
             (surface (ui:Element "span"
                                  (list (ui:Attr "class" "surface"))
                                  (list (ui:Text (surface-reading v s speed)))))
             (attributes (list (ui:Attr "class" "speed")
                               (ui:Attr "data-metres" (repr (f64->i64 (● s metres))))))
             (kph (string-append (repr (f64->i64 (round (* speed 3.6)))) " km/h"))
             (pace-display (ui:Element "span" attributes (list (ui:Text kph))))
             (readings
              (ui:Element "div" (list (ui:Attr "class" "readings")) (list surface pace-display))))
        (ui:Element "section" (list (ui:Attr "class" "waymark")) (list title readings))))
    (define (button (class String)
                    (action Hud-Action)
                    (label String)
                    (attributes (List (ui:Attribute Hud-Action))))
      (→ (ui:Html Hud-Action))
      (ui:Element "button" (append (list (ui:Attr "class" class)
                                         (ui:On "click" (Nil) (Allow) (lambda (_) action)))
                                   attributes)
                  (list (ui:Text label))))
    (define (ride-buttons (v Valley) (s Ride) (paused Bool)) (→ (ui:Html Hud-Action))
      (let ((action (bicycle-action v s)))
        (ui:Element "nav" (list (ui:Attr "class" "options") (ui:Attr "aria-label" "Ride settings"))
                    (list (button "bicycle"
                                  (Ride-Key 102)
                                  action
                                  (list (ui:Flag-Property "hidden" (= action ""))))
                          (button "light"
                                  (Ride-Key 108)
                                  (light-name (● s light))
                                  (list (ui:Attr "title" "Change time of day (L)")))
                          (button "pause" (Ride-Key 112) (if paused "Resume" "Pause")
                                  (list (ui:Attr "id" "ride-pause")
                                        (ui:Attr "aria-haspopup" "dialog")))))))
    (define (show! (d Dom) (h Hud) (v Valley) (s Ride) (paused Bool)) (→ Unit)
      (ui:render! (● h view)
                  (list (waymark v s)
                        (ride-buttons v s paused)
                        (pause-panel (● s samples) paused (● h display) (● h save-status))
                        (meter-view (● h display))))
      (when (if paused (not (● h paused)) (● h paused))
        (unless paused (set! (● h save-status) ""))
        (set! (● h paused) paused)
        (focus-control! d (if paused "ride-resume" "ride-pause"))))
    ;; Use standard audio elements. A rider's first input starts the freewheel;
    ;; its playback rate follows wheel speed and the ratchet is silent under load.
    (define (sound (d Dom) (url String) (looping Bool) (volume F64)) (→ Node)
      (let ((n ((● d create-element) "audio")))
        ((● d set-string-property) n "src" url) ((● d set-flag-property) n "loop" looping)
        ((● d set-number-property) n "volume" volume) ((● d set-flag-property) n "autoplay" #t)
        ((● d insert-node) ((● d document-root)) n (None)) n))
    (define (start-sound! (d Dom) (h Hud)) (→ Unit)
      (match (● h hub) ((None) (set! (● h hub) (Some (sound d (● h hub-url) #t 0.0)))) (_ (unit))))
    (define (bell! (d Dom) (h Hud)) (→ Unit)
      (match (● h bell) ((Some n) ((● d remove-node) n)) (_ (unit)))
      (set! (● h bell) (Some (sound d (● h bell-url) #f 0.32))))
    (define (coast! (d Dom) (h Hud) (speed F64) (free Bool)) (→ Unit)
      (match (● h hub)
        ((Some n) ((● d set-number-property) n "playbackRate" (max 0.4 (min 2.6 (/ speed 4.0))))
         ((● d set-number-property) n "volume" (if free (min 0.22 (* speed 0.04)) 0.0)))
        (_ (unit))))))
