;; Fine-tune a motor flow through the same three deterministic integration
;; steps that produce a leg's motor corrections in the physics controller.
(import
 (snail core base)
 (snail core io)
 (snail shell random)
 (snail shell wire)
 (only (snail shell gpu) Gpu host-gpu)
 (snail shell tensor)
 (snail shell tensor grad)
 (snail shell tensor adam)
 (snail shell tensor fuse)
 (snail shell tensor lower)
 (only (snail shell tensor eval) values->bytes bytes->values)
 (apps iygtw walking motor-flow)
 (apps iygtw walking policy-samples))

(define batch-size (→ I64) 64)

;; ---- Deployed motor policy ----

(define (endpoint (c View) (point View) (time F64) (projection View) (readout View)) (→ View)
  (let* ((column (list batch-size 1))
         (input (concat (list (fill 1.0 column (Float)) (fill time column (Float)) point c) 1))
         (value (matmul input (transpose projection)))
         (hidden (/ value (sqrt (+ (scalar 1.0) (square value)))))
         (stance (* (narrow c 1 9 1) c)))
    (matmul (concat (list input stance hidden) 1) (transpose readout))))

(define (integrated-action (c View) (projection View) (readout View)) (→ View)
  (let loop ((step 0) (point (fill 0.0 (list batch-size 3) (Float))))
    (if (= step 3) point
        (let* ((time (/ (i64->f64 step) 3.0))
               (goal (endpoint c point time projection readout)))
          (loop (+ step 1) (+ point (/ (- goal point) (scalar (i64->f64 (- 3 step))))))))))

(define (motor-program (gpu Gpu) (net Motor-Flow)) (→ Program)
  (let* ((n (● net channels)) (h (● net hidden))
         (c (param "context" (list batch-size n) (Float)))
         (p (param "projection" (list h (+ n 5)) (Float)))
         (w (param "readout" (list 3 (+ (+ 5 (* 2 n)) h)) (Float)))
         (action (integrated-action c p w))
         ;; Also penalize excursions beyond the runtime's actuator clamp.
         (loss (mean (square (- action (param "label" (list batch-size 3) (Float))))))
         (weights (list p w)) (gradients (grad loss weights))
         (trained (map (lambda (pair) (new Trained (param (● pair first))
                                           (grad (● pair second)) (rate (scalar 0.0002))))
                       (zip weights gradients)))
         (graph
          (fuse-program (list loss action) (adam-updates "adam" (adam 0.9 0.999 1e-8) trained))))
    (lower gpu "motor flow" (● graph first) (● graph second))))

;; ---- Planner-labeled simulation steps ----

(define (read-examples (fs Fs) (paths (List String)) (channels I64)) (→ (Array Action-Row))
  (let* ((rows (list->array (concatenate (map (lambda (path)
                                                (● (ann (deserialize (read-bytes fs path))
                                                        Training-Data)
                                                   rows))
                                              paths)))))
    (when (= 0 (array-length rows)) (panic "empty motor training data"))
    (array-map (lambda (r)
                 (let* ((c (● r context)) (n (array-length c)))
                   (unless (and (walking-channels? n)
                                (>= n channels)
                                (= (array-length (● r action)) 3))
                     (panic "incompatible motor training row"))
                   (if (= n channels)
                       r
                       (new Action-Row (context (subarray c 0 channels)) (action (● r action))))))
               rows)))

(define (minibatch (rows (Array Action-Row)) (seed I64)) (→ (List Action-Row))
  (map (lambda (i) (array-ref rows (random-below (make-random (+ seed i)) (array-length rows))))
       (iota batch-size)))

(define (write-inputs (gpu Gpu) (program Program) (rows (List Action-Row))) (→ Unit)
  (write-param gpu program "context"
               (values->bytes (array-concatenate (map (lambda (r) (● r context)) rows)) (Float)))
  (write-param gpu program "label"
               (values->bytes (array-concatenate (map (lambda (r) (● r action)) rows)) (Float))))

;; Test the independently lowered graph against the existing scalar rollout
;; code before accepting any updates. The sink is the pre-update prediction.
(define (check-action (gpu Gpu) (program Program) (net Motor-Flow) (rows (List Action-Row)))
  (→ Unit)
  (let ((raw (bytes->values (read-sink gpu program 1) (Float))) (batch (list->array rows)))
    (for-each (lambda (i)
                (let ((expected (flow-action net (● (array-ref batch i) context))))
                  (for-each (lambda (j)
                              (let ((v (max -0.85 (min 0.85 (array-ref raw (+ (* i 3) j))))))
                                (unless (<= (abs (- v (array-ref expected j))) 0.0001)
                                  (panic "GPU action differs from the deployed motor policy"))))
                            (iota 3))))
              (iota batch-size))))

