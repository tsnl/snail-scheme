;; One-tick on-policy experiment in the sagittal biped. All four actions start
;; from the same reference frame. Their measured rewards supply the advantages.
(import
 (snail core base)
 (snail core io)
 (snail core table)
 (only (snail shell math) pi sin cos exp log atan2)
 (snail shell random)
 (snail shell resource)
 (snail shell wire)
 (snail shell game biped)
 (only (snail shell tensor) View Float param fill sum shape-of element-count equal-lists?)
 (snail shell tensor eval)
 (snail shell tensor grad)
 (apps iygtw walking flow)
 (apps iygtw walking reference)
 (apps iygtw walking training-rows)
 (only (apps iygtw walk) reset-walk! fallen?))

;; ---- Sampling and physics ----

(define draws (→ I64) 4)
(define (uniform (seed I64)) (→ F64)
  (/ (+ 0.5 (i64->f64 (random-below (make-random seed) 16777216))) 16777216.0))
(define (normal (seed I64)) (→ F64)
  (* (sqrt (* -2.0 (log (uniform seed)))) (cos (* (* 2.0 pi) (uniform (+ seed 1))))))

;; X and height in metres, pitch in radians. A reference reset also uses
;; Rapier's forward kinematics, with the root translated along its stride.
(define (links (offset F64)) (→ (Array F64))
  (array-generate 21 (lambda (i)
                       (let ((j (quotient i 3)))
                         (case (modulo i 3)
                           ((0) (+ offset (link-x j)))
                           ((1) (link-height j))
                           (else (link-pitch j)))))))

(define (reference-links (clip Stride) (phase F64) (offset F64)) (→ (Array F64))
  (reset-walk! (make-array 49 0.0) clip phase)
  (let ((sites (links offset))) (end-biped!) sites))

(record Task
  ((phase F64)
   (context (Array F64))
   (goal (Array F64))))

(define (context-tokens (now (Array F64)) (goal (Array F64))) (→ (Array F64))
  (array-generate 42 (lambda (i)
                       (array-ref (if (< (modulo i 6) 3) now goal)
                                  (+ (* 3 (quotient i 6)) (modulo i 3))))))

(define (task-at (clip Stride) (frame I64)) (→ Task)
  (let* ((phase (/ (i64->f64 frame) (i64->f64 (● clip frames))))
         (dt (/ 1.0 (* 30.0 (● clip duration))))
         (now (reference-links clip phase 0.0))
         (goal (reference-links clip (+ phase dt) (* dt (● clip length)))))
    (new Task (phase phase) (context (context-tokens now goal)) (goal goal))))

;; Each leg has three torque-limited position motors. This affine map stays
;; within the rig's angular stops. Preserve the raw sample for the flow loss.
(define (motor-angle (i I64) (raw F64)) (→ F64)
  (let ((u (min 1.0 (max -1.0 raw))))
    (case (modulo i 3) ((0) (* 1.2 u)) ((1) (* 1.2 (- u 1.0))) (else (* 0.8 u)))))

(record Outcome
  ((reward F64)
   (worst-site F64)
   (worst-angle F64)))
(define (stepped-links (clip Stride) (task Task) (actions (Array F64)) (start I64)) (→ (Array F64))
  (reset-walk! (make-array 49 0.0) clip (● task phase))
  (drive-biped! (array-generate 6 (lambda (j) (motor-angle j (array-ref actions (+ start j))))))
  (let ((sites (links 0.0))) (end-biped!) sites))

(define (outcome (clip Stride) (task Task) (actions (Array F64)) (start I64)) (→ Outcome)
  (let ((sites (stepped-links clip task actions start)) (goal (● task goal)))
    (define (error-at (k I64)) (→ F64) (- (array-ref sites k) (array-ref goal k)))
    (let loop ((j 0) (cost 0.0) (site 0.0) (angle 0.0))
      (if (= j 7)
          (new Outcome (reward (exp (/ (- 0.0 cost) 7.0))) (worst-site site) (worst-angle angle))
          (let* ((i (* 3 j)) (dx (error-at i)) (dy (error-at (+ i 1)))
                 (dist2 (+ (* dx dx) (* dy dy))) (diff (error-at (+ i 2)))
                 (r (atan2 (sin diff) (cos diff))))
            (loop (+ j 1) (+ cost (+ (/ dist2 0.0016) (/ (* r r) 0.0625)))
                  (max site (sqrt dist2)) (max angle (abs r))))))))

