(define-library (apps iygtw walking control)
  (export patch-heights install-patch!
          start!
          move!
          steer!
          upright?
          style-error
          initial-gains
          saved-gains
          generalist-gains
          decode-gains)
  (import
   (snail core base)
   (snail shell math)
   (snail shell resource)
   (only (snail shell little-endian) u32)
   (snail shell game terrain)
   (snail shell game physics)
   (snail shell game stride)
   (apps iygtw walking network)
   (apps iygtw walking corpus)
   (apps iygtw walking body)
   (only (apps iygtw walk) Route))
  (begin
    (define (patch-heights (terrain Terrain) (r Route)) (→ (Array F64))
      (let ((p (● r origin)) (base (ground-height terrain (● r origin))))
        (array-generate 625 (lambda (i)
                              (let ((x (+ (● p x) (i64->f64 (- (modulo i 25) 12))))
                                    (z (+ (● p z) (i64->f64 (- (quotient i 25) 12)))))
                                (- (ground-height terrain (xz x z)) base))))))
    (define (install-patch! (terrain Terrain) (r Route) (slot I64)) (→ Unit)
      (let ((heights (patch-heights terrain r)))
        (for-each (lambda (i) (ground-sample! slot i (array-ref heights i))) (iota 625))))
    (define (start! (slot I64) (friction F64) (c Cycle) (phase F64)) (→ Unit)
      (let ((b (● c body)))
        (reset-shaped-stride! slot
                              friction
                              (at-phase c phase 1)
                              (leg-scale b)
                              (● b torso)
                              (● b breadth)
                              (● b arms))))
    ;; Tensor columns in training order: velocity feedback, height spring and
    ;; damping, capture-step correction, stride lead, recorded stance width,
    ;; swing clearance, angular spring and damping, acceleration lean, neutral
    ;; half-width, and recorded torso lean in the pelvis's local frame.
    (define (initial-gains) (→ (Array F64))
      (list->array (list 1.6 56.0 10.0 0.16 0.23 0.35 0.7 100.0 12.0 0.02 0.09 0.6)))
    (define (decode-gains (bytes Bytes)) (→ (Array F64))
      (unless (= (array-length bytes) 48) (panic "expected twelve joystick gains"))
      (array-generate 12 (lambda (i) (f32->f64 (bits->f32 (i64->i32 (u32 bytes (* 4 i))))))))
    (define (saved-gains (resources Resources)) (→ (Array F64))
      (decode-gains (read-resource resources (link-file "joystick.bin"))))
    (define (generalist-gains (resources Resources)) (→ (Array F64))
      (decode-gains (read-resource resources (link-file "generalist.bin"))))
    (define (limit (v F64) (lo F64) (hi F64)) (→ F64) (max lo (min v hi)))
    (define (norm (x F64) (z F64)) (→ F64) (sqrt (+ (* x x) (* z z))))
    (define (wrap (p F64)) (→ F64) (- p (floor p)))
    (define (upright?) (→ Bool)
      (and (> (- (stride-state 1) (stride-state 10)) (* 0.48 (stride-state 19)))
           (> (stride-state 7) 0.60)))
    ;; Sample both shoe lanes before committing the next stance. Reduce the
    ;; requested pace when the next support would be a large step or off-map.
    (define (terrain-pace (x F64) (z F64)) (→ F64)
      (let* ((ahead-x (+ (stride-state 0) (+ (* 0.66 x) (* 0.20 (stride-state 3)))))
             (ahead-z (+ (stride-state 2) (+ (* 0.66 z) (* 0.20 (stride-state 5)))))
             (h (stride-state 10))
             (edge (max (abs (- (stride-height (+ ahead-x (* 0.12 z)) (- ahead-z (* 0.12 x))) h))
                        (abs (- (stride-height (- ahead-x (* 0.12 z)) (+ ahead-z (* 0.12 x))) h)))))
        (if (> (max (abs ahead-x) (abs ahead-z)) 11.7) 0.0
            (limit (/ (- 0.39 edge) 0.20) 0.0 1.0))))
    ;; At rest both feet stay planted. A push can start a recovery step even
    ;; with a centred stick. A moving character turns its torso toward travel.
    (define (move! (g (Array F64)) (c Cycle) (phase F64) (stick-x F64) (stick-z F64)) (→ F64)
      (steer! (None) g c phase stick-x stick-z))
    (record Horizontal-Action
      ((foot-x F64)
       (foot-z F64)
       (accel-x F64)
       (accel-z F64)))
    (define (horizontal-action! (policy (Option Steering)) (g (Array F64)) (c Cycle) (phase F64)
                                (dx F64) (dz F64) (sy F64) (cy F64))
      (→ Horizontal-Action)
      (match policy
        ((Some model)
         (let ((a (steering-action! model c phase dx dz)))
           (define (x (i I64)) (→ F64) (+ (* cy (array-ref a i)) (* sy (array-ref a (+ i 1)))))
           (define (z (i I64)) (→ F64) (- (* cy (array-ref a (+ i 1))) (* sy (array-ref a i))))
           (new Horizontal-Action (foot-x (* 0.90 (x 0))) (foot-z (* 0.90 (z 0)))
                (accel-x (* 16.0 (x 2))) (accel-z (* 16.0 (z 2))))))
        ((None)
         (let ((vx (stride-state 3)) (vz (stride-state 5)))
           (new Horizontal-Action (foot-x (* (array-ref g 3) (- vx dx)))
                (foot-z (* (array-ref g 3) (- vz dz))) (accel-x (* (array-ref g 0) (- dx vx)))
                (accel-z (* (array-ref g 0) (- dz vz))))))))
    (define (steer! (policy (Option Steering)) (g (Array F64)) (c Cycle) (phase F64)
                    (stick-x F64) (stick-z F64))
      (→ F64)
      (define (w (i I64)) (→ F64) (array-ref g i))
      (let* ((vx (stride-state 3)) (vz (stride-state 5)) (px (stride-state 0)) (pz (stride-state 2))
             (reach (terrain-pace stick-x stick-z))
             (dx (* reach stick-x)) (dz (* reach stick-z)) (mag (norm dx dz))
             (speed (norm vx vz)) (hold (and (< mag 0.03) (< speed 0.15)
                                             (< (wrap (* phase 2.0)) 0.12)))
             (period (/ (● c seconds) (limit (+ 0.45 (* 0.55 (/ (max mag (* speed 0.5))
                                                                (● c speed)))) 0.55 1.65)))
             (p (if hold phase (wrap (+ phase (/ 1.0 (* 30.0 period))))))
             (yaw (stride-state 9)) (heading (if (> mag 0.03) (atan2 dx dz) yaw))
             (sy (sin yaw)) (cy (cos yaw))
             (side (at-phase c p 3)) (face (at-phase c p 5))
             (action (horizontal-action! policy g c p dx dz sy cy))
             (ax (● action accel-x)) (az (● action accel-z))
             (target-y (+ (stride-state 10) (at-phase c p 1)))
             (ay (- (* (w 1) (- target-y (stride-state 1))) (* (w 2) (stride-state 4)))))
        (define (place (i I64) (sign F64) (at F64) (ankle I64)) (→ Unit)
          (let* ((swing (if (or hold (< at 0.56)) -1.0 (/ (- at 0.56) 0.44)))
                 (width (+ (* sign (w 10)) (* (w 5) (- (at-phase c p (* 3 ankle)) (* sign 0.09)))))
                 (ahead (* (w 4) period))
                 (tx (+ px (+ (* width cy) (+ (* ahead dx) (● action foot-x)))))
                 (tz (+ pz (+ (* width (negate sy)) (+ (* ahead dz) (● action foot-z)))))
                 (lift (if (< swing 0.0) 0.0
                           (+ (* (w 6)
                                 (max 0.0
                                      (- (at-phase c p (+ (* 3 ankle) 1))
                                         (ankle-height (● c body)))))
                              (* 0.035 (sin (* pi swing)))))))
            (place-foot! i swing tx tz lift)))
        (place 0 1.0 p 5) (place 1 -1.0 (wrap (+ p 0.5)) 9)
        (support-step! ax ay az (+ (* (w 9) ax) (* (w 11) (+ (* cy side) (* sy face))))
                       (+ (* (w 9) az) (* (w 11) (- (* cy face) (* sy side)))) heading (w 7) (w 8))
        p))
    ;; Squared marker error (m²). Compare the simulated pelvis and both soles
    ;; to the capture in the body's actual yaw frame, independently of camera.
    (define (style-error (c Cycle) (p F64)) (→ F64)
      (let ((yaw (stride-state 9)) (x (stride-state 0)) (z (stride-state 2))
            (y (stride-state 10)))
        (define (sq (v F64)) (→ F64) (* v v))
        (define (foot (at I64) (joint I64)) (→ F64)
          (let ((fx (- (stride-state at) x)) (fz (- (stride-state (+ at 2)) z)) (k (* 3 joint)))
            (+ (sq (- (- (* fx (cos yaw)) (* fz (sin yaw))) (at-phase c p k)))
               (+ (sq (- (+ (* fx (sin yaw)) (* fz (cos yaw))) (at-phase c p (+ k 2))))
                  (sq (- (+ (- (stride-state (+ at 1)) y) (ankle-height (● c body)))
                         (at-phase c p (+ k 1))))))))
        (/ (+ (sq (- (- (stride-state 1) y) (at-phase c p 1))) (+ (foot 11 5) (foot 14 9))) 7.0)))))
