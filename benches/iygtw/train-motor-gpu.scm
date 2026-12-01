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
 (apps iygtw walking motor-flow))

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

(define (integer (s String)) (→ I64)
  (match (string->i64 s) ((Some i) i) (_ (panic "expected an integer"))))

(define (main (args Arguments) (fs Fs) (host Host) (out Output-Port)) (→ Unit)
  (match (list-tail (command-line args) 1)
    ((Cons source (Cons dir (Cons seed (Cons count paths))))
     (let* ((net (decode-walking-flow (read-bytes fs source)))
            (rows (read-examples fs paths (● net channels)))
            (steps (integer count)) (gpu (host-gpu host)))
       (unless (> steps 0) (panic "training takes positive steps"))
       ((● gpu request-device))
       (fit fs out gpu net dir (integer seed) steps rows)))
    (_ (panic "expected CHECKPOINT OUTPUT-DIRECTORY SEED STEPS TRAINING-LABELS..."))))