;; ---- Flow policy optimization ----

(record Policy
  ((velocity View)
   (error View)
   (weights (List (Pair String View)))
   (gradients (List View))))

(define (policy) (→ Policy)
  (let* ((model (flow-actor 8 2 1)) (ctx (param "ctx" (list draws 7 6) (Float)))
         (mask (fill 1.0 (list draws 7 1) (Float))) (x (param "x" (list draws 2 3) (Float)))
         (time (param "t" (list draws 1 1) (Float))) (a (param "action" (shape-of x) (Float)))
         (velocity (flow-velocity model ctx mask x time))
         (error (sum (flow-errors model ctx mask x a time) (list 1 2)))
         (loss (flow-policy-loss (param "old" (shape-of error) (Float)) error
                                 (param "adv" (shape-of error) (Float)) 0.2))
         (ws (flow-parameters loss)))
    (new Policy (velocity velocity) (error error) (weights ws)
         (gradients (grad loss (map (lambda (p) (● p second)) ws))))))

(define (initial (p Policy) (seed I64)) (→ (Table (Array F64)))
  (let loop ((ws (● p weights)) (i seed) (inputs (empty-table)))
    (match ws
      ((Nil) inputs)
      ((Cons w rest)
       (let* ((n (element-count (● w second))) (scale (/ 0.5 (sqrt 8.0)))
              (buf (array-generate n (lambda (j) (* scale (normal (+ i (* 2 j))))))))
         (loop rest (+ i (* 2 n)) (table-set inputs (● w first) buf)))))))

(define (evaluate-one (v View) (inputs (Table (Array F64)))) (→ (Array F64))
  (list-ref (evaluate (list v) inputs) 0))

;; Evaluate the same field eight times. Materializing each point bounds memory
;; during rollout. The optimizer only differentiates through the CFM objective.
(define (sample (p Policy) (inputs (Table (Array F64))) (seed I64)) (→ (Array F64))
  (let loop ((i 0) (x (array-generate (* draws 6) (lambda (j) (normal (+ seed (* j 2)))))))
    (if (= i 8) x
        (let* ((t (make-array draws (/ (i64->f64 i) 8.0)))
               (v (evaluate-one (● p velocity) (table-set (table-set inputs "x" x) "t" t))))
          (loop (+ i 1) (array-generate (array-length x)
                                        (lambda (j)
                                          (+ (array-ref x j) (/ (array-ref v j) 8.0)))))))))

(define (condition (weights (Table (Array F64))) (tokens (Array F64))) (→ (Table (Array F64)))
  (table-set weights "ctx" (array-concatenate (map (lambda (_) tokens) (iota draws)))))

(define (advantages (trials (List Outcome))) (→ (Array F64))
  (let ((total (fold-left (lambda (s r) (+ s (● r reward))) 0.0 trials)))
    (list->array (map (lambda (r) (/ (- (* (i64->f64 draws) (● r reward)) total)
                                     (i64->f64 (- draws 1)))) trials))))

(define (update (p Policy) (inputs (Table (Array F64)))) (→ (Table (Array F64)))
  (let ((gs (evaluate (● p gradients) inputs)))
    (fold-left
     (lambda (acc pair)
       (let* ((name (● pair first first)) (g (● pair second))
              (w (match (table-ref inputs name) ((Some data) data) (_ (panic name)))))
         (table-set acc name (array-generate (array-length w)
                                             (lambda (i)
                                               (- (array-ref w i) (* 0.002 (array-ref g i))))))))
     inputs (zip (● p weights) gs))))

