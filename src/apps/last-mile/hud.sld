;; Dispatch, meter and navigation are projections of the current shift.
(define-library (apps last-mile hud)
  (export Loading loading-screen show-download! show-preparation!
          Hud
          make-hud
          show!
          reset-route!
          Adjust-Display
          Menu
          Choose-Stand
          Menu-Action
          Pause
          Resume
          Save-Shift
          Load-Shift
          Recover
          Restart
          Set-Graphics
          Set-Sensitivity)
  (import
   (snail core base)
   (only (snail shell dom page) Page-Dom)
   (only (snail core io) Host-Clock)
   (only (snail shell page) Host-Storage)
   (only (snail shell app) Game-Display game-display meter-view Display-Change display-settings)
   (snail shell dom)
   (snail shell static-resource)
   (prefix (snail shell ui) ui:)
   (snail shell game)
   (apps last-mile game)
   (apps last-mile district)
   (apps last-mile gps))
  (begin
    (enum Menu-Action (Pause) (Resume) (Save-Shift) (Load-Shift) (Recover) (Restart)
          (Set-Graphics ((settings Graphics))) (Set-Sensitivity ((level I64))))
    (enum Hud-Action
      (Adjust-Display ((change Display-Change)))
      (Menu ((action Menu-Action)))
      (Choose-Stand ((index I64))))
    (record Hud
      ((view (ui:Root Page-Dom Hud-Action))
       (display (Game-Display Host-Clock Host-Storage))
       (map-image String)
       (stations (List (ui:Html Hud-Action)))
       (gps Gps)
       (chart-center I64)
       (chart String)
       (placement String)
       (revision I64)
       (ink String)
       (wide Bool)
       (paused Bool)
       (save-status String)))
    (define (label (tag String) (class String) (text String)) (→ (ui:Html M)) (∀ (M))
      (ui:Element tag (list (ui:Attr "class" class)) (list (ui:Text text))))
    (define (panel (tag String) (class String) (children (List (ui:Html M))))
      (→ (ui:Html M))
      (∀ (M))
      (ui:Element tag (list (ui:Attr "class" class)) children))

    ;; ---- Opening the city ----

    (define (mib (bytes I64)) (→ String)
      (let ((tenths (quotient (* bytes 10) 1048576)))
        (string-append (repr (quotient tenths 10)) "." (repr (remainder tenths 10)))))

    (define (cached-size (bytes I64)) (→ String)
      (cond ((< bytes 1024) (string-append (repr bytes) " B"))
            ((< bytes 104858) (string-append (repr (quotient bytes 1024)) " KiB"))
            (else (string-append (mib bytes) " MiB"))))

    (record Loading
      ((root (ui:Root Page-Dom Unit))
       (transfer String)))
    (define (show-download! (loading Loading) (s Static-Progress)) (→ Unit) (! IO)
      (let* ((net (● s downloaded)) (local (● s cached)) (total (● s total)) (done (+ net local))
             (title (cond ((and (> total 0) (= done total)) "Preparing the streets…")
                          ((> net 0) "Downloading San Francisco")
                          ((> local 0) "Opening cached city files")
                          (else "Checking city files…")))
             (detail (string-append (mib done) " / " (mib total) " MiB · "
                                    (repr (quotient (* done 100) (max 1 total))) "%"
                                    (if (> local 0)
                                        (string-append " · " (cached-size local) " cached")
                                        ""))))
        (set! (● loading transfer) detail)
        (ui:render! (● loading root)
                    (list (loading-view title detail done total "San Francisco city files")))))
    (define (loading-view (title String) (detail String) (done I64) (total I64) (name String))
      (→ (ui:Html Unit))
      (panel "section" "city-loading"
             (list (ui:Element "p"
                               (list (ui:Attr "class" "loading-title") (ui:Attr "role" "status"))
                               (list (ui:Text title)))
                   (ui:Element "progress"
                               (list (ui:Attr "class" "city-progress")
                                     (ui:Attr "aria-label" name)
                                     (ui:Attr "max" (repr (max 1 total)))
                                     (ui:Attr "value" (repr done)))
                               (Nil))
                   (label "p" "loading-bytes" detail))))
    (define (loading-screen (d Page-Dom)) (→ Loading) (! IO)
      (let ((loading (new Loading (root (ui:render-root d (document-root d))) (transfer ""))))
        (show-download! loading (new Static-Progress (downloaded 0) (cached 0) (total 0)))
        loading))
    (define (show-preparation! (loading Loading) (done I64) (total I64)) (→ Unit) (! IO)
      (ui:render! (● loading root)
                  (list (loading-view (string-append "Preparing the streets · "
                                                     (repr (quotient (* done 100) total))
                                                     "%")
                                      (● loading transfer) done total "City geometry"))))

    ;; ---- Pause menu ----

    (define (menu-button (class String)
                         (text String)
                         (action Menu-Action)
                         (attributes (List (ui:Attribute Hud-Action))))
      (→ (ui:Html Hud-Action))
      (ui:Element "button"
                  (append (list (ui:Attr "class" class)
                                (ui:On "click" (Nil) (Allow) (lambda (_) (Menu action))))
                          attributes)
                  (list (ui:Text text))))
    (define (menu-select (title String)
                         (id String)
                         (choices (List String))
                         (selected String)
                         (change (Fn String → Menu-Action)))
      (→ (List (ui:Html Hud-Action)))
      (list (ui:Element "label"
                        (list (ui:Attr "class" "setting-label") (ui:Attr "for" id))
                        (list (ui:Text title)))
            (ui:Element "select" (list (ui:Attr "class" "setting") (ui:Attr "id" id)
                                       (ui:On "change"
                                              (list (Value))
                                              (Allow)
                                              (lambda (event) (Menu (change (● event value))))))
                        (map (lambda (value)
                               (ui:Element "option"
                                           (list
                                            (ui:Flag-Property "selected" (= value selected)))
                                           (list (ui:Text value))))
                             choices))))
    (define (menu-card (s Shift) (display (Game-Display Host-Clock Host-Storage)) (status String))
      (→ (ui:Html Hud-Action))
      (let* ((g (● s graphics))
             (dialog (list (ui:Attr "class" "pause-card") (ui:Attr "role" "dialog")
                           (ui:Attr "aria-modal" "true") (ui:Attr "aria-labelledby" "pause-title")))
             (title (ui:Element "h2"
                                (list (ui:Attr "class" "pause-title") (ui:Attr "id" "pause-title"))
                                (list (ui:Text "Shift paused"))))
             (samples (menu-select "Raster samples (MSAA)"
                                   "msaa"
                                   (list "1" "4")
                                   (if (= (● g samples) 4) "4" "1")
                                   (lambda (v)
                                     (Set-Graphics
                                      (Graphics-samples-set g (if (= v "4") 4 1))))))
             (look (menu-select "Mouse sensitivity"
                                "mouse-sensitivity"
                                (list "Low" "Medium" "High")
                                (sensitivity-name (● s sensitivity))
                                (lambda (v)
                                  (Set-Sensitivity (cond ((= v "Low") 0)
                                                         ((= v "High") 2)
                                                         (else 1))))))
             (actions (list (menu-button "resume-game"
                                         "Resume driving"
                                         (Resume)
                                         (list (ui:Attr "id" "cab-resume")))
                            (panel "div" "save-actions"
                                   (list (menu-button "save-game" "Save game" (Save-Shift) (Nil))
                                         (menu-button "load-game" "Load game" (Load-Shift) (Nil))))
                            (ui:Element "p"
                                        (list (ui:Attr "class" "save-status")
                                              (ui:Attr "role" "status"))
                                        (list (ui:Text status)))
                            (menu-button "recover-cab" "Recover cab" (Recover) (Nil))
                            (menu-button "restart-game" "Restart game" (Restart) (Nil)))))
        (ui:Element "section"
                    dialog
                    (Cons title
                          (concatenate (list samples
                                             (display-settings display
                                                               (lambda (a) (Adjust-Display a))
                                                               (Menu (Resume)))
                                             look
                                             actions))))))
    (define (pause-menu (s Shift)
                        (paused Bool)
                        (display (Game-Display Host-Clock Host-Storage))
                        (status String))
      (→ (List (ui:Html Hud-Action)))
      (list (menu-button "pause-toggle" "Pause" (Pause) (list (ui:Flag-Property "hidden" paused)))
            (ui:Element "div"
                        (list (ui:Attr "class" "pause-scrim")
                              (ui:Flag-Property "hidden" (not paused)))
                        (list (menu-card s display status)))))

    ;; ---- Instruments ----

    (define (stand-marker (a Atlas) (i I64)) (→ (ui:Html Hud-Action))
      (let ((s (stand (pickup-index i))))
        (ui:Element "button"
                    (list (ui:Keyed (repr i))
                          (ui:Attr "class" "stand-dot")
                          (ui:Attr "style" (map-pin a (● s stop)))
                          (ui:Attr "title" (● s name)) (ui:Attr "aria-label" (● s name))
                          (ui:On "click" (Nil) (Allow) (lambda (_) (Choose-Stand i)))) (Nil))))
    (define (make-hud (d Page-Dom)
                      (clock Host-Clock)
                      (storage Host-Storage)
                      (a Atlas)
                      (map-image String))
      (→ Hud) (! IO)
      (new Hud
        (view (ui:render-root d (document-root d)))
        (display (game-display clock storage))
        (map-image map-image)
        (stations (map (lambda (i) (stand-marker a i)) (iota 16)))
        (gps (new-gps))
        (chart-center -1)
        (chart "")
        (placement "")
        (revision -1)
        (ink "")
        (wide #f)
        (paused #f) (save-status "")))
    (define (two (n I64)) (→ String) (if (< n 10) (string-append "0" (repr n)) (repr n)))
    (define (money (n I64))
      (→ String)
      (string-append "$" (repr (quotient n 100)) "." (two (modulo n 100))))
    (define (clock-text (n I64)) (→ String)
      (let ((h (quotient n 60)))
        (string-append (repr (+ 1 (modulo (+ h 11) 12)))
                       ":"
                       (two (modulo n 60))
                       (if (< h 12) " AM" " PM"))))
    (define (brief (w Game)) (→ (List String))
      (let ((who (rider-name (● w dispatch))))
        (match (● w fare)
          ((Waiting) (list "HAIL · PICKUP" (string-append "Pick up " who) (match (● w passenger)
                                                                            ((At-Door _)
                                                                             "Hold the brake and leave the passenger door clear.")
                                                                            ((Entering _ _)
                                                                             "Passenger boarding. Hold the brake.")
                                                                            (_ (string-append
                                                                                (● (current-pickup
                                                                                    w)
                                                                                   name)
                                                                                "  ·  Stop at the gold marker.")))))
          ((Hired) (list "METER RUNNING" (● (current-drop w) name)
                         (match (● w passenger)
                           ((Leaving _) "Hold the brake while your passenger steps out.")
                           (_ (string-append who
                                             "  ·  Drop off on "
                                             (● (current-drop w) street)
                                             ".")))))
          ((Paid _ cash)
           (list "FARE COMPLETE"
                 (string-append (money cash) " paid")
                 (string-append who " has arrived."))))))
    (define (dispatch-card (w Game) (paused Bool)) (→ (ui:Html Hud-Action))
      (let ((lines (brief w)))
        (panel "section" "dispatch"
               (list (label "div" "stage" (if paused "SHIFT PAUSED" (list-ref lines 0)))
                     (label "h2" "" (list-ref lines 1))
                     (label "p" "message" (list-ref lines 2))))))
    (define (dashboard (w Game) (resolution String)) (→ (ui:Html Hud-Action))
      (let* ((v (distance (● (carrier w) velocity) (xz 0.0 0.0)))
             (mode (if (aboard? (● w driver))
                       (string-append (repr (f64->i64 (round (* 2.23694 v)))) " MPH")
                       "ON FOOT"))
             (meter (match (● w fare) ((Waiting) 0) ((Hired) (fare-cents w)) ((Paid _ c) c)))
             (total (string-append (repr (● w rides))
                                   (if (= (● w rides) 1) " fare" " fares")
                                   "  ·  "
                                   (money (● w bank))
                                   " this shift")))
        (panel "aside" "dash" (list (label "span" "eyebrow" "TAXIMETER") (label "div" "mode" mode)
                                    (label "strong" "meter" (money meter))
                                    (label "div" "total" total)
                                    (label "div" "quality" resolution)))))
    (define (mast (g Area) (w Game)) (→ (ui:Html Hud-Action))
      (panel "header"
             "mast"
             (list (label "span" "eyebrow" "SAN FRANCISCO") (label "h1" "" "Last Mile Taxi")
                   (label "time" "time" (clock-text (clock-minute w)))
                   (label "div" "near" (nearest-sign g (● (carrier w) position))))))

    ;; ---- Navigation ----

    ;; The loaded cab can be on another road at the same tick with the same fare.
    (define (reset-route! (h Hud)) (→ Unit)
      (set! (● h gps) (new-gps))
      (set! (● h revision) -1))
    (define (update-chart! (h Hud) (g Area) (roads Roads) (w Game) (wide Bool)) (→ Unit)
      (let ((gps (● h gps)) (moved (not (= (● h chart-center) (● g center)))))
        (navigate! gps roads (● (carrier w) position) (objective w) (● w tick))
        (when moved
          (set! (● h chart) (chart-source g))
          (set! (● h placement) (chart-placement g))
          (set! (● h chart-center) (● g center)))
        (when (or moved
                  (not (= (● h revision) (● gps revision)))
                  (if wide (not (● h wide)) (● h wide)))
          (set! (● h ink) (route-ink g roads gps wide))
          (set! (● h revision) (● gps revision))
          (set! (● h wide) wide))))
    (define (styled (tag String)
                    (class String)
                    (style String)
                    (children (List (ui:Html Hud-Action))))
      (→ (ui:Html Hud-Action))
      (ui:Element tag (list (ui:Attr "class" class) (ui:Attr "style" style)) children))
    (define (map-layers (h Hud) (a Atlas) (w Game) (wide Bool) (choice I64))
      (→ (ui:Html Hud-Action))
      (let* ((p (● (carrier w) position)) (target (objective w))
             (goal
              (match (● target kind) ((Off-Duty) "display:none") (_ (map-pin a (● target point)))))
             (selected (if (and wide (match (● w fare) ((Waiting) #t) (_ #f)))
                           (map-pin a (● (stand (pickup-index choice)) stop))
                           "display:none")))
        (styled "div" "map-sheet" (map-window a p wide)
                (list (ui:Element "img"
                                  (list (ui:Attr "class" "geography")
                                        (ui:Attr "src" (● h map-image))
                                        (ui:Attr "alt" "San Francisco street map"))
                                  (Nil))
                      (ui:Element "img"
                                  (list (ui:Attr "class" "local-chart")
                                        (ui:Attr "src" (● h chart))
                                        (ui:Attr "style" (● h placement)))
                                  (Nil))
                      (panel "div" "stations" (● h stations))
                      (styled "i" "selected-stand" selected (Nil))
                      (styled "div" "route" (● h ink) (Nil))
                      (styled "i"
                              "you"
                              (string-append (map-pin a p)
                                             ";--heading:"
                                             (repr (● (carrier w) heading))
                                             "rad")
                              (Nil))
                      (styled "i" "goal" goal (Nil))))))
    (define (picker-hint (w Game) (wide Bool) (choice I64)) (→ String)
      (if wide (match (● w fare)
                 ((Waiting)
                  (string-append "[ / ] or click  "
                                 (● (stand (pickup-index choice)) name)
                                 "   ·   Enter to start here"))
                 (_ "Finish this fare to change cab stands.")) ""))
    (define (radar (h Hud) (g Area) (roads Roads) (w Game) (wide Bool) (choice I64))
      (→ (ui:Html Hud-Action))
      (let* ((a (● g atlas)) (p (● (carrier w) position)) (gps (● h gps))
             (aspect
              (if wide (string-append "aspect-ratio:" (repr (● a cols)) "/" (repr (● a rows))) "")))
        (panel "aside" (if wide "radar wide" "radar")
               (list (styled "div" "map" aspect (list (map-layers h a w wide choice)))
                     (label "span"
                            "range"
                            (string-append (repr (f64->i64 (round (gps-distance gps roads p))))
                                           " m"))
                     (label "div" "turn" (guidance gps roads p))
                     (label "div" "picker" (picker-hint w wide choice))))))
    (define (show! (d Page-Dom)
                   (h Hud)
                   (g Area)
                   (roads Roads)
                   (s Shift)
                   (paused Bool)
                   (wide Bool)
                   (choice I64)
                   (resolution String))
      (→ Unit) (! IO)
      (let ((w (● s game)))
        (update-chart! h g roads w wide)
        (ui:render! (● h view)
                    (Cons (ui:Element "div"
                                      (list (ui:Attr "class" "instruments")
                                            (ui:Attr "id" "cab-instruments")
                                            (ui:Attr "tabindex" "-1")
                                            (ui:Flag-Property "inert" paused))
                                      (list (meter-view (● h display)) (mast g w)
                                            (dispatch-card w paused)
                                            (dashboard w resolution)
                                            (radar h g roads w wide choice)))
                          (pause-menu s paused (● h display) (● h save-status))))
        (when (if paused (not (● h paused)) (● h paused))
          (unless paused (set! (● h save-status) ""))
          (set! (● h paused) paused)
          (match (element-by-id d (if paused "cab-resume" "cab-instruments"))
            ((Some node) (focus-node d node)) (_ (unit))))))))
