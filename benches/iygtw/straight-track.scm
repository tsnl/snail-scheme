(import
 (snail core base)
 (snail core io)
 (snail shell math)
 (snail shell resource)
 (only (snail shell little-endian) uint-le)
 (only (snail shell tensor) Float)
 (only (snail shell tensor eval) bytes->values)
 (snail shell game rigid-body)
 (snail shell game stride)
 (apps iygtw walking body)
 (only (apps iygtw walking network) Tilt-History tilt-history tilt-rates! dense-tanh
       Steering steering joystick-population joystick-weights)
 (apps iygtw walking control)
 (apps iygtw walking corpus)
 (apps iygtw walking pose))

;; ---- World-space tracking on level ground ----

(define warmup (→ I64) 60)
(define frame-count (→ I64) 150)
(define contact-bytes (→ I64) (+ 2 (* 2 frame-count)))
(record Tracks
  ((local Corpus)
   (world Corpus)
   (labels Bytes)
   (archived Bool)))
(record Errors
  ((peak F64)
   (later F64)
   (joint F64)
   (tick I64)
   (marker I64)
   (physical F64)
   (root F64)
   (relative F64)
   (squares F64)))

(define (observed (i I64)) (→ V3)
  (v3 (stride-state i) (stride-state (+ i 1)) (stride-state (+ i 2))))
(define (horizontal (v V3)) (→ V3) (v3 (● v x) 0.0 (● v z)))
(define (seconds (tick I64)) (→ F64) (/ (i64->f64 tick) 30.0))
(define (marker (c Cycle) (phase F64) (j I64)) (→ V3)
  (let ((k (* 3 j)))
    (v3 (at-phase c phase k) (at-phase c phase (+ k 1)) (at-phase c phase (+ k 2)))))
(define (magnitude (v V3)) (→ F64) (sqrt (squared v)))

(define (requested-joint (j I64)) (→ I64)
  (case j ((17) 0) ((18) 5) ((19) 9) (else j)))
(define (physical-point (j I64) (lift V3)) (→ V3)
  (case j ((17) (observed 0)) ((18) (v+ (observed 11) lift)) (else (v+ (observed 14) lift))))
(define (compared-points (c Cycle) (phase F64) (archived Bool)) (→ (Array V3))
  (let* ((v (magnitude (horizontal (observed 3))))
         (activity (min 1.0 (+ 0.24 (* 1.2 v))))
         (visible (if archived (body-markers-v1 c phase activity) (body-markers c phase activity)))
         (lift (v3 0.0 (ankle-height (● c body)) 0.0)))
    (array-generate 20 (lambda (j) (if (< j 17) (array-ref visible j) (physical-point j lift))))))

;; Only the visible skeleton contributes to the 17-joint RMS. Both physical
;; ankle proxies and the physical pelvis are also eligible to set the maximum.
(define (observe! (e Errors) (j I64) (tick I64) (delta V3) (visible-root V3)) (→ Unit)
  (let ((d (magnitude delta)))
    (when (>= tick 15) (set! (● e later) (max (● e later) d)))
    (when (> d (● e peak)) (set! (● e peak) d) (set! (● e marker) j) (set! (● e tick) tick))
    (cond ((< j 17)
           (set! (● e squares) (+ (● e squares) (squared delta)))
           (set! (● e relative) (max (● e relative) (magnitude (v- delta visible-root))))
           (set! (● e joint) (max (● e joint) d)))
          ((= j 17) (set! (● e root) (max (● e root) d)))
          (else (set! (● e physical) (max (● e physical) d))))))
(define (coordinates (v V3)) (→ (List String))
  (map f64->string (list (● v x) (● v y) (● v z))))
(define (draw-point (out Output-Port) (tick I64) (j I64) (wanted V3) (actual V3) (contacts String))
  (→ Unit)
  (write-line out (string-append (string-join (append (list (show tick) (show j))
                                                      (append (coordinates wanted)
                                                              (coordinates actual)))
                                              "\t")
                                 contacts)))