(define (round-of-training (p Policy) (weights (Table (Array F64))) (clip Stride) (seed I64))
  (→ (Table (Array F64)))
  (let* ((frames (filter (lambda (i) (not (= (modulo i 4) 0))) (iota (● clip frames))))
         (task (task-at clip (list-ref frames (random-below (make-random seed) (length frames)))))
         (inputs (condition weights (● task context))) (actions (sample p inputs (+ seed 10)))
         (rows (map (lambda (j) (outcome clip task actions (* j 6))) (iota draws)))
         (noise (array-generate (* draws 6) (lambda (k) (normal (+ (+ seed 100) (* k 2))))))
         (times (array-generate draws (lambda (j) (uniform (+ (+ seed 200) j)))))
         (batch (table-set (table-set (table-set inputs "x" noise) "t" times) "action" actions))
         (frozen (table-set (table-set batch "adv" (advantages rows)) "old"
                            (evaluate-one (● p error) batch))))
    (update p (update p frozen))))

(define (report (out Output-Port) (p Policy) (weights (Table (Array F64))) (clip Stride) (step I64))
  (→ Unit)
  (for-each
   (lambda (frame)
     (let* ((task (task-at clip frame))
            (raw (sample p (condition weights (● task context)) (+ 7865000 frame)))
            (trials (map (lambda (j) (outcome clip task raw (* 6 j))) (iota draws))))
       (write-line out
                   (string-join (list (show step) (show frame)
                                      (f64->string
                                       (fold-left (lambda (m r) (max m (● r worst-site)))
                                                  0.0
                                                  trials))
                                      (f64->string
                                       (fold-left (lambda (m r) (max m (● r worst-angle)))
                                                  0.0
                                                  trials)))
                                "\t"))))
   (filter (lambda (i) (= (modulo i 4) 0)) (iota (● clip frames)))))

(define (write-links (out Output-Port) (prefix String) (goal (Array F64)) (sites (Array F64)))
  (→ Unit)
  (for-each
   (lambda (link)
     (let* ((lo (* 3 link)) (hi (+ lo 3))
            (values
             (append (array->list (subarray goal lo hi)) (array->list (subarray sites lo hi)))))
       (write-line out
                   (string-join (append (list prefix (show link)) (map f64->string values)) "\t"))))
   (iota 7)))

(define (replay (out Output-Port) (p Policy) (w (Table (Array F64))) (clip Stride) (frame I64))
  (→ Unit)
  (unless (and (>= frame 0) (< frame (● clip frames))) (panic "expected a reference frame"))
  (let* ((task (task-at clip frame))
         (raw (sample p (condition w (● task context)) (+ 7865000 frame))))
    (write-line out "draw\tlink\tgoal_x\tgoal_y\tgoal_pitch\tx\ty\tpitch")
    (for-each
     (lambda (j) (write-links out (show j) (● task goal) (stepped-links clip task raw (* 6 j))))
     (iota draws))))

;; ---- Closed-loop evaluation ----

;; Prepare world-space targets before starting the live trial. Reading a
;; reference rig uses the same single Rapier instance and resets its contacts.
(define (targets (clip Stride) (phase F64) (ticks I64)) (→ (List (Array F64)))
  (let ((dt (/ 1.0 (* 30.0 (● clip duration)))))
    (map (lambda (i)
           (let ((advance (* (i64->f64 (+ i 1)) dt)))
             (reference-links clip (+ phase advance) (* advance (● clip length)))))
         (iota ticks))))