(define (weights (gpu Gpu) (program Program) (name String)) (→ (Array F64))
  (let ((values (bytes->values (read-param gpu program name) (Float))))
    (unless (every? (lambda (v) (<= (abs v) 1e30)) (array->list values))
      (panic "invalid trained weight"))
    values))

(define (publish-weights (fs Fs) (path String) (bytes Bytes)) (→ Unit)
  (let loop ((attempt 0))
    (let* ((dir (string-append path ".writing-" (i64->string attempt)))
           (tmp (string-append dir "/weights")))
      (match (make-directory fs dir)
        ((Err (Already-Exists)) (loop (+ attempt 1)))
        ((Err e) (panic (string-append "cannot stage motor weights " (show e))))
        ((Ok _) (write-bytes fs tmp bytes)
         (match (rename-file fs tmp path)
           ((Err e) (panic (string-append "cannot publish motor weights " (show e))))
           ((Ok _) (remove-directory fs dir) (unit))))))))

(define (save-flow (fs Fs) (gpu Gpu) (program Program) (net Motor-Flow) (dir String) (step I64))
  (→ Unit)
  (let ((model
         (new Motor-Flow (seed (● net seed)) (channels (● net channels)) (hidden (● net hidden))
              (projection (weights gpu program "projection"))
              (readout (weights gpu program "readout")))))
    (publish-weights fs (string-append dir "/flow-" (i64->string step) ".bin") (serialize model))))

(define (fit (fs Fs) (out Output-Port) (gpu Gpu) (net Motor-Flow) (dir String) (seed I64)
             (steps I64) (rows (Array Action-Row))) (→ Unit)
             (let ((program (motor-program gpu net)))
               (write-param gpu program "projection" (values->bytes (● net projection) (Float)))
               (write-param gpu program "readout" (values->bytes (● net readout) (Float)))
               (let loop ((step 1) (next-save 1))
                 (let ((batch (minibatch rows (+ seed (* (- step 1) batch-size)))))
                   (write-inputs gpu program batch)
                   (run-program gpu program)
                   (when (= step 1) (check-action gpu program net batch))
                   (when (or (= step next-save) (= step steps))
                     (let ((loss (array-ref (bytes->values (read-sink gpu program 0) (Float)) 0)))
                       (unless (and (>= loss 0.0) (< loss 1e20)) (panic "nonfinite motor loss"))
                       (write-line out (string-append (i64->string step) "\t" (f64->string loss)))
                       (save-flow fs gpu program net dir step)))
                   (when (= (modulo step 32) 0) ((● gpu work-done)))
                   (when (< step steps)
                     (loop (+ step 1) (if (= step next-save) (* 4 next-save) next-save)))))
               (release-program gpu program)))

;; ---- On-policy joint motor updates ----

;; A decision has two leg rows. Sum all six log densities before clipping
;; the probability ratio. Raw Gaussian samples precede the actuator clamp.
(define (ppo-program (gpu Gpu) (net Motor-Flow)) (→ Program)
  (let* ((n (● net channels)) (h (● net hidden)) (decisions (quotient batch-size 2))
         (c (param "context" (list batch-size n) (Float)))
         (p (param "projection" (list h (+ n 5)) (Float)))
         (w (param "readout" (list 3 (+ (+ 5 (* 2 n)) h)) (Float)))
         (shape (list decisions 6)) (raw (param "raw" shape (Float)))
         (old (param "old" shape (Float))) (a (param "advantage" (list decisions) (Float)))
         (mu (reshape (minimum (scalar 0.85) (maximum (scalar -0.85) (integrated-action c p w)))
                      shape))
         (log-ratio (/ (sum (- (square (- raw old)) (square (- raw mu))) (list 1))
                       (scalar (* 2.0 (* exploration-sd exploration-sd)))))
         (ratio (exp log-ratio))
         (clipped (minimum (scalar 1.2) (maximum (scalar 0.8) ratio)))
         (loss (negate (mean (minimum (* ratio a) (* clipped a)))))
         (params (list p w))
         (trained (map (lambda (pair) (new Trained (param (● pair first)) (grad (● pair second))
                                           (rate (scalar 0.00012))))
                       (zip params (grad loss params))))
         (graph (fuse-program (list loss (amax (absolute log-ratio) (list 0)))
                              (adam-updates "adam" (adam 0.9 0.999 1e-8) trained))))
    (lower gpu "single-motion PPO" (● graph first) (● graph second))))

(define (write-policy-batch (gpu Gpu) (program Program) (rows (List Policy-Sample)) (scale F64))
  (→ Unit)
  (define (put (name String) (data (Array F64))) (→ Unit)
    (write-param gpu program name (values->bytes data (Float))))
  (put "context" (array-concatenate (map (lambda (r) (● r observations)) rows)))
  (put "raw" (array-concatenate (map (lambda (r) (● r raw)) rows)))
  (put "old" (array-concatenate (map (lambda (r) (● r mean)) rows)))
  (put "advantage" (list->array (map (lambda (r) (/ (● r advantage) scale)) rows))))