(define (measure! (out Output-Port) (e Errors) (clip Cycle) (pose F64) (target Cycle)
                  (at F64) (origin V3) (frame I64) (trace Bool) (contacts String) (archived Bool))
  (→ Unit)
  (let* ((points (compared-points clip pose archived))
         (wanted (array-generate 17 (lambda (j) (v+ origin (marker target at j)))))
         (root (v- (array-ref points 0) (array-ref wanted 0))))
    (for-each (lambda (j)
                (let ((want (array-ref wanted (requested-joint j)))
                      (actual (array-ref points j)))
                  (observe! e j frame (v- actual want) root)
                  (when trace (draw-point out frame j want actual contacts))))
              (iota 20))))

;; ---- Straight-line reference controller ----

;; Each contact label locks the sole to the ground through Rapier's existing
;; support model. After liftoff ease into the moving reference ankle over
;; three reference samples; only the swing limb follows a kinematic target.
(enum Controller (Joystick) (Recorded-Contacts) (Keep-Support) (Residual ((weights (Array F64))))
      (Playable ((weights (Array F64)))))
(define (controller (name String)) (→ Controller)
  (cond ((string=? name "joystick") (Joystick)) ((string=? name "reference") (Recorded-Contacts))
        ((string=? name "keep-support") (Keep-Support))
        (else (panic "unknown walking controller"))))

(define weights-per-network (→ I64) 122)
(define (residuals (data Bytes) (batch Bool)) (→ (List Controller))
  (let* ((weights (bytes->values data (Float))) (n (array-length weights)))
    (unless (and (= (modulo (array-length data) 4) 0) (> n 0) (= (modulo n weights-per-network) 0)
                 (or batch (= n weights-per-network)))
      (panic "expected 122 weights per residual network"))
    (map (lambda (i) (Residual (array-generate weights-per-network
                                               (lambda (j)
                                                 (array-ref weights
                                                            (+ (* i weights-per-network) j))))))
         (iota (quotient n weights-per-network)))))

;; ---- One action per 30 Hz tick ----

(define (bounded (v F64)) (→ F64) (max -2.0 (min 2.0 v)))
;; The last two control ticks estimate the horizontal tilt rates. The foot
;; separation and contact flags come from the current reference frame.
(define (observations! (h Tilt-History) (c Cycle) (p F64) (labels Bytes) (off I64)
                       (speed F64) (x F64) (z F64))
  (→ (Array F64))
  (let* ((ux (stride-state 6)) (uz (stride-state 8)) (rates (tilt-rates! h))
         (inputs (list (* 1.5 (stride-state 3)) (* 1.5 (- (stride-state 5) speed))
                       (* 3.0 ux) (* 3.0 uz)
                       (● rates x) (● rates z)
                       (* 2.0 (- (stride-state 0) x)) (* 2.0 (- (stride-state 2) z))
                       (* 2.0 (- (at-phase c p 29) (at-phase c p 17)))
                       (* 4.0 (- (stride-state 1) (at-phase c p 1)))
                       (if (= (uint-le labels off 1) 0) 1.0 -1.0)
                       (if (= (uint-le labels (+ off 1) 1) 0) 1.0 -1.0))))
    (list->array (map bounded inputs))))
(define (landing-offset (w (Array F64)) (input (Array F64))) (→ V3)
  (let ((a (dense-tanh w 104 (dense-tanh w 0 input 8) 2)))
    (v3 (* 0.24 (array-ref a 0)) 0.0 (* 0.24 (array-ref a 1)))))

;; A walking clip can have a run of frames with neither contact labelled.
;; Carry the current support through that gap until the next recorded contact.
(define (support-side (c Cycle) (p F64) (right I64) (left I64)) (→ I64)
  (cond ((> (stride-state 17) (stride-state 18)) 0) ((> (stride-state 18) (stride-state 17)) 1)
        ((< right left) 0)
        ((< left right) 1)
        ((<= (at-phase c p 16) (at-phase c p 28)) 0)
        (else 1)))
(define (reference-foot! (c Cycle) (p F64) (side I64) (air I64) (delta V3)) (→ Unit)
  (let ((k (* 3 (+ 5 (* 4 side))))
        (x (+ (stride-state 0) (/ (stride-state 3) 30.0)))
        (z (+ (stride-state 2) (/ (stride-state 5) 30.0))))
    (place-foot! side (if (= air 0) -1.0 (min 1.0 (/ (i64->f64 air) 3.0)))
                 (+ (+ x (at-phase c p k)) (● delta x)) (+ (+ z (at-phase c p (+ k 2))) (● delta z))
                 (max 0.0 (- (at-phase c p (+ k 1)) (ankle-height (● c body)))))))
