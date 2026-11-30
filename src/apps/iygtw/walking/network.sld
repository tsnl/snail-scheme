(define-library (apps iygtw walking network)
  (export Tilt-History tilt-history tilt-rates! dense-tanh Steering steering
          observed-steering
          joystick-weights
          joystick-population
          saved-joystick-weights
          local-heightmap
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

    (record Tilt-History
      ((last-x F64)
       (last-z F64)
       (older-x F64)
       (older-z F64)))
    (define (tilt-history) (→ Tilt-History)
      (new Tilt-History (last-x (stride-state 6)) (last-z (stride-state 8))
           (older-x (stride-state 6)) (older-z (stride-state 8))))
    (define (tilt-rates! (h Tilt-History)) (→ V3)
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
       (history Tilt-History)
       (observe (Option (Fn (Array F64) F64 F64 F64 → Unit)))))
    (define (steering (weights (Array F64))) (→ Steering)
      (new Steering (weights weights) (history (tilt-history)) (observe (None))))
    (define (observed-steering (weights (Array F64)) (observe (Fn (Array F64) F64 F64 F64 → Unit)))
      (→ Steering)
      (new Steering (weights weights) (history (tilt-history)) (observe (Some observe))))
    ;; A heightmap file starts with ASCII HMP1 and contains 47→16→4 networks.
    ;; Raw 22→16→4 populations are a multiple of 16 bytes, tagged ones have
    ;; four bytes left over. A legacy float can never be mistaken for a tag.
    (define (joystick-population (data Bytes)) (→ (List (Array F64)))
      (define (weight (at I64)) (→ F64) (f32->f64 (bits->f32 (i64->i32 (u32 data at)))))
      (let* ((n (array-length data)) (tagged (= (modulo n 16) 4))
             (header (if tagged 4 0)) (parameters (if tagged 836 436))
             (size (* 4 parameters)) (payload (- n header)))
        (unless (and (> payload 0) (= (modulo payload size) 0)
                     (or (not tagged) (= (u32 data 0) 827346248)))
          (panic "expected complete raw joystick networks or an HMP1 population"))
        (map (lambda (i) (let ((at (+ header (* i size))))
                           (array-generate parameters (lambda (j) (weight (+ at (* 4 j)))))))
             (iota (quotient payload size)))))
    (define (joystick-weights (data Bytes)) (→ (Array F64))
      (unless (or (= (array-length data) (* 4 436)) (= (array-length data) (+ 4 (* 4 836))))
        (panic "expected one joystick network"))
      (list-ref (joystick-population data) 0))
    (define (saved-joystick-weights (r Resources)) (→ (Array F64))
      (joystick-weights (read-resource r (link-file "joystick-mlp.bin"))))

    ;; Rows run back to front and columns left to right in the yaw frame.
    ;; Use the same triangle interpolation and boundary clamp as a planted foot.
    (define (local-heightmap (x F64) (z F64) (sy F64) (cy F64) (ground F64)) (→ (Array F64))
      (define (offset (i I64)) (→ F64) (* 0.5 (i64->f64 (- i 2))))
      (define (sample (i I64)) (→ F64)
        (let* ((side (offset (modulo i 5))) (fore (offset (quotient i 5)))
               (h (stride-height (+ x (+ (* cy side) (* sy fore)))
                                 (+ z (- (* cy fore) (* sy side))))))
          (min 3.0 (max -3.0 (* 4.0 (- h ground))))))
      (array-generate 25 sample))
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
               (body-inputs (list->array (map (lambda (v) (min 3.0 (max -3.0 v)))
                                              (append f
                                                      (map (lambda (i) (body-feature b i #f))
                                                           (iota 5))))))
               (w (● model weights))
               (inputs (if (= (array-length w) 436) body-inputs
                           (array-append body-inputs (local-heightmap x z sy cy ground))))
               (hidden (dense-tanh w 0 inputs 16)))
          (let ((command (dense-tanh w (* 16 (+ 1 (array-length inputs))) hidden 4))
                (active (min 1.0 (* 4.0 (+ (+ (abs dx) (abs dz))
                                           (+ (abs (stride-state 3)) (abs (stride-state 5))))))))
            (match (● model observe)
              ((Some sample) (sample inputs active (side ex ez) (fore ex ez)))
              (_ (unit)))
            ;; A motionless body and centred stick have a stationary equilibrium.
            (array-generate 4 (lambda (i) (* active (array-ref command i))))))))))
