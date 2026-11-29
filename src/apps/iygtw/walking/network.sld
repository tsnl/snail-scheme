(define-library (apps iygtw walking network)
  (export TiltHistory tilt-history tilt-rates! dense-tanh Steering steering
          observed-steering
          joystick-weights
          joystick-population
          saved-joystick-weights
          steering-action!)
  (import
   (snail core base)
   (snail shell math)
   (snail shell resource)
   (only (snail shell little-endian) u32)
   (snail shell game stride)
   (snail shell game rigid-body)
   (apps iygtw walking body)
   (apps iygtw walking corpus))
  (begin

    ;; ---- Inference at the control clock ----

    (record TiltHistory
      ((last-x F64)
       (last-z F64)
       (older-x F64)
       (older-z F64)))
    (define (tilt-history) (→ TiltHistory)
      (new TiltHistory (last-x (stride-state 6)) (last-z (stride-state 8))
           (older-x (stride-state 6)) (older-z (stride-state 8))))
    (define (tilt-rates! (h TiltHistory)) (→ V3)
      (let* ((x (stride-state 6)) (z (stride-state 8))
             (v (v3 (* 15.0 (- x (● h older-x))) 0.0 (* 15.0 (- z (● h older-z))))))
        (set! (● h older-x) (● h last-x)) (set! (● h older-z) (● h last-z))
        (set! (● h last-x) x) (set! (● h last-z) z) v))
    (define (tanh-value (v F64)) (→ F64)
      (- (/ 2.0 (+ 1.0 (exp (* -2.0 (max -12.0 (min 12.0 v)))))) 1.0))
    ;; Each row holds its input weights followed by its bias.
    (define (dense-tanh (w (Array F64)) (offset I64) (input (Array F64)) (width I64))
      (→ (Array F64))
      (let ((n (array-length input)))
        (define (neuron (i I64)) (→ F64)
          (let ((row (+ offset (* i (+ n 1)))))
            (let loop ((j 0) (sum (array-ref w (+ row n))))
              (if (= j n) (tanh-value sum)
                  (loop (+ j 1) (+ sum (* (array-ref input j) (array-ref w (+ row j)))))))))
        (array-generate width neuron)))

    ;; ---- Joystick walking ----

    (record Steering
      ((weights (Array F64))
       (history TiltHistory)
       (observe (Option (Fn (Array F64) F64 F64 F64 → Unit)))))
    (define (steering (weights (Array F64))) (→ Steering)
      (new Steering (weights weights) (history (tilt-history)) (observe (None))))
    (define (observed-steering (weights (Array F64)) (observe (Fn (Array F64) F64 F64 F64 → Unit)))
      (→ Steering)
      (new Steering (weights weights) (history (tilt-history)) (observe (Some observe))))
    (define parameter-count (→ I64) 436)
    (define (joystick-population (data Bytes)) (→ (List (Array F64)))
      (let ((size (* 4 parameter-count)))
        (unless (and (> (array-length data) 0) (= (modulo (array-length data) size) 0))
          (panic "expected complete 22 by 16 by 4 joystick networks"))
        (map (lambda (i)
               (array-generate parameter-count
                               (lambda (j) (f32->f64 (bits->f32 (i64->i32
                                                                 (u32 data
                                                                      (+ (* i size) (* 4 j)))))))))
             (iota (quotient (array-length data) size)))))
    (define (joystick-weights (data Bytes)) (→ (Array F64))
      (unless (= (array-length data) (* 4 parameter-count)) (panic "expected one joystick network"))
      (list-ref (joystick-population data) 0))
    (define (saved-joystick-weights (r Resources)) (→ (Array F64))
      (joystick-weights (read-resource r (link-file "joystick-mlp.bin"))))
    (define (steering-action! (model Steering) (c Cycle) (p F64) (dx F64) (dz F64)) (→ (Array F64))
      (let* ((yaw (stride-state 9)) (sy (sin yaw)) (cy (cos yaw))
             (tilt-rate (tilt-rates! (● model history))) (b (● c body))
             (x (stride-state 0)) (z (stride-state 2)) (ground (stride-state 10)))
        (define (side (a F64) (b F64)) (→ F64) (- (* cy a) (* sy b)))
        (define (fore (a F64) (b F64)) (→ F64) (+ (* sy a) (* cy b)))
        (define (terrain (lane F64)) (→ F64)
          (* 4.0 (- (stride-height (+ x (+ (* 0.55 dx) (* lane cy)))
                                   (+ z (- (* 0.55 dz) (* lane sy)))) ground)))
        (let* ((ex (- (stride-state 3) dx)) (ez (- (stride-state 5) dz))
               (ux (stride-state 6)) (uz (stride-state 8)) (phase (* (* 2.0 pi) p))
               (f (list (* 0.5 (side ex ez)) (* 0.5 (fore ex ez))
                        (/ (side dx dz) 1.6) (/ (fore dx dz) 1.6) (* 0.5 (stride-state 4))
                        (* 3.0 (side ux uz)) (* 3.0 (fore ux uz))
                        (side (● tilt-rate x) (● tilt-rate z))
                        (fore (● tilt-rate x) (● tilt-rate z))
                        (stride-state 17) (stride-state 18) (sin phase) (cos phase)
                        (terrain 0.12) (terrain -0.12)
                        (* 4.0 (- (- (stride-state 1) ground) (at-phase c p 1)))
                        (* 2.0 (- (at-phase c p 29) (at-phase c p 17)))))
               (inputs (list->array (map (lambda (v) (min 3.0 (max -3.0 v)))
                                         (append f
                                                 (map (lambda (i) (body-feature b i #f))
                                                      (iota 5))))))
               (w (● model weights)) (hidden (dense-tanh w 0 inputs 16)))
          (let ((command (dense-tanh w 368 hidden 4))
                (active (min 1.0 (* 4.0 (+ (+ (abs dx) (abs dz))
                                           (+ (abs (stride-state 3)) (abs (stride-state 5))))))))
            (match (● model observe)
              ((Some sample) (sample inputs active (side ex ez) (fore ex ez)))
              (_ (unit)))
            ;; A motionless body and centred stick have a stationary equilibrium.
            (array-generate 4 (lambda (i) (* active (array-ref command i))))))))))
