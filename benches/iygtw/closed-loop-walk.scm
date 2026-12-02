;; Train a shared leg controller in uninterrupted, torque-limited Rapier rollouts.
(import
 (snail core base)
 (snail core io)
 (snail shell math)
 (only (snail shell little-endian) u32)
 (snail shell random)
 (snail shell resource)
 (snail shell wire)
 (apps iygtw walking training-rows)
 (apps iygtw walking motor-flow)
 (apps iygtw walking policy-samples)
 (snail shell game biped)
 (apps iygtw walking reference)
 (only (apps iygtw walk) reset-walk! reset-walk-at-speed! reset-hinged-walk-at-speed! fallen?))

;; ---- Reference frames ----

(record Frame
  ((pose (Array F64))
   (sites (Array F64))))
(record Walk
  ((clip Stride)
   (frames (Array Frame))
   (path (Array F64))
   (phase (Array F64))))
(define (sites) (→ (Array F64))
  (array-generate 21 (lambda (i)
                       (let ((j (quotient i 3))) (case (modulo i 3)
                                                   ((0) (link-x j))
                                                   ((1) (link-height j))
                                                   (else (link-pitch j)))))))
(define (make-walk (clip Stride) (path (Array F64)) (phase (Array F64))) (→ Walk)
  (let* ((n (● clip frames))
         (ground (make-array 49 0.0)))
    (define (frame (i I64)) (→ Frame)
      (let ((phase (/ (i64->f64 i) (i64->f64 n))))
        (reset-walk! ground clip phase)
        (let ((f (new Frame (pose (reference-pose clip phase)) (sites (sites)))))
          (end-biped!) f)))
    (new Walk (clip clip) (frames (array-generate n frame)) (path path) (phase phase))))
(define (cyclic-walk (bytes Bytes)) (→ Walk)
  (make-walk (decode-stride bytes) (make-array 0 0.0) (make-array 0 0.0)))
(define (walk (fs Fs) (path String)) (→ Walk)
  (cyclic-walk (read-bytes fs path)))
;; WPT1 holds finite 30 Hz samples: root travel, gait phase and the twelve pose channels.
(define (finite-walk (bytes Bytes)) (→ Walk)
  (unless (and (>= (array-length bytes) 8) (= (u32 bytes 0) 827609175))
    (panic "expected WPT1 target"))
  (let ((n (u32 bytes 4)))
    (unless (and (>= n 2) (<= n 260) (= (array-length bytes) (+ 8 (* n 56))))
      (panic "invalid trajectory length"))
    (define (sample (i I64) (j I64)) (→ F64)
      (let ((bits (u32 bytes (+ 8 (* 4 (+ (* i 14) j))))))
        (when (= (modulo (quotient bits 8388608) 256) 255) (panic "nonfinite WPT1 sample"))
        (f32->f64 (bits->f32 (i64->i32 bits)))))
    (make-walk (new Stride (frames n) (duration (/ (i64->f64 n) 30.0)) (length 0.0)
                    (samples (array-generate (* n 12)
                                             (lambda (k)
                                               (sample (quotient k 12) (+ 2 (modulo k 12)))))))
               (array-generate n (lambda (i) (sample i 0)))
               (array-generate n (lambda (i) (sample i 1))))))
(define (sample-index (w Walk) (i I64)) (→ I64)
  (let ((n (● w clip frames))) (if (= (array-length (● w path)) 0) (modulo i n) (min i (- n 1)))))
(define (travel (w Walk) (first I64) (ticks I64)) (→ F64)
  (if (= (array-length (● w path)) 0) (/ (* (speed-of w) (i64->f64 ticks)) 30.0)
      (- (array-ref (● w path) (sample-index w (+ first ticks))) (array-ref (● w path) first))))
(define (speed-at (w Walk) (i I64)) (→ F64)
  (if (= (array-length (● w path)) 0) (speed-of w)
      (* 30.0
         (- (array-ref (● w path) (sample-index w (+ i 1)))
            (array-ref (● w path) (sample-index w i))))))
(define (phase-at (w Walk) (i I64)) (→ F64)
  (if (= (array-length (● w phase)) 0) (/ (i64->f64 i) (i64->f64 (● w clip frames)))
      (array-ref (● w phase) (sample-index w i))))
(define (frame-at (w Walk) (i I64)) (→ Frame)
  (array-ref (● w frames) (sample-index w i)))

;; ---- Reference motor targets ----

(define (limit (x F64) (a F64) (b F64)) (→ F64) (min b (max a x)))
(define (squash (x F64)) (→ F64) (/ x (sqrt (+ 1.0 (* x x)))))
(define (dot (a (Array F64)) (at I64) (b (Array F64))) (→ F64)
  (let loop ((i 0) (s 0.0))
    (if (= i (array-length b)) s (loop (+ i 1) (+ s (* (array-ref a (+ at i)) (array-ref b i)))))))
(define (bounded-motor (j I64) (a F64)) (→ F64)
  (case (modulo j 3)
    ((0) (limit a -1.25 1.6))
    ((1) (limit a -2.45 0.04))
    (else (limit a -0.9 0.9))))
(define (support-right) (→ F64)
  (limit (+ 0.5 (* 8.0 (- (link-height 6) (link-height 3)))) 0.0 1.0))
(define (motor (w Walk) (k I64) (delta (Array F64))) (→ (Array F64))
  (let* ((pose (● (frame-at w k) pose)) (goal (● (frame-at w (+ k 1)) pose))
         (right (support-right))
         (lean (squash (* 3.0 (- (link-pitch 0) (array-ref pose 6)))))
         (spin
          (squash (* 0.4 (- (pitch-rate) (* 30.0 (- (array-ref goal 6) (array-ref pose 6))))))))
    (array-generate 6 (lambda (i)
                        (let* ((j (modulo i 3)) (stance (if (< i 3) right (- 1.0 right)))
                               (hip (if (= j 0)
                                        (squash (* stance (+ (* 0.48 lean) (* 0.36 spin))))
                                        0.0))
                               (lead (case j
                                       ((0) (/ 32.0 520.0))
                                       ((1) (/ 24.0 440.0))
                                       (else (/ 13.0 220.0))))
                               (rate (* 30.0 (- (array-ref goal i) (array-ref pose i)))))
                          (bounded-motor i
                                         (+ (bounded-motor i
                                                           (+ (+ (array-ref goal i) hip)
                                                              (* lead rate)))
                                            (array-ref delta i))))))))

;; ---- Closed-loop errors ----

(record Trial
  ((ticks I64)
   (fell Bool)
   (peak F64)
   (score F64)
   (distance F64)))
(define (measure (target (Array F64)) (body (Array F64)) (offset F64)) (→ (Pair F64 F64))
  (let loop ((j 0) (sum 0.0) (peak 0.0))
    (if (= j 7) (new Pair (first (/ sum 7.0)) (second (sqrt peak)))
        (let* ((i (* 3 j)) (dx (- (array-ref body i) (+ offset (array-ref target i))))
               (dy (- (array-ref body (+ i 1)) (array-ref target (+ i 1))))
               (d (+ (* dx dx) (* dy dy))))
          (loop (+ j 1) (+ sum d) (max peak d))))))
