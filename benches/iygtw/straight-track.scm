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
 (only (apps iygtw walking network) TiltHistory tilt-history tilt-rates! dense-tanh)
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
   (labels Bytes)))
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
(define (compared-points (c Cycle) (phase F64)) (→ (Array V3))
  (let* ((v (magnitude (horizontal (observed 3))))
         (visible (body-markers c phase (min 1.0 (+ 0.24 (* 1.2 v)))))
         (lift (v3 0.0 (ankle-height (● c body)) 0.0)))
    (array-generate 20 (lambda (j)
                         (case j ((17) (observed 0)) ((18) (v+ (observed 11) lift))
                               ((19) (v+ (observed 14) lift)) (else (array-ref visible j)))))))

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
(define (draw-point (out OutputPort) (tick I64) (j I64) (wanted V3) (actual V3)) (→ Unit)
  (write-line out (string-join (append (list (show tick) (show j))
                                       (append (coordinates wanted) (coordinates actual))) "\t")))

(define (measure! (out OutputPort) (e Errors) (clip Cycle) (pose F64) (target Cycle)
                  (at F64) (origin V3) (frame I64) (trace Bool))
  (→ Unit)
  (let* ((points (compared-points clip pose))
         (wanted (array-generate 17 (lambda (j) (v+ origin (marker target at j)))))
         (root (v- (array-ref points 0) (array-ref wanted 0))))
    (for-each (lambda (j)
                (let ((want (array-ref wanted (requested-joint j)))
                      (actual (array-ref points j)))
                  (observe! e j frame (v- actual want) root)
                  (when trace (draw-point out frame j want actual))))
              (iota 20))))

;; ---- Straight-line reference controller ----

;; Each contact label locks the sole to the ground through Rapier's existing
;; support model. After liftoff ease into the moving reference ankle over
;; three reference samples; only the swing limb follows a kinematic target.
(enum Controller (Joystick) (RecordedContacts) (KeepSupport) (Residual ((weights (Array F64)))))
(define (controller (name String)) (→ Controller)
  (cond ((string=? name "joystick") (Joystick)) ((string=? name "reference") (RecordedContacts))
        ((string=? name "keep-support") (KeepSupport)) (else (panic "unknown walking controller"))))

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
(define (observations! (h TiltHistory) (c Cycle) (p F64) (labels Bytes) (off I64)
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
                         (mode Controller) (history TiltHistory) (velocity F64) (x F64) (z F64))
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
      (reference-feet! c p labels offset (match mode ((RecordedContacts) #f) (_ #t)) delta))
    (support-step! ax ay az (+ (* (gain 9) ax) (* (gain 11) (at-phase c p 3)))
                   (+ (* (gain 9) az) (* (gain 11) (at-phase c p 5))) 0.0 (gain 7) (gain 8))))

;; ---- Warm start, then one pass through the complete source ----

(define (warm! (c Cycle) (base (Array F64)) (labels Bytes)) (→ (Pair I64 F64))
  (let* ((offset (* contact-bytes (● c take)))
         (start (/ (i64->f64 (uint-le labels offset 2)) 65536.0)))
    (start! 6 0.75 c start)
    (let loop ((tick 0) (phase start))
      (if (or (= tick warmup) (not (upright?))) (new Pair (first tick) (second phase))
          (loop (+ tick 1) (move! base c phase 0.0 (● c speed)))))))

(define (result (out OutputPort) (c Cycle) (e Errors) (warm I64) (frames I64)) (→ Unit)
  (write-line out (string-join
                   (list (show (● c take)) (show warm) (show frames) (if (upright?) "0" "1")
                         (f64->string (● e joint)) (show (● e tick)) (show (● e marker))
                         (f64->string (● e physical)) (f64->string (● e root))
                         (f64->string (● e relative)) (f64->string (● e later))
                         (f64->string (if (= frames 0) 0.0
                                          (sqrt (/ (● e squares) (i64->f64 (* 17 frames)))))))
                   "\t")))

(define (walk (out OutputPort)
              (c Cycle)
              (tracks Tracks)
              (slot I64)
              (base (Array F64))
              (w (Array F64))
              (mode Controller) (trace Bool))
  (→ Unit)
  (let* ((guided (match mode ((Joystick) #f) (_ #t)))
         (labels (● tracks labels))
         (start (warm! c base labels)) (history (tilt-history))
         (origin (horizontal (observed 0)))
         (contact (+ (* contact-bytes (● c take)) 2))
         (e (new Errors
              (peak 0.0)
              (later 0.0)
              (joint 0.0)
              (tick 0)
              (marker 0)
              (physical 0.0)
              (root 0.0) (relative 0.0) (squares 0.0))))
    (let loop ((frame 0) (phase (● start second)))
      (if (or (= frame frame-count) (not (upright?)))
          (unless trace (result out c e (● start first) frame))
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
                        trace)
              (loop (+ frame 1) q)))))))

(define (main (args Arguments) (r Resources) (fs Fs) (out OutputPort)) (→ Unit)
  (define (read (file String)) (→ Corpus) (decode-corpus (read-bytes fs file)))
  (match (list-tail (command-line args) 1)
    ((Cons bank
           (Cons local-file
                 (Cons truth (Cons gains (Cons contacts (Cons family (Cons mode (Nil))))))))
     (let* ((clips (read bank)) (all (● clips cycles))
            (tracks (new Tracks
                      (local (read local-file))
                      (world (read truth))
                      (labels (read-bytes fs contacts))))
            (base (generalist-gains r))
            (net? (string=? family "residual")) (data (read-bytes fs gains))
            (w (if net? base (decode-gains data)))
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
                   (if trace "frame\tjoint\ttarget_x\ttarget_y\ttarget_z\tbody_x\tbody_y\tbody_z"
                       "take\twarmup_ticks\tframes\tfell\tjoint_peak_m\tpeak_frame\tpeak_joint\tphysical_ankle_peak_m\tpelvis_peak_m\troot_relative_peak_m\tlater_peak_m\tjoint_rms_m"))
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
                     (walk out c tracks i base w policy trace))
                   (loop (+ i 1) (or found selected))))))
         (for-each report (if net? (residuals data train) (list (controller family)))))))
    (_
     (panic
      "expected STRIDES LOCAL WORLD GAINS CONTACTS joystick|reference|keep-support|residual train|held|TAKE"))))