(define (reference-feet! (c Cycle) (p F64) (labels Bytes) (offset I64) (retain Bool) (delta V3))
  (→ Unit)
  (let* ((right (uint-le labels offset 1)) (left (uint-le labels (+ offset 1) 1))
         (keep (if (and retain (> right 0) (> left 0)) (support-side c p right left) -1)))
    (reference-foot! c p 0 (if (= keep 0) 0 right) delta)
    (reference-foot! c p 1 (if (= keep 1) 0 left) delta)))
(define (reference-step! (w (Array F64)) (c Cycle) (p F64) (labels Bytes) (offset I64)
                         (mode Controller) (history Tilt-History) (velocity F64) (x F64) (z F64))
  (→ Unit)
  (define (gain (i I64)) (→ F64) (array-ref w i))
  (let* ((kp (* 0.25 (* (gain 0) (gain 0))))
         (ax (+ (negate (* (gain 0) (stride-state 3))) (* kp (- x (stride-state 0)))))
         (az (+ (* (gain 0) (- velocity (stride-state 5))) (* kp (- z (stride-state 2)))))
         (ay (- (* (gain 1) (- (at-phase c p 1) (stride-state 1))) (* (gain 2) (stride-state 4)))))
    (let ((delta (match mode
                   ((Residual net)
                    (landing-offset net (observations! history c p labels offset velocity x z)))
                   (_ (v3 0.0 0.0 0.0)))))
      (reference-feet! c p labels offset (match mode ((Recorded-Contacts) #f) (_ #t)) delta))
    (support-step! ax ay az (+ (* (gain 9) ax) (* (gain 11) (at-phase c p 3)))
                   (+ (* (gain 9) az) (* (gain 11) (at-phase c p 5))) 0.0 (gain 7) (gain 8))))

;; ---- Warm start, then one pass through the complete source ----

(define (reset-at-source! (c Cycle) (labels Bytes)) (→ F64)
  (let ((p (/ (i64->f64 (uint-le labels (* contact-bytes (● c take)) 2)) 65536.0)))
    (start! 6 0.75 c p)
    p))
(define (warm! (c Cycle) (base (Array F64)) (p F64) (actor (Option Steering))) (→ (Pair I64 F64))
  (let loop ((tick 0) (phase p))
    (if (or (= tick warmup) (not (upright?))) (new Pair (first tick) (second phase))
        (loop (+ tick 1) (steer! actor base c phase 0.0 (● c speed))))))

(define (result (out Output-Port)
                (c Cycle)
                (e Errors)
                (warm I64)
                (frames I64)
                (contacts (Option I64)))
  (→ Unit)
  (write-line out (string-join
                   (append (list (show (● c take)) (show warm) (show frames) (if (upright?) "0" "1")
                                 (f64->string (● e joint)) (show (● e tick)) (show (● e marker))
                                 (f64->string (● e physical)) (f64->string (● e root))
                                 (f64->string (● e relative)) (f64->string (● e later))
                                 (f64->string (if (= frames 0) 0.0
                                                  (sqrt
                                                   (/ (● e squares) (i64->f64 (* 17 frames)))))))
                           (match contacts ((Some n) (list (show n))) (_ (list))))
                   "\t")))

(define (fresh-errors) (→ Errors)
  (new Errors (peak 0.0) (later 0.0) (joint 0.0) (tick 0) (marker 0)
       (physical 0.0) (root 0.0) (relative 0.0) (squares 0.0)))

(define (walk (out Output-Port)
              (c Cycle)
              (tracks Tracks)
              (slot I64)
              (base (Array F64))
              (w (Array F64))
              (mode Controller) (trace Bool))
  (→ Unit)
  (let* ((guided (match mode ((Joystick) #f) (_ #t)))
         (labels (● tracks labels))
         (start (warm! c base (reset-at-source! c labels) (None))) (history (tilt-history))
         (origin (horizontal (observed 0)))
         (contact (+ (* contact-bytes (● c take)) 2))
         (e (fresh-errors)))
    (let loop ((frame 0) (phase (● start second)))
      (if (or (= frame frame-count) (not (upright?)))
          (unless trace (result out c e (● start first) frame (None)))
          (let* ((index (+ (* 5 slot) (quotient frame 32)))
                 (at (/ (i64->f64 (modulo frame 32)) 32.0))
                 (local (array-ref (● tracks local cycles) index))
                 (world (array-ref (● tracks world cycles) index))
                 (speed (● local speed)))
            (unless (and (= (● c take) (● local take)) (= (● c take) (● world take)))
              (panic "stride and full-clip tracks must share a recording"))
            (let ((q (cond ((= frame 0) phase)
                           (guided (reference-step! w
                                                    local
                                                    at
                                                    labels
                                                    (+ contact (* 2 frame))
                                                    mode history
                                                    speed
                                                    (● origin x)
                                                    (+ (● origin z)
                                                       (* speed (seconds (- frame 1)))))
                                   at)
                           (else (move! w c phase 0.0 speed)))))
              (measure! out
                        e
                        (if guided local c)
                        (if guided at q)
                        world
                        at
                        origin
                        frame
                        trace "" (● tracks archived))
              (loop (+ frame 1) q)))))))

;; ---- Full-clip supervision for the playable joystick actor ----

(define (window-at (world Corpus) (slot I64) (frame I64)) (→ Cycle)
  (array-ref (● world cycles) (+ (* 5 slot) (quotient frame 32))))
(define (sample-phase (frame I64)) (→ F64) (/ (i64->f64 (modulo frame 32)) 32.0))
(define (source-root (world Corpus) (slot I64) (frame I64)) (→ V3)
  (marker (window-at world slot frame) (sample-phase frame) 0))
;; Average over a half-second neighbourhood so the stick follows travel without steering
;; into every lateral pelvis oscillation. Endpoint differences use the actual elapsed time.
(define (source-stick (world Corpus) (slot I64) (frame I64)) (→ V3)
  (let* ((a (max 0 (- frame 8))) (b (min (- frame-count 1) (+ frame 8)))
         (delta (horizontal (v- (source-root world slot b) (source-root world slot a)))))
    (scaled delta (/ 1.0 (max (seconds (- b a)) (/ (magnitude delta) 1.6))))))

(define (target-contact (labels Bytes) (at I64)) (→ I64) (if (= (uint-le labels at 1) 0) 1 0))
(define (contact-columns (labels Bytes) (at I64)) (→ String)
  (string-append "\t"
                 (string-join
                  (map show (list (target-contact labels at) (target-contact labels (+ at 1))
                                  (f64->i64 (stride-state 17)) (f64->i64 (stride-state 18))))
                  "\t")))
(define (missed-contacts (labels Bytes) (at I64)) (→ I64)
  (define (miss (side I64)) (→ I64)
    (if (= (target-contact labels (+ at side)) (f64->i64 (stride-state (+ 17 side)))) 0 1))
  (+ (miss 0) (miss 1)))
(define (measure-physics! (e Errors) (world Cycle) (p F64) (origin V3) (lift V3) (frame I64))
  (→ Unit)
  (for-each (lambda (j)
              (let ((want (v+ origin (marker world p (requested-joint j)))))
                (observe! e j frame (v- (physical-point j lift) want) origin)))
            (list 17 18 19)))

(define (fit-result (out Output-Port) (c Cycle) (e Errors) (warm I64) (frames I64) (misses I64))
  (→ Unit)
  (write-line out
              (string-join (list (show (● c take)) (show warm) (show frames) (if (upright?) "0" "1")
                                 (f64->string (● e physical))
                                 (f64->string (● e root))
                                 (show misses))
                           "\t")))

(define (playable-walk (out Output-Port) (c Cycle) (tracks Tracks) (slot I64) (base (Array F64))
                       (weights (Array F64)) (fit Bool) (trace Bool))
  (→ Unit)
  (let* ((labels (● tracks labels))
         (p (reset-at-source! c labels))
         (actor (Some (steering weights)))
         (start (warm! c base p actor)) (origin (horizontal (observed 0)))
         (world (● tracks world)) (contact (+ 2 (* contact-bytes (● c take))))
         (lift (v3 0.0 (ankle-height (● c body)) 0.0)) (e (fresh-errors)))
    (let loop ((frame 0) (phase (● start second)) (misses 0))
      (if (or (= frame frame-count) (not (upright?)))
          (unless trace (if fit (fit-result out c e (● start first) frame misses)
                            (result out c e (● start first) frame (Some misses))))
          (let* ((target (window-at world slot frame)) (at (sample-phase frame))
                 (offset (+ contact (* 2 frame))) (stick (source-stick world slot frame))
                 (q (if (= frame 0) phase (steer! actor base c phase (● stick x) (● stick z)))))
            (unless (= (● c take) (● target take)) (panic "stride and target recordings disagree"))
            (if fit (measure-physics! e target at origin lift frame)
                (measure! out
                          e
                          c
                          q
                          target
                          at
                          origin
                          frame
                          trace
                          (if trace (contact-columns labels offset) "") (● tracks archived)))
            (loop (+ frame 1) q (+ misses (missed-contacts labels offset))))))))

(define (main (args Arguments) (r Resources) (fs Fs) (out Output-Port)) (→ Unit)
  (define (read (file String)) (→ Corpus) (decode-corpus (read-bytes fs file)))
  (match (list-tail (command-line args) 1)
    ((Cons bank
           (Cons local-file
                 (Cons truth (Cons gains (Cons contacts (Cons family (Cons mode options)))))))
     (let* ((clips (read bank)) (all (● clips cycles))
            (tracks (new Tracks
                      (local (read local-file))
                      (world (read truth))
                      (labels (read-bytes fs contacts))
                      (archived (match options
                                  ((Nil) #f)
                                  ((Cons "pose-v1" (Nil)) #t)
                                  (_ (panic "expected optional pose-v1"))))))
            (base (generalist-gains r))
            (net? (string=? family "residual")) (playable (string=? family "playable"))
            (data (read-bytes fs gains)) (w (if (or net? playable) base (decode-gains data)))
            (train (string=? mode "train")) (trace (not (or train (string=? mode "held"))))
            (begin-index (if train 0 (● clips training)))
            (end-index (if train (● clips training) (array-length all))))
       (for-each (lambda (b)
                   (unless (and (= (* 5 (array-length all)) (array-length (● b cycles)))
                                (= (* 5 (● clips training)) (● b training)))
                     (panic "full-clip corpus splits disagree")))
                 (list (● tracks local) (● tracks world)))
       (for-each (lambda (i) (ground-sample! 6 i 0.0)) (iota 625))
       (write-line out
                   (cond
                    (trace (string-append
                            "frame\tjoint\ttarget_x\ttarget_y\ttarget_z\tbody_x\tbody_y\tbody_z"
                            (if playable "\ttarget_right\ttarget_left\tbody_right\tbody_left" "")))
                    ((and playable train)
                     "take\twarmup_ticks\tframes\tfell\tphysical_ankle_peak_m\tpelvis_peak_m\twrong_contacts")
                    (else (string-append
                           "take\twarmup_ticks\tframes\tfell\tjoint_peak_m\tpeak_frame\tpeak_joint\tphysical_ankle_peak_m\tpelvis_peak_m\troot_relative_peak_m\tlater_peak_m\tjoint_rms_m"
                           (if playable "\twrong_contacts" "")))))
       (let ((id (if trace
                     (match (string->i64 mode)
                       ((Some n) n)
                       (_ (panic "expected held, train or take ID")))
                     0)))
         (define (report (policy Controller)) (→ Unit)
           (let loop ((i begin-index) (found #f))
             (if (= i end-index) (when (and trace (not found)) (panic "missing held-out take"))
                 (let* ((c (array-ref all i)) (selected (or (not trace) (= (● c take) id))))
                   (when selected
                     (unless (<= (* contact-bytes (+ 1 (● c take)))
                                 (array-length (● tracks labels)))
                       (panic "missing contact labels"))
                     (match policy
                       ((Playable weights) (playable-walk out c tracks i base weights train trace))
                       (_ (walk out c tracks i base w policy trace))))
                   (loop (+ i 1) (or found selected))))))
         (for-each report (cond (playable (map (lambda (v) (Playable v))
                                               (if train
                                                   (joystick-population data)
                                                   (list (joystick-weights data)))))
                                (net? (residuals data train)) (else (list (controller family))))))))
    (_
     (panic
      "expected STRIDES LOCAL WORLD GAINS CONTACTS joystick|reference|keep-support|residual|playable train|held|TAKE [pose-v1]"))))