(define (write-frame (out Output-Port) (tick I64) (fell Bool)
                     (target (Array F64)) (body (Array F64)) (offset F64)) (→ Unit)
                     (for-each (lambda (j)
                                 (let ((i (* 3 j)))
                                   (write-line out (string-join
                                                    (append
                                                     (list (show tick) (if fell "1" "0") (show j))
                                                     (map f64->string
                                                          (append
                                                           (list (+ offset (array-ref target i))
                                                                 (array-ref target (+ i 1))
                                                                 (array-ref target (+ i 2)))
                                                           (array->list
                                                            (subarray body i (+ i 3))))))
                                                    "\t"))))
                               (iota 7)))
(define (integer (s String))
  (→ I64)
  (match (string->i64 s) ((Some n) n) (_ (panic "expected integer"))))
(define (random-index (seed I64) (n I64)) (→ I64) (random-below (make-random seed) n))

;; ---- Local trajectory optimization ----

(define (speed-of (w Walk)) (→ F64) (/ (● w clip length) (● w clip duration)))

(define (knot-count (h I64)) (→ I64) (max 2 (quotient (+ h 7) 8)))

;; Hold the first pose for two real ticks. The preview interpolates the rest
;; in joint motor space with a control pose approximately every eight ticks.
(define (motor-knots (d (Array F64)) (t F64) (h I64)) (→ (Array F64))
  (let* ((last (- (knot-count h) 1))
         (at
          (limit (/ (* (i64->f64 last) (- t 1.0)) (i64->f64 (- h 2))) 0.0 (i64->f64 last)))
         (k (min (- last 1) (f64->i64 at))) (f (- at (i64->f64 k))) (base (* 6 k)))
    (array-generate 6 (lambda (j)
                        (+ (* (- 1.0 f) (array-ref d (+ base j)))
                           (* f (array-ref d (+ 6 (+ base j)))))))))

(define (tracking-weight (link I64) (axis I64)) (→ F64)
  (if (= axis 2) (if (= link 0) 4.0 0.7)
      (cond ((= link 0) 8.0) ((= (modulo link 3) 0) 6.0) (else 3.0))))

(define (tracking-residual (w Walk) (index I64) (offset F64)) (→ (Array F64))
  (let* ((body (sites)) (goal (● (frame-at w index) sites))
         (pitch (array-ref (● (frame-at w index) pose) 6))
         (next (array-ref (● (frame-at w (+ index 1)) pose) 6)))
    (array-generate 23 (lambda (k)
                         (cond ((= k 21) (* 0.7 (- (forward-speed) (speed-at w index))))
                               ((= k 22) (* 0.4 (- (pitch-rate) (* 30.0 (- next pitch)))))
                               (else (let* ((axis (modulo k 3)) (dx (if (= axis 0) offset 0.0)))
                                       (* (tracking-weight (quotient k 3) axis)
                                          (- (array-ref body k) (+ (array-ref goal k) dx))))))))))

(define (errors (w Walk) (first I64) (i I64) (d (Array F64)) (h I64)) (→ (Array F64))
  (restore-biped!)
  (let ((err (make-array (* h 23) 0.0)))
    (for-each (lambda (t)
                (let* ((j (+ i t))
                       (k (+ first j))
                       (offset (travel w first (+ j 1))))
                  (drive-biped! (motor w k (motor-knots d (i64->f64 t) h)))
                  (let ((row (tracking-residual w (+ k 1) offset)))
                    (for-each (lambda (k) (array-set! err (+ (* t 23) k) (array-ref row k)))
                              (iota 23)))))
              (iota h))
    err))

(define (inner (a (Array F64)) (b (Array F64))) (→ F64) (dot a 0 b))

;; Solve (JᵀJ + ridge I) step = -Jᵀr for the two poses. The ridge is positive,
;; so the coefficient matrix is positive definite.
(define (solve (cols (Array (Array F64))) (err (Array F64)) (h I64)) (→ (Array F64))
  (let* ((n (array-length cols)) (width (+ n 1)))
    (define (entry (k I64)) (→ F64)
      (let ((i (quotient k width)) (j (modulo k width)))
        (if (= j n) (- 0.0 (inner (array-ref cols i) err))
            (+ (inner (array-ref cols i) (array-ref cols j))
               (if (= i j) (* 0.15 (i64->f64 h)) 0.0)))))
    (let ((matrix (array-generate (* n width) entry)))
      (define (at (i I64) (j I64)) (→ F64) (array-ref matrix (+ (* i width) j)))
      (define (eliminate (k I64) (i I64)) (→ Unit)
        (unless (= i k)
          (let ((f (/ (at i k) (at k k))))
            (for-each (lambda (j)
                        (array-set! matrix (+ (* i width) j) (- (at i j) (* f (at k j)))))
                      (iota width)))))
      (for-each (lambda (k) (for-each (lambda (i) (eliminate k i)) (iota n))) (iota n))
      (array-generate n (lambda (i) (limit (/ (at i n) (at i i)) -0.4 0.4))))))

(record Candidate
  ((knots (Array F64))
   (residual (Array F64))))
(define (lower-cost? (a Candidate) (b Candidate)) (→ Bool)
  (< (inner (● a residual) (● a residual)) (inner (● b residual) (● b residual))))

(define (descent (predict (Fn (Array F64) → Candidate)) (current Candidate) (h I64))
  (→ (Option Candidate))
  (let* ((d (● current knots)) (e (● current residual)) (n (array-length d)))
    (define (sensitivity (k I64)) (→ (Array F64))
      (let* ((perturbed (array-generate n (lambda (j) (+ (array-ref d j) (if (= j k) 0.025 0.0)))))
             (r (● (predict perturbed) residual)))
        (array-generate (array-length e)
                        (lambda (j) (/ (- (array-ref r j) (array-ref e j)) 0.025)))))
    (let ((step (solve (array-generate n sensitivity) e h)))
      (let line ((scale 1.0))
        (let ((next (predict (array-generate n (lambda (j)
                                                 (limit
                                                  (+ (array-ref d j) (* scale (array-ref step j)))
                                                  -0.85
                                                  0.85))))))
          (cond ((lower-cost? next current) (Some next))
                ((> scale 0.3) (line (* scale 0.5))) (else (None))))))))

(enum Assistance (Unassisted) (Full-Plan) (Retained-Plan ((updates I64))))

(define (seed-knots (action (Array F64)) (h I64)) (→ (Array F64))
  (array-concatenate (list action (make-array (* 6 (- (knot-count h) 1)) 0.0))))

;; Two ticks of the previous trajectory have already been executed. Sample what
;; remains at the new knot times and hold the last correction beyond its horizon.
(define (shift-knots (old (Array F64)) (h I64)) (→ (Array F64))
  (if (= (array-length old) 6) (seed-knots old h)
      (let ((last (- (knot-count h) 1)))
        (define (sample (k I64)) (→ (Array F64))
          (let ((tick (if (= k 0) 0.0
                          (+ 1.0 (/ (i64->f64 (* k (- h 2))) (i64->f64 last))))))
            (motor-knots old (+ 2.0 tick) h)))
        (array-concatenate (map sample (iota (+ last 1)))))))