(define (rollout (out Output-Port) (p Policy) (w (Table (Array F64))) (clip Stride)
                 (frame I64) (draw I64) (ticks I64) (reference-motors Bool)) (→ Unit)
                 (unless (and (>= frame 0)
                              (< frame (● clip frames))
                              (>= draw 0)
                              (< draw draws)
                              (> ticks 0))
                   (panic "expected a valid reference frame, draw and positive horizon"))
                 (let* ((phase (/ (i64->f64 frame) (i64->f64 (● clip frames))))
                        (goals (targets clip phase ticks)) (ground (make-array 49 0.0)))
                   (reset-walk! ground clip phase)
                   (write-line out "tick\tfallen\tlink\tgoal_x\tgoal_y\tgoal_pitch\tx\ty\tpitch")
                   (let loop ((i 0) (remaining goals))
                     (match remaining
                       ((Nil) (unit))
                       ((Cons goal rest)
                        (let ((command
                               (if reference-motors
                                   (let ((next (+ phase
                                                  (/ (i64->f64 (+ i 1))
                                                     (* 30.0 (● clip duration))))))
                                     (subarray (reference-pose clip next) 0 6))
                                   (let* ((x (link-x 0))
                                          (relative (array-generate 21
                                                                    (lambda (k)
                                                                      (- (array-ref goal k)
                                                                         (if (= (modulo k 3) 0)
                                                                             x
                                                                             0.0)))))
                                          (tokens (context-tokens (links (- 0.0 x)) relative))
                                          (raw (sample p
                                                       (condition w tokens)
                                                       (+ (+ 7865000 frame) (* i 10063)))))
                                     (array-generate 6
                                                     (lambda (j)
                                                       (motor-angle j
                                                                    (array-ref raw
                                                                               (+ (* 6 draw)
                                                                                  j)))))))))
                          (drive-biped! command)
                          (let ((fell (fallen? ground)))
                            (write-links out
                                         (string-append (show (+ i 1)) "\t" (if fell "1" "0"))
                                         goal
                                         (links 0.0))
                            (unless fell (loop (+ i 1) rest)))))))
                   (end-biped!)))

(define (integer (s String)) (→ I64)
  (match (string->i64 s) ((Some n) n) (_ (panic "expected an integer"))))

;; ---- Reproducible checkpoints ----

(record Saved-Weight
  ((name String)
   (dims (List I64))
   (values (Array F64)))
  (deriving Serialize Deserialize))
(record Sagittal-Flow-V1
  ((seed I64)
   (round I64)
   (weights (List Saved-Weight)))
  (deriving Serialize Deserialize))

(define (snapshot (p Policy) (w (Table (Array F64))) (seed I64) (n I64)) (→ Sagittal-Flow-V1)
  (new Sagittal-Flow-V1 (seed seed) (round n)
       (weights (map (lambda (kv)
                       (let ((name (● kv first)))
                         (new Saved-Weight (name name) (dims (shape-of (● kv second)))
                              (values (match (table-ref w name) ((Some a) a) (_ (panic name)))))))
                     (● p weights)))))

(define (restore (p Policy) (saved Sagittal-Flow-V1)) (→ (Table (Array F64)))
  (let ((ws (● saved weights)))
    (unless (= (length ws) (length (● p weights))) (panic "wrong weight count"))
    (fold-left
     (lambda (acc pair)
       (let ((kv (● pair first)) (w (● pair second)))
         (unless (and (string=? (● kv first) (● w name))
                      (equal-lists? (shape-of (● kv second)) (● w dims))
                      (= (element-count (● kv second)) (array-length (● w values))))
           (panic "wrong checkpoint weight"))
         (table-set acc (● w name) (● w values))))
     (empty-table) (zip (● p weights) ws))))

;; Publish only complete, immutable snapshots. Each process reserves its
;; own staging name and a concurrent writer cannot replace the destination.
(define (save (fs Fs) (clock Clock) (path String) (saved Sagittal-Flow-V1)) (→ Unit)
  (let ((partial (string-append path ".part-" (show ((● clock monotonic-nanoseconds))))))
    (match (write-text-file fs partial "" (Create-New))
      ((Err error) (panic (show error))) (_ (unit)))
    (write-bytes fs partial (serialize saved))
    (let ((published (make-hard-link fs partial path)))
      (remove-file fs partial)
      (match published ((Ok _) (unit)) ((Err error) (panic (show error)))))))

(define (train-from (out Output-Port) (p Policy) (count I64) (clip-at (Fn I64 → Stride))
                    (n I64) (saved Sagittal-Flow-V1))
  (→ Sagittal-Flow-V1)
  (unless (>= n (● saved round)) (panic "requested round precedes checkpoint"))
  (write-line out "round\theld_frame\tmax_link_m\tmax_pitch_rad")
  (let ((start (restore p saved)) (seed (● saved seed)) (clip (clip-at 0)))
    (report out p start clip (● saved round))
    (let loop ((i (● saved round)) (w start))
      (if (= i n)
          (begin (when (> i (● saved round)) (report out p w clip i))
                 (snapshot p w seed i))
          (let ((sample (clip-at (random-below (make-random (+ seed (* i 3109))) count))))
            (loop (+ i 1) (round-of-training p w sample (+ (+ seed 10000) (* i 1009)))))))))