(define (shuffled (n I64) (seed I64)) (→ (Array I64))
  (let ((order (list->array (iota n))))
    (for-each (lambda (k)
                (let* ((i (- (- n 1) k)) (j (random-below (make-random (+ seed k)) (+ i 1)))
                       (old (array-ref order i)))
                  (array-set! order i (array-ref order j)) (array-set! order j old)))
              (iota (- n 1)))
    order))

(define (moments) (→ (List String))
  (list "adam/step" "adam/m/projection" "adam/v/projection" "adam/m/readout" "adam/v/readout"))

(define (fit-ppo (fs Fs) (out Output-Port) (gpu Gpu) (batch Policy-Batch) (prior String)
                 (dir String) (seed I64)) (→ Unit)
                 (let* ((net (● batch actor))
                        (rows (list->array (● batch samples)))
                        (n (array-length rows))
                        (batch-n (quotient batch-size 2))
                        (steps (quotient (+ n (- batch-n 1)) batch-n))
                        (program (ppo-program gpu net)))
                   (unless (> n 0) (panic "empty on-policy rollout"))
                   (write-param gpu program "projection" (values->bytes (● net projection) (Float)))
                   (write-param gpu program "readout" (values->bytes (● net readout) (Float)))
                   (unless (string=? prior "fresh")
                     (for-each
                      (lambda (entry) (write-param gpu program (● entry first) (● entry second)))
                      (zip (moments) (ann (deserialize (read-bytes fs prior)) (List Bytes)))))
                   (let ((scale (sqrt (+ 1e-8
                                         (/ (fold-left +
                                                       0.0
                                                       (map (lambda (r)
                                                              (* (● r advantage) (● r advantage)))
                                                            (● batch samples))) (i64->f64 n))))))
                     (for-each (lambda (epoch)
                                 (let ((order (shuffled n (+ seed (* epoch 100003)))))
                                   (for-each (lambda (step)
                                               (let ((items (map (lambda (k)
                                                                   (array-ref rows
                                                                              (array-ref order
                                                                                         (modulo
                                                                                          (+ (* step
                                                                                                batch-n)
                                                                                             k)
                                                                                          n))))
                                                                 (iota batch-n))))
                                                 (write-policy-batch gpu program items scale)
                                                 (run-program gpu program)
                                                 (let* ((loss (array-ref (bytes->values
                                                                          (read-sink gpu program 0)
                                                                          (Float))
                                                                         0))
                                                        (change
                                                         (array-ref (bytes->values (read-sink gpu
                                                                                              program
                                                                                              1)
                                                                                   (Float))
                                                                    0)))
                                                   (unless (and (< (abs loss) 1e8) (< change 50.0))
                                                     (panic "invalid PPO update"))
                                                   (when (and (= epoch 0)
                                                              (= step 0)
                                                              (> change 0.001))
                                                     (panic
                                                      "behavior likelihood does not match actor"))
                                                   (when (= step 0)
                                                     (write-line out
                                                                 (string-join (list (show epoch)
                                                                                    (f64->string
                                                                                     loss)
                                                                                    (f64->string
                                                                                     change))
                                                                              "\t"))))))
                                             (iota steps)))) (iota 2)))
                   (save-flow fs gpu program net dir 1)
                   (publish-weights fs (string-append dir "/moments.bin")
                                    (serialize
                                     (map (lambda (name) (read-param gpu program name)) (moments))))
                   (release-program gpu program)))

(define (integer (s String)) (→ I64)
  (match (string->i64 s) ((Some i) i) (_ (panic "expected an integer"))))

(define (main (args Arguments) (fs Fs) (host Host) (out Output-Port)) (→ Unit)
  (match (list-tail (command-line args) 1)
    ((Cons "ppo" (Cons pack (Cons prior (Cons dir (Cons seed (Nil))))))
     (let ((gpu (host-gpu host)))
       ((● gpu request-device))
       (fit-ppo fs out gpu (deserialize (read-bytes fs pack)) prior dir (integer seed))))
    ((Cons source (Cons dir (Cons seed (Cons count paths))))
     (let* ((net (decode-walking-flow (read-bytes fs source)))
            (rows (read-examples fs paths (● net channels)))
            (steps (integer count)) (gpu (host-gpu host)))
       (unless (> steps 0) (panic "training takes positive steps"))
       ((● gpu request-device))
       (fit fs out gpu net dir (integer seed) steps rows)))
    (_ (panic "expected CHECKPOINT OUTPUT-DIRECTORY SEED STEPS TRAINING-LABELS..."))))