(define (plan (w Walk)
              (first I64)
              (i I64)
              (h I64)
              (initial (Array F64))
              (aid Assistance)
              (proposal (Option (Array F64))))
  (→ (Array F64))
  (define (predict (d (Array F64))) (→ Candidate)
    (new Candidate (knots d) (residual (errors w first i d h))))
  (save-biped!)
  (let* ((warm (predict initial)) (best (match proposal
                                          ((None) warm)
                                          ((Some a)
                                           (let ((p (predict (seed-knots a h))))
                                             (if (lower-cost? p warm) p warm))))))
    (let loop ((left (match aid ((Retained-Plan n) n) (_ 3))) (c best))
      (match (if (= left 0) (None) (descent predict c h))
        ((Some next) (loop (- left 1) next))
        ((None)
         (restore-biped!)
         (match aid ((Retained-Plan _) (● c knots)) (_ (subarray (● c knots) 0 6))))))))

;; ---- Policy observations and label collection ----

(define channels (→ I64) 48)
(define (leg-context (w Walk) (side I64) (k I64) (offset F64) (old (Array F64))) (→ (List F64))
  (let* ((j (* 3 side)) (ankle (+ j 3)) (now (frame-at w k)) (next (frame-at w (+ k 1)))
         (later (frame-at w (+ k 5))) (p (● now sites)) (q (● next sites)) (base (* ankle 3)))
    (define (joint (i I64)) (→ I64) (+ 1 (+ j i)))
    (define (rate (f I64)) (→ F64) (* 30.0 (- (array-ref q f) (array-ref p f))))
    (define (pitch-error (i I64)) (→ F64)
      (* 2.0 (- (link-pitch (joint i)) (array-ref p (+ 2 (* 3 (joint i)))))))
    (define (rate-error (i I64)) (→ F64)
      (* 0.18 (- (link-spin (joint i)) (rate (+ 2 (* 3 (joint i)))))))
    (let ((ankle-state (list (* 5.0 (- (link-x ankle) (+ offset (array-ref p base))))
                             (* 7.0 (- (link-height ankle) (array-ref p (+ base 1))))
                             (* 0.6 (- (joint-vx ankle) (+ (speed-at w k) (rate base))))
                             (* 0.6 (- (joint-vy ankle) (rate (+ base 1))))))
          (ids (iota 3)))
      (concatenate (list ankle-state (map pitch-error ids) (map rate-error ids)
                         (map (lambda (i) (array-ref (● next pose) (+ j i))) ids)
                         (map (lambda (i)
                                (* 2.5
                                   (- (array-ref (● later pose) (+ j i))
                                      (array-ref (● now pose) (+ j i)))))
                              ids)
                         (map (lambda (i) (* 2.0 (array-ref old (+ j i)))) ids))))))
(define (contexts (w Walk) (first I64) (i I64) (old (Array F64))) (→ (Array (Array F64)))
  (let* ((k (+ first i)) (speed (speed-at w k)) (offset (travel w first i))
         (p (● (frame-at w k) sites)) (q (● (frame-at w (+ k 1)) sites))
         (root (list (* 5.0 (- (link-x 0) offset)) (* 8.0 (- (link-height 0) (array-ref p 1)))
                     (* 3.0 (- (link-pitch 0) (array-ref p 2)))
                     (* 0.35 (- (pitch-rate) (* 30.0 (- (array-ref q 2) (array-ref p 2)))))
                     (* 1.3 (- (joint-vx 0) speed))
                     (* 1.6 (- (joint-vy 0) (* 30.0 (- (array-ref q 1) (array-ref p 1)))))
                     (- speed 1.1)))
         (legs (array-generate 2 (lambda (s) (leg-context w s k offset old)))))
    (array-generate 2 (lambda (s)
                        (let* ((angle (* (* 2.0 pi)
                                         (+ (phase-at w k)
                                            (* 0.5 (i64->f64 s)))))
                               (stance (if (= s 0) (support-right) (- 1.0 (support-right))))
                               (c (append root
                                          (append
                                           (list (sin angle) (cos angle) (- (* 2.0 stance) 1.0))
                                           (append (array-ref legs s) (array-ref legs (- 1 s)))))))
                          (array-map squash (list->array c)))))))

;; At each preview time take the change in six joint angles, pelvis pitch and height,
;; plus the target forward speed. Finite targets hold their last sample at the boundary.
(define (target-sample (w Walk) (side I64) (k I64) (delay I64)) (→ (Array F64))
  (let* ((now (● (frame-at w k) pose)) (next (● (frame-at w (+ k delay)) pose)))
    (array-generate 9 (lambda (j)
                        (squash (cond ((< j 6) (let ((id (modulo (+ j (* 3 side)) 6)))
                                                 (* 2.5
                                                    (- (array-ref next id) (array-ref now id)))))
                                      ((= j 6) (* 3.0 (- (array-ref next 6) (array-ref now 6))))
                                      ((= j 7) (* 8.0 (- (array-ref next 7) (array-ref now 7))))
                                      (else (- (speed-at w (+ k delay)) 1.1))))))))

;; Only real decisions enter history. A zero presence flag distinguishes the missing prefix at reset.
(define (past-sample (past (List (Array (Array F64)))) (side I64) (delay I64)) (→ (Array F64))
  (if (< (length past) delay) (make-array 49 0.0)
      (array-concatenate (list (make-array 1 1.0) (array-ref (list-ref past (- delay 1)) side)))))

(define (temporal-inputs (w Walk) (k I64) (present (Array (Array F64)))
                         (past (List (Array (Array F64)))) (size I64)) (→ (Array (Array F64)))
                         (if (= size 48) present
                             (array-generate 2 (lambda (s)
                                                 (array-concatenate
                                                  (append (list (array-ref present s)
                                                                (target-sample w s k 8)
                                                                (target-sample w s k 16))
                                                          (if (= size 66) (Nil)
                                                              (map
                                                               (lambda (i) (past-sample past s i))
                                                               (list 1 4 12)))))))))

(record Controller
  ((flow (Option Motor-Flow))
   (aid Assistance)
   (preview I64)))
(define (observation-width (model Controller) (labels I64)) (→ I64)
  (max labels (match (● model flow) ((Some net) (● net channels)) (_ 48))))
(define (observation-prefix (c (Array F64)) (n I64)) (→ (Array F64))
  (if (= (array-length c) n) c (subarray c 0 n)))
(define (predicted-action (model Controller) (observations (Array (Array F64))))
  (→ (Option (Array F64)))
  (match (● model flow)
    ((None) (None))
    ((Some net)
     (Some (array-concatenate
            (map (lambda (c) (flow-action net (observation-prefix c (● net channels))))
                 (array->list observations)))))))
;; The action starts with the six corrections applied for two real ticks. A
;; retained plan also holds its future knots for the next decision.
(record Decision
  ((past (List (Array (Array F64))))
   (action (Array F64))
   (labels (List Action-Row))))