(define (train (out Output-Port) (p Policy) (clips (Array Stride)) (n I64) (saved Sagittal-Flow-V1))
  (→ Sagittal-Flow-V1)
  (train-from out p (array-length clips) (lambda (i) (array-ref clips i)) n saved))

(define (train-index (out Output-Port) (fs Fs) (p Policy) (panel String) (count I64)
                     (n I64) (saved Sagittal-Flow-V1)) (→ Sagittal-Flow-V1)
                     (let ((rows (decode-training-rows
                                  (read-bytes fs (string-append panel "/training.rows")))))
                       (unless (and (> count 0) (<= count (● rows count)))
                         (panic "invalid training bank size"))
                       (train-from out p count (lambda (i)
                                                 (decode-stride
                                                  (read-bytes fs (string-append panel "/cycles/"
                                                                                (reference-name rows
                                                                                                i)))))
                                   n saved)))

(define (main (args Arguments) (out Output-Port) (resources Resources) (fs Fs) (clock Clock))
  (→ Unit)
  (let ((p (policy)) (clip (read-stride resources)))
    (match (list-tail (command-line args) 1)
      ((Cons "resume-index" (Cons n (Cons from (Cons dest (Cons panel (Cons count (Nil)))))))
       (save fs clock dest (train-index out fs p panel (integer count) (integer n)
                                        (deserialize (read-bytes fs from)))))
      ((Cons "resume-bank" (Cons n (Cons from (Cons dest (Cons first rest)))))
       (let ((clips (list->array
                     (map (lambda (path) (decode-stride (read-bytes fs path))) (Cons first rest)))))
         (save fs clock dest (train out p clips (integer n) (deserialize (read-bytes fs from))))))
      ((Cons "motor-reference" (Cons reference (Cons frame (Cons ticks (Nil)))))
       (rollout out
                p
                (empty-table)
                (decode-stride (read-bytes fs reference))
                (integer frame)
                0
                (integer ticks)
                #t))
      ((Cons "rollout-ref" (Cons path (Cons reference (Cons frame (Cons draw (Cons ticks (Nil)))))))
       (rollout out
                p
                (restore p (deserialize (read-bytes fs path)))
                (decode-stride (read-bytes fs reference))
                (integer frame) (integer draw) (integer ticks) #f))
      ((Cons "resume" (Cons n (Cons from (Cons dest (Nil)))))
       (save fs
             clock
             dest
             (train out
                    p
                    (list->array (list clip))
                    (integer n)
                    (deserialize (read-bytes fs from)))))
      ((Cons "eval" (Cons path (Nil)))
       (let ((s (ann (deserialize (read-bytes fs path)) Sagittal-Flow-V1)))
         (write-line out "round\theld_frame\tmax_link_m\tmax_pitch_rad")
         (report out p (restore p s) clip (● s round))))
      ((Cons "rollout" (Cons path (Cons frame (Cons draw (Cons ticks (Nil))))))
       (rollout out p (restore p (deserialize (read-bytes fs path))) clip
                (integer frame) (integer draw) (integer ticks) #f))
      ((Cons "replay" (Cons path (Cons frame (Nil))))
       (replay out p (restore p (deserialize (read-bytes fs path))) clip (integer frame)))
      ((Cons n (Cons seed-text (Cons dest (Nil))))
       (let ((seed (integer seed-text)))
         (save fs
               clock
               dest
               (train out
                      p
                      (list->array (list clip))
                      (integer n)
                      (snapshot p (initial p seed) seed 0)))))
      (_
       (panic
        "usage: ROUNDS SEED OUTPUT | resume TOTAL INPUT OUTPUT | resume-bank TOTAL INPUT OUTPUT REF... | resume-index TOTAL INPUT OUTPUT PANEL COUNT | rollout-ref INPUT REF FRAME DRAW TICKS | motor-reference REF FRAME TICKS | eval INPUT | replay INPUT FRAME | rollout INPUT FRAME DRAW TICKS")))))