(define (decide (model Controller) (label-width I64) (mix I64) (seed I64)
                (w Walk) (first I64) (i I64) (old (Array F64)) (past (List (Array (Array F64)))))
  (→ Decision)
  (let* ((present (contexts w first i old))
         (size (observation-width model label-width))
         (c (temporal-inputs w (+ first i) present past size))
         (collect (> label-width 0))
         (prediction (predicted-action model c))
         (aid (● model aid))
         (assisted (match aid ((Unassisted) #f) (_ #t)))
         (needs-plan
          (or collect assisted (match prediction ((None) #t) (_ #f))))
         (expert (if needs-plan
                     (plan w
                           first
                           i
                           (● model preview)
                           (match aid
                             ((Retained-Plan _) (shift-knots old (● model preview)))
                             (_ (seed-knots (array-map (lambda (x) (* 0.65 x)) old)
                                            (● model preview))))
                           aid
                           (if assisted prediction (None)))
                     (make-array 6 0.0)))
         (action (match prediction ((None) expert)
                        ((Some p)
                         (if (or assisted
                                 (and collect (< (random-index (+ seed i) 100) mix)))
                             expert
                             p)))))
    (new Decision
      (past (if (= size 213) (Cons present (take past (min 11 (length past)))) past))
      (action action)
      (labels
       (if collect
           (map
            (lambda (j) (new Action-Row (context (observation-prefix (array-ref c j) label-width))
                             (action (subarray expert
                                               (* j 3)
                                               (+ (* j 3) 3)))))
            (iota 2))
           (Nil))))))
;; Both objectives give zero credit for every tick left after a fall.
(enum Return-Objective (Mean-Tracking) (Tail-Tracking))
(define (step-score (objective Return-Objective) (err (Pair F64 F64))) (→ F64)
  (let ((squared (match objective
                   ((Mean-Tracking) (● err first))
                   ((Tail-Tracking) (* (● err second) (● err second))))))
    (/ 1.0 (+ 1.0 (* 60.0 squared)))))

(record Episode
  ((trial Trial)
   (labels (List Action-Row))))
(define (episode (out Output-Port) (trace Bool) (label-width I64) (mix I64) (seed I64)
                 (model Controller) (w Walk) (first I64) (ticks I64) (objective Return-Objective))
  (→ Episode)
  (unless (and (>= first 0) (< first (● w clip frames)) (> ticks 0))
    (panic "invalid trial"))
  (let ((ground (make-array 49 0.0)))
    (reset-walk-at-speed! ground
                          (● w clip)
                          (/ (i64->f64 first) (i64->f64 (● w clip frames)))
                          (speed-at w first))
    (let loop ((i 0)
               (old (make-array 6 0.0))
               (past (ann (Nil) (List (Array (Array F64)))))
               (peak 0.0)
               (score 0.0)
               (examples (ann (Nil) (List Action-Row))))
      (let* ((d (if (= (modulo i 2) 0) (decide model label-width mix seed w first i old past)
                    (new Decision (past past) (action old) (labels (Nil)))))
             (k (+ first i))
             (next (+ i 1))
             (offset (travel w first next)))
        (drive-biped! (motor w k (● d action)))
        (let* ((body (sites))
               (g (● (frame-at w (+ k 1)) sites))
               (err (measure g body offset))
               (worst (max peak (● err second)))
               (fell (fallen? ground))
               (rows (append (● d labels) examples))
               (total (+ score (step-score objective err))))
          (when trace (write-frame out next fell g body offset))
          (if (or fell (= next ticks))
              (let ((r (new Trial (ticks next) (fell fell) (peak worst)
                            (score (/ total (i64->f64 ticks)))
                            (distance (link-x 0)))))
                (end-biped!) (new Episode (trial r) (labels rows)))
              (loop next (● d action) (● d past) worst total rows)))))))
(define (load-model (fs Fs) (s String) (h I64)) (→ Controller)
  (if (string=? s "oracle") (new Controller (flow (None)) (aid (Unassisted)) (preview h))
      (let* ((size (string-length s))
             (mode (if (> size 8) (substring s 0 8) ""))
             (aid (cond ((string=? mode "refine1=") (Retained-Plan 1))
                        ((string=? mode "refine2=") (Retained-Plan 2))
                        ((and (> size 9) (string=? (substring s 0 9) "assisted=")) (Full-Plan))
                        (else (Unassisted))))
             (start (match aid ((Retained-Plan _) 8) ((Full-Plan) 9) (_ 0))))
        (new Controller (flow (Some (decode-walking-flow (read-bytes fs (substring s start size)))))
             (aid aid) (preview h)))))
(define (eval-refs (out Output-Port) (fs Fs) (model Controller) (ticks I64)
                   (refs (List String)) (objective Return-Objective)) (→ Unit)
                   (write-line out
                               "clip\tstart\tticks\tfall\tpeak_m\tdistance_m\texpected_m\tscore")
                   (for-each (lambda (path)
                               (let ((w (walk fs path)))
                                 (for-each (lambda (k)
                                             (let ((r (● (episode out
                                                                  #f
                                                                  0
                                                                  0
                                                                  0
                                                                  model
                                                                  w
                                                                  k
                                                                  ticks
                                                                  objective)
                                                         trial)))
                                               (write-line out
                                                           (string-join
                                                            (list path (show k) (show (● r ticks))
                                                                  (if (● r fell) "1" "0")
                                                                  (f64->string (● r peak))
                                                                  (f64->string (● r distance))
                                                                  (f64->string (* (speed-of w)
                                                                                  (/
                                                                                   (i64->f64 ticks)
                                                                                   30.0)))
                                                                  (f64->string (● r score)))
                                                            "\t"))))
                                           (list 0 (quotient (● w clip frames) 2))))) refs))

;; ---- Closed-loop return optimization ----

(record Start
  ((walk Walk)
   (first I64)))
(define (start-panel (walks (Array Walk)) (seed I64)) (→ (List Start))
  (map (lambda (i) (let* ((s (+ seed (* 19 i)))
                          (w (array-ref walks (random-index s (array-length walks)))))
                     (new Start (walk w) (first (random-index (+ s 1) (● w clip frames))))))
       (iota 5)))

(define (return-of (out Output-Port)
                   (net Motor-Flow)
                   (batch (List Start))
                   (ticks I64)
                   (objective Return-Objective))
  (→ F64)
  (let* ((ctrl (new Controller (flow (Some net)) (aid (Unassisted)) (preview 12)))
         (scores (map (lambda (s)
                        (● (episode out #f 0 0 0 ctrl (● s walk) (● s first) ticks objective)
                           trial
                           score))
                      batch)))
    (match objective
      ((Mean-Tracking) (+ (* 0.65 (/ (fold-left + 0.0 scores) (i64->f64 (length batch))))
                          (* 0.35 (fold-left min 1.0 scores))))
      ((Tail-Tracking)
       (/ (fold-left + 0.0 (take (list-sort (lambda (a b) (< a b)) scores) 2)) 2.0)))))

(define (readout-indices (net Motor-Flow)) (→ (Array I64))
  (let ((n (quotient (array-length (● net readout)) 3)))
    (list->array (concatenate (map (lambda (j)
                                     (map (lambda (i) (+ (* n j) i))
                                          ;; Bias plus torso, support, local ankle and joint error channels.
                                          (append (list 0)
                                                  (append (map (lambda (i) (+ 5 i)) (iota 20))
                                                          (map
                                                           (lambda (i) (+ (+ 5 (● net channels)) i))
                                                           (iota 20))))))
                                   (iota 3))))))

(define (shift-net (net Motor-Flow) (indices (Array I64)) (d (Array F64)) (scale F64))
  (→ Motor-Flow)
  (let ((w (array-copy (● net readout))))
    (for-each (lambda (j) (let ((k (array-ref indices j)))
                            (array-set! w k (+ (array-ref w k) (* scale (array-ref d j))))))
              (iota (array-length indices)))
    (new Motor-Flow (seed (● net seed)) (channels (● net channels)) (hidden (● net hidden))
         (projection (● net projection)) (readout w))))

;; Adjust the endpoint readout along four balance directions. Each pair changes
;; hip or ankle feedback to torso pitch and pitch rate. Context 9 encodes support
;; from -1/sqrt(2) to +1/sqrt(2), so the swing leg gets zero change at full lift.
(define (balance-readout (net Motor-Flow) (gains (List String))) (→ Motor-Flow)
  (unless (= (length gains) 4) (panic "expected four balance gains in hundredths"))
  (let* ((ankle (* 2 (quotient (array-length (● net readout)) 3)))
         ;; Five flow inputs precede the context. Its pitch/rate are at 2 and 3.
         (raw (list->array (list 7 8 (+ ankle 7) (+ ankle 8))))
         (stance (array-map (lambda (i) (+ i (● net channels))) raw))
         (half (list->array (map (lambda (g) (/ (i64->f64 (integer g)) 200.0)) gains))))
    (shift-net net (array-concatenate (list raw stance))
               (array-concatenate (list half (array-map (lambda (v) (* (sqrt 2.0) v)) half))) 1.0)))

;; Label the neural rollout with the planner on exactly the same saved states.
;; Episode prepends each right/left pair. Reversing gives chronological left/right pairs.
(define (audit-actions (out Output-Port) (net Motor-Flow) (w Walk) (first I64) (ticks I64) (h I64))
  (→ Unit)
  (when (and (> (array-length (● w path)) 0) (>= (+ first ticks) (● w clip frames)))
    (panic "trajectory ends before requested ticks"))
  (let* ((model (new Controller (flow (Some net)) (aid (Unassisted)) (preview h)))
         (data (episode out #f (● net channels) 0 0 model w first ticks (Tail-Tracking))))
    (write-line out
                "tick\tleg\tpitch_obs\trate_obs\tsupport_obs\tnet_hip\tnet_knee\tnet_ankle\tplanner_hip\tplanner_knee\tplanner_ankle")
    (let loop ((rows (reverse (● data labels))) (i 0))
      (match rows
        ((Nil) (unit))
        ((Cons row rest)
         (let* ((c (● row context))
                (values (append (list (array-ref c 2) (array-ref c 3) (array-ref c 9))
                                (append (array->list (flow-action net c))
                                        (array->list (● row action))))))
           (write-line out (string-join (append (list (show (* 2 (quotient i 2)))
                                                      (if (= (modulo i 2) 0) "left" "right"))
                                                (map f64->string values)) "\t"))
           (loop rest (+ i 1))))))))

;; Compare mirrored changes on identical starting states. Keep the best sampled
;; readout or the estimated return-gradient update only if it wins that batch.
(define (update-return (out Output-Port)
                       (net Motor-Flow)
                       (walks (Array Walk))
                       (round I64)
                       (seed I64) (objective Return-Objective))
  (→ Motor-Flow)
  (let* ((s (+ seed (* round 100003))) (batch (start-panel walks s))
         (ticks (match objective ((Mean-Tracking) (min 120 (+ 45 (* 2 round))))
                       ((Tail-Tracking) (min 240 (+ 90 (* 2 round)))))) (idx (readout-indices net))
                       (n (array-length idx)) (radius (if (< round 24) 0.06 0.035))
                       (base (return-of out net batch ticks objective)))
    (let loop ((k 0) (sum (make-array n 0.0)) (best net) (score base))
      (if (= k 6)
          (let* ((norm (sqrt (+ 1e-10 (/ (inner sum sum) (i64->f64 n)))))
                 (step (shift-net net idx sum (/ (* 0.75 radius) norm))))
            (if (> (return-of out step batch ticks objective) score) step best))
          (let* ((direction (array-generate n (lambda (j)
                                                (if (= 0 (random-index (+ (+ s (* k 4177)) j) 2))
                                                    -1.0
                                                    1.0))))
                 (plus (shift-net net idx direction radius))
                 (minus (shift-net net idx direction (- 0.0 radius)))
                 (p (return-of out plus batch ticks objective))
                 (m (return-of out minus batch ticks objective))
                 (new-sum (array-generate n (lambda (j)
                                              (+ (array-ref sum j)
                                                 (* (- p m) (array-ref direction j)))))))
            (cond ((and (> p score) (> p m)) (loop (+ k 1) new-sum plus p))
                  ((> m score) (loop (+ k 1) new-sum minus m))
                  (else (loop (+ k 1) new-sum best score))))))))

(define (improve (fs Fs) (out Output-Port) (panel String) (source String) (dest String)
                 (first I64) (last I64) (seed I64) (objective Return-Objective)) (→ Unit)
                 (let* ((index (decode-training-rows
                                (read-bytes fs (string-append panel "/training.rows"))))
                        (walks (array-generate (● index count) (lambda (i)
                                                                 (walk fs
                                                                       (string-append panel
                                                                                      "/cycles/"
                                                                                      (reference-name
                                                                                       index
                                                                                       i))))))
                        (net (decode-walking-flow (read-bytes fs source))))
                   (unless (and (>= first 0) (>= last first))
                     (panic "invalid return optimization rounds"))
                   (let loop ((k first) (model net))
                     (if (= k last) (write-bytes fs dest (serialize model))
                         (loop (+ k 1) (update-return out model walks k seed objective))))))

(define (label-source (bytes Bytes)) (→ Walk)
  (if (and (>= (array-length bytes) 4) (= (u32 bytes 0) 827609175))
      (finite-walk bytes) (cyclic-walk bytes)))

;; Every finite training window has real samples through the last planner and policy previews,
;; including the following sample needed to estimate forward speed. Cycles may wrap.
(define (label-start (w Walk) (ticks I64) (future I64) (seed I64)) (→ I64)
  (let ((n (● w clip frames)))
    (if (= (array-length (● w path)) 0) (random-index seed n)
        (let* ((last-decision (* 2 (quotient (- ticks 1) 2)))
               (last-sample (max ticks (+ last-decision future)))
               (starts (- n last-sample)))
          (unless (> starts 0) (panic "trajectory ends before the training window and its preview"))
          (random-index seed starts)))))

(define (collect-rows! (fs Fs) (out Output-Port) (h I64) (label-width I64) (args (List String)))
  (→ Unit)
  (match args
    ((Cons model (Cons length (Cons seed-text (Cons mix (Cons dest refs)))))
     (let* ((m (load-model fs model h))
            (future (max (+ h 1) (if (> (observation-width m label-width) 48) 17 5)))
            (ticks (integer length))
            (seed (integer seed-text))
            (percent (integer mix)))
       (unless (> ticks 0) (panic "training takes positive ticks"))
       (unless (and (>= percent 0) (<= percent 100)) (panic "expert share must be 0 to 100"))
       (let loop ((paths refs) (i 0) (rows (ann (Nil) (List Action-Row))))
         (match paths
           ((Nil) (write-bytes fs dest (serialize (new Training-Data (rows rows)))))
           ((Cons path rest) (let* ((w (label-source (read-bytes fs path))) (s (+ seed (* i 91)))
                                    (r (episode out
                                                #f
                                                label-width
                                                percent
                                                s
                                                m
                                                w
                                                (label-start w ticks future s)
                                                ticks (Mean-Tracking))))
                               (loop rest (+ i 1) (append (● r labels) rows))))))))
    (_ (panic "expected MODEL TICKS SEED EXPERT_PERCENT DEST REFS..."))))

;; ---- Single-reference on-policy experiment ----

(enum Actuation (Joint-Torque) (Joint-Angle) (Residual-Angle) (Reference-Motor))
(define (actuation (s String)) (→ Actuation)
  (cond ((string=? s "torque") (Joint-Torque)) ((string=? s "angle") (Joint-Angle))
        ((string=? s "residual") (Residual-Angle))
        ((string=? s "reference") (Reference-Motor))
        (else (panic "unknown actuation"))))
(define (apply-single! (mode Actuation) (w Walk) (k I64) (a (Array F64))) (→ Unit)
  (define (fraction (j I64)) (→ F64) (/ (limit (array-ref a j) -0.85 0.85) 0.85))
  (match mode
    ((Joint-Torque)
     (torque-biped! (array-generate 6 (lambda (j)
                                        (* (fraction j)
                                           (case (modulo j 3)
                                             ((0) 160.0)
                                             ((1) 125.0)
                                             (else 90.0)))))))
    ((Joint-Angle)
     (drive-biped! (array-generate 6 (lambda (j)
                                       (let ((u (fraction j)))
                                         (* (abs u) (bounded-motor j (if (< u 0.0) -4.0 4.0))))))))
    ((Residual-Angle)
     (let ((pose (● (frame-at w (+ k 1)) pose)))
       (drive-biped! (array-generate 6 (lambda (j)
                                         (bounded-motor j
                                                        (+ (array-ref pose j) (array-ref a j))))))))
    ((Reference-Motor) (drive-biped! (motor w k (make-array 6 0.0))))))

(define (uniform-open (seed I64))
  (→ F64)
  (/ (+ 0.5 (i64->f64 (random-index seed 16777216))) 16777216.0))
(define (explore (mean (Array F64)) (seed I64)) (→ (Array F64))
  (array-generate 6 (lambda (j)
                      (let ((s (+ seed (* 2 j))))
                        (+ (array-ref mean j) (* exploration-sd
                                                 (* (sqrt (* -2.0 (log (uniform-open s))))
                                                    (cos
                                                     (* (* 2.0 pi) (uniform-open (+ s 1)))))))))))

(record Motor-Step
  ((reward F64)
   (ended Bool)))
(define (execute-single! (out Output-Port) (trace Bool) (mode Actuation) (ground (Array F64))
                         (w Walk) (first I64) (i I64) (action (Array F64))) (→ Motor-Step)
                         (apply-single! mode w (+ first i) action)
                         (let* ((tick (+ i 1)) (goal (● (frame-at w (+ first tick)) sites))
                                (body (sites))
                                (dx (travel w first tick))
                                (err (measure goal body dx))
                                (fell (fallen? ground)))
                           (when trace (write-frame out tick fell goal body dx))
                           (new Motor-Step (reward (step-score (Tail-Tracking) err)) (ended fell))))

(define (single-episode (out Output-Port) (trace Bool) (mode Actuation) (net Motor-Flow)
                        (w Walk) (first I64) (ticks I64) (seed I64)) (→ (List Policy-Sample))
                        (unless (and (= (● net channels) 66)
                                     (>= first 0)
                                     (> ticks 0)
                                     (= (modulo ticks 2) 0)
                                     (< (+ (+ first ticks) 16) (● w clip frames)))
                          (panic
                           "expected a 66-input policy and a complete finite reference with preview"))
                        (let ((ground (make-array 49 0.0)))
                          (reset-walk-at-speed! ground
                                                (● w clip)
                                                (/ (i64->f64 first) (i64->f64 (● w clip frames)))
                                                (speed-at w first))
                          (let loop ((i 0)
                                     (old (make-array 6 0.0))
                                     (rows (ann (Nil) (List Policy-Sample))))
                            (let* ((c (temporal-inputs w
                                                       (+ first i)
                                                       (contexts w first i old)
                                                       (Nil)
                                                       66))
                                   (mean
                                    (array-concatenate (map (lambda (ctx) (flow-action net ctx))
                                                            (array->list c))))
                                   (raw (if trace mean (explore mean (+ seed (* 17 i)))))
                                   (a (array-map (lambda (x) (limit x -0.85 0.85)) raw))
                                   (one (execute-single! out trace mode ground w first i a))
                                   (two (if (● one ended)
                                            one
                                            (execute-single! out
                                                             trace
                                                             mode
                                                             ground
                                                             w
                                                             first
                                                             (+ i 1)
                                                             a)))
                                   (reward (+ (● one reward) (if (● one ended) 0.0 (● two reward))))
                                   (next (if trace
                                             rows
                                             (Cons (new Policy-Sample
                                                     (observations
                                                      (array-concatenate (array->list c)))
                                                     (raw raw) (mean mean) (advantage reward))
                                                   rows))))
                              (if (or (● two ended) (= (+ i 2) ticks)) (begin (end-biped!) next)
                                  (loop (+ i 2) a next))))))

;; Rows arrive latest first. Replace each reward with its discounted return to go.
(define (returns (rows (List Policy-Sample))) (→ (Array Policy-Sample))
  (let loop ((left rows) (future 0.0) (ordered (ann (Nil) (List Policy-Sample))))
    (match left ((Nil) (list->array ordered))
           ((Cons r rest) (let ((value (+ (● r advantage) (* 0.98 future))))
                            (set! (● r advantage) value)
                            (loop rest value (Cons r ordered)))))))

;; Other independently sampled episodes from this reset supply the baseline.
;; A trajectory that has already fallen has zero remaining return at that time.
(define (group-advantages! (batch (Array (Array Policy-Sample))) (steps I64))
  (→ (List Policy-Sample))
  (let ((sums (make-array steps 0.0)) (others (i64->f64 (- (array-length batch) 1))))
    (for-each (lambda (ep) (for-each (lambda (t)
                                       (array-set! sums
                                                   t
                                                   (+ (array-ref sums t)
                                                      (● (array-ref ep t) advantage))))
                                     (iota (array-length ep))))
              (array->list batch))
    (for-each (lambda (ep) (for-each (lambda (t)
                                       (let* ((row (array-ref ep t)) (g (● row advantage)))
                                         (set! (● row advantage)
                                               (- g (/ (- (array-ref sums t) g) others)))))
                                     (iota (array-length ep))))
              (array->list batch))
    (concatenate (map array->list (array->list batch)))))

(define (sample-single (out Output-Port)
                       (mode Actuation)
                       (net Motor-Flow)
                       (walks (Array Walk))
                       (ticks I64)
                       (groups I64) (copies I64) (seed I64)) (→ Policy-Batch)
                       (unless (and (> groups 0)
                                    (> copies 1)
                                    (> ticks 0)
                                    (> (array-length walks) 0))
                         (panic "invalid rollout group or finite horizon"))
                       (match mode
                         ((Reference-Motor) (panic "reference motors cannot collect policy data"))
                         (_ (unit)))
                       (define (group (g I64)) (→ (List Policy-Sample))
                         (let* ((w (array-ref walks (modulo g (array-length walks))))
                                (s (random-value (make-random (+ seed g))))
                                (first (random-index s (- (● w clip frames) (+ ticks 16)))))
                           (group-advantages! (array-generate copies (lambda (j)
                                                                       (returns (single-episode out
                                                                                                #f
                                                                                                mode
                                                                                                net
                                                                                                w
                                                                                                first
                                                                                                ticks
                                                                                                (random-value
                                                                                                 (make-random
                                                                                                  (+
                                                                                                   s
                                                                                                   j)))))))
                                              (quotient ticks 2))))
                       (new Policy-Batch
                         (actor net)
                         (samples (concatenate (map group (iota groups))))))

;; ---- Single-clip feedback experiment ----

;; World-space sole clearance of a rounded foot on this level floor.
(define (sole (sites (Array F64)) (link I64)) (→ F64)
  (let* ((i (* 3 link)) (a (array-ref sites (+ i 2))) (s (sin a)))
    (- (+ (array-ref sites (+ i 1)) (* 0.047 s))
       (+ (* 0.104 (abs s)) (+ (* 0.043 (cos a)) 0.012)))))

(define (feedback-readout (weights (Array F64)) (joint I64) (features (Array F64))) (→ F64)
  (let ((hidden (array-generate 9 (lambda (i)
                                    (+ (array-ref features i)
                                       (squash (dot weights (+ 27 (* 9 i)) features)))))))
    (dot weights (* 9 joint) hidden)))

;; The two legs share nine residual hidden units and a readout per joint type.
;; A constant input supplies the biases. Only the 30 Hz actor drives the motors.
(define (feedback-action (weights (Array F64)) (w Walk) (first I64) (k I64)) (→ (Array F64))
  (let* ((pose (● (frame-at w k) pose)) (goal (● (frame-at w (+ k 1)) pose))
         (at (● (frame-at w k) sites)) (ahead (● (frame-at w (+ k 3)) sites))
         (x (travel w first (- k first))) (error (squash (* 4.0 (- (link-x 0) x))))
         (pitch (squash (* 3.0 (- (link-pitch 0) (array-ref pose 6)))))
         (spin
          (squash (* 0.35 (- (pitch-rate) (* 30.0 (- (array-ref goal 6) (array-ref pose 6)))))))
         (speed (squash (- (joint-vx 0) (speed-at w k)))))
    (array-generate 6 (lambda (j)
                        (let* ((foot (if (< j 3) 3 6))
                               (swing (limit (* 50.0 (sole ahead foot)) 0.0 1.0))
                               (rate (squash (* 3.0 (- (array-ref goal j) (array-ref pose j)))))
                               (offset
                                (squash (* 6.0 (- (link-x foot) (+ x (array-ref at (* 3 foot)))))))
                               (features (list->array (list 1.0
                                                            pitch
                                                            spin
                                                            error
                                                            speed
                                                            rate
                                                            swing
                                                            offset
                                                            (* swing error)))))
                          (bounded-motor j
                                         (+ (array-ref goal j)
                                            (feedback-readout weights (modulo j 3) features))))))))

(define (squared (x F64)) (→ F64) (* x x))
(define (sole-loss (goal (Array F64)) (body (Array F64)) (foot I64)) (→ F64)
  (+ (* 2.0 (squared (- (sole body foot) (sole goal foot))))
     (* 0.04 (squared (- (array-ref body (+ (* 3 foot) 2)) (array-ref goal (+ (* 3 foot) 2)))))))

(define (feedback-reward (goal (Array F64)) (body (Array F64)) (offset F64)) (→ F64)
  (let* ((peak (● (measure goal body offset) second))
         (trunk (squared (- (array-ref body 2) (array-ref goal 2))))
         (loss
          (+ (+ (squared peak) (* 0.3 trunk)) (+ (sole-loss goal body 3) (sole-loss goal body 6)))))
    (/ 1.0 (+ 1.0 (* 60.0 loss)))))

(define (first-step-rollout (out Output-Port) (trace Bool) (weights (Array F64))
                            (w Walk) (first I64) (ticks I64)) (→ F64)
                            (unless (and (= (array-length weights) 108) (>= first 0) (> ticks 0)
                                         (< (+ first ticks) (● w clip frames)))
                              (panic "invalid feedback rollout"))
                            (let ((floor (make-array 49 0.0)))
                              (reset-hinged-walk-at-speed! floor
                                                           (● w clip)
                                                           (/ (i64->f64 first)
                                                              (i64->f64 (● w clip frames)))
                                                           (speed-at w first))
                              (let loop ((i 0) (value 0.0))
                                (drive-biped! (feedback-action weights w first (+ first i)))
                                (let* ((tick (+ i 1)) (goal (● (frame-at w (+ first tick)) sites))
                                       (body (sites))
                                       (offset (travel w first tick))
                                       (fell (fallen? floor))
                                       (score (+ value (feedback-reward goal body offset))))
                                  (when trace
                                    (write-frame out tick fell goal body offset)
                                    (write-line out
                                                (string-join (list "contact"
                                                                   (show tick)
                                                                   (f64->string (ground-impulse 3))
                                                                   (f64->string (ground-impulse 6)))
                                                             "\t")))
                                  (if (or fell (= tick ticks)) (begin (end-biped!) score)
                                      (loop tick score))))))

(define (feedback-weights (fs Fs) (path String)) (→ (Array F64))
  (cond ((string=? path "zero") (make-array 108 0.0))
        ((string=? path "fresh")
         (array-generate 108 (lambda (j) (if (and (< j 27) (= (modulo j 9) 5)) 0.45 0.0))))
        (else (deserialize (read-bytes fs path)))))

(define (mutation (w (Array F64)) (active I64) (seed I64) (scale F64)) (→ (Array F64))
  (array-generate (array-length w) (lambda (j)
                                     (let* ((s (+ seed (* 2 j)))
                                            (z (* (sqrt (* -2.0 (log (uniform-open s))))
                                                  (cos (* (* 2.0 pi) (uniform-open (+ s 1)))))))
                                       (if (< j active)
                                           (+ (array-ref w j) (* scale z))
                                           (array-ref w j))))))

;; Select each generation on complete unassisted rollouts from the same reset.
(define (fit-first-step (fs Fs) (out Output-Port) (w Walk) (weights (Array F64)) (ticks I64)
                        (seed I64) (first I64) (count I64) (active I64) (dest String)) (→ Unit)
                        (define (score (candidate (Array F64))) (→ F64)
                          (first-step-rollout out #f candidate w 0 ticks))
                        (unless (and (>= first 0) (> count 0)) (panic "invalid generation range"))
                        (let generation ((g first) (base weights) (value (score weights)))
                          (if (= g (+ first count)) (write-bytes fs dest (serialize base))
                              (let candidates ((i 0) (best base) (v value))
                                (if (= i 18)
                                    (begin
                                      (write-line out
                                                  (string-join (list (show (+ g 1)) (f64->string v))
                                                               "\t"))
                                      (generation (+ g 1) best v))
                                    (let* ((s (+ seed (+ (* g 104729) (* i 373))))
                                           (step (* 0.16
                                                    (case (modulo g 3)
                                                      ((0) 1.0)
                                                      ((1) 0.4)
                                                      (else 0.12))))
                                           (candidate (mutation base active s step))
                                           (v2 (score candidate)))
                                      (if (> v2 v) (candidates (+ i 1) candidate v2)
                                          (candidates (+ i 1) best v))))))))

(define (run (args (List String)) (fs Fs) (out Output-Port) (h I64)) (→ Unit)
  (unless (> h 2) (panic "motor preview needs at least three ticks"))
  (match args
    ((Cons "first-step-trace" (Cons ref (Cons model (Cons first (Cons ticks (Nil))))))
     (write-line out "tick\tfallen\tlink\tgoal_x\tgoal_y\tgoal_pitch\tx\ty\tpitch")
     (first-step-rollout out #t (feedback-weights fs model) (finite-walk (read-bytes fs ref))
                         (integer first) (integer ticks))
     (unit))
    ((Cons "first-step-fit"
           (Cons ref
                 (Cons model
                       (Cons ticks
                             (Cons seed (Cons first (Cons count (Cons mode (Cons dest (Nil))))))))))
     (fit-first-step fs out (finite-walk (read-bytes fs ref)) (feedback-weights fs model)
                     (integer ticks) (integer seed) (integer first) (integer count)
                     (cond ((string=? mode "network") 108) ((string=? mode "readout") 27)
                           (else (panic "expected network or readout"))) dest))
    ((Cons "single-init" (Cons seed (Cons dest (Nil))))
     (write-bytes fs dest (serialize (empty-flow 66 96 (integer seed)))))
    ((Cons "single-trace" (Cons mode (Cons model (Cons ref (Cons first (Cons ticks (Nil)))))))
     (write-line out "tick\tfallen\tlink\tgoal_x\tgoal_y\tgoal_pitch\tx\ty\tpitch")
     (single-episode out #t (actuation mode) (decode-walking-flow (read-bytes fs model))
                     (finite-walk (read-bytes fs ref)) (integer first) (integer ticks) 0)
     (unit))
    ((Cons "single-panel" (Cons mode (Cons model (Cons ticks refs))))
     (let ((net (decode-walking-flow (read-bytes fs model))) (a (actuation mode)))
       (for-each (lambda (ref)
                   (let ((w (finite-walk (read-bytes fs ref))))
                     (for-each (lambda (first)
                                 (write-line out (string-append "TRIAL " (show first)))
                                 (write-line out
                                             "tick\tfallen\tlink\tgoal_x\tgoal_y\tgoal_pitch\tx\ty\tpitch")
                                 (single-episode out #t a net w first (integer ticks) 0)
                                 (unit))
                               (list 0 12 24))))
                 refs)))
    ((Cons "single-sample"
           (Cons mode
                 (Cons model
                       (Cons ref
                             (Cons ticks
                                   (Cons groups (Cons copies (Cons seed (Cons dest refs)))))))))
     (let ((batch (sample-single out (actuation mode) (decode-walking-flow (read-bytes fs model))
                                 (list->array
                                  (map (lambda (path) (finite-walk (read-bytes fs path)))
                                       (Cons ref refs)))
                                 (integer ticks)
                                 (integer groups)
                                 (integer copies)
                                 (integer seed))))
       (write-bytes fs dest (serialize batch)) (write-line out (show (length (● batch samples))))))
    ((Cons "improve" (Cons panel (Cons source (Cons dest (Cons first (Cons last (Cons s (Nil))))))))
     (improve fs out panel source dest (integer first) (integer last) (integer s) (Mean-Tracking)))
    ((Cons "improve-tail"
           (Cons panel (Cons source (Cons dest (Cons first (Cons last (Cons s (Nil))))))))
     (improve fs out panel source dest (integer first) (integer last) (integer s) (Tail-Tracking)))
    ((Cons "trace-path" (Cons model (Cons ref (Cons length (Nil)))))
     (let ((w (finite-walk (read-bytes fs ref))) (n (integer length)))
       (unless (and (> n 0) (< n (● w clip frames)))
         (panic "trajectory ends before requested ticks"))
       (write-line out "tick\tfallen\tlink\tgoal_x\tgoal_y\tgoal_pitch\tx\ty\tpitch")
       (episode out #t 0 0 0 (load-model fs model h) w 0 n (Mean-Tracking)) (unit)))
    ((Cons "trace" (Cons model (Cons ref (Cons first (Cons ticks (Nil))))))
     (write-line out "tick\tfallen\tlink\tgoal_x\tgoal_y\tgoal_pitch\tx\ty\tpitch")
     (episode out
              #t
              0
              0
              0
              (load-model fs model h)
              (walk fs ref)
              (integer first)
              (integer ticks)
              (Mean-Tracking))
     (unit))
    ((Cons "eval" (Cons model (Cons ticks refs)))
     (eval-refs out fs (load-model fs model h) (integer ticks) refs (Mean-Tracking)))
    ((Cons "eval-tail" (Cons model (Cons ticks refs)))
     (eval-refs out fs (load-model fs model h) (integer ticks) refs (Tail-Tracking)))
    ((Cons "collect" args) (collect-rows! fs out h 48 args))
    ((Cons "collect-temporal" args) (collect-rows! fs out h 213 args))
    ((Cons "audit-actions" (Cons model (Cons ref (Cons first (Cons ticks (Nil))))))
     (audit-actions out
                    (decode-walking-flow (read-bytes fs model))
                    (label-source (read-bytes fs ref))
                    (integer first) (integer ticks) h))
    ((Cons "balance-readout" (Cons model (Cons dest gains)))
     (write-bytes fs
                  dest
                  (serialize (balance-readout (decode-walking-flow (read-bytes fs model)) gains))))
    ((Cons "lift" (Cons source (Cons dest (Cons width (Nil)))))
     (write-bytes fs
                  dest
                  (serialize (extend-walking-flow (decode-walking-flow (read-bytes fs source))
                                                  (integer width)))))
    ((Cons "fit" (Cons width (Cons seed (Cons dest paths))))
     (let* ((files (list->array paths)) (net (empty-flow channels (integer width) (integer seed)))
            (trained (fit-flow net
                               (array-length files)
                               (lambda (i) (deserialize (read-bytes fs (array-ref files i)))))))
       (write-bytes fs dest (serialize trained))))
    (_
     (panic
      "expected eval|eval-tail MODEL TICKS REFS... (MODEL can be a checkpoint, oracle, assisted=FILE, refine1=FILE or refine2=FILE), trace MODEL REF START TICKS, collect|collect-temporal MODEL TICKS SEED EXPERT_PERCENT DEST REFS..., audit-actions MODEL REF FIRST TICKS, balance-readout MODEL DEST HIP_P HIP_D ANKLE_P ANKLE_D, fit WIDTH SEED DEST LABELS..., lift MODEL DEST CHANNELS, or improve|improve-tail PANEL MODEL DEST FIRST LAST SEED"))))

(define (main (args Arguments) (fs Fs) (out Output-Port)) (→ Unit)
  (match (list-tail (command-line args) 1)
    ((Cons "--preview" (Cons value rest)) (run rest fs out (integer value)))
    (rest (run rest fs out 12))))
