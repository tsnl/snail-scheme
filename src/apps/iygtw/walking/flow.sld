;; Conditional rectified flow over normalized joint motor targets. The same
;; tensor graph supplies the training velocity and each step of the sampler.
(define-library (apps iygtw walking flow)
  (export Flow-Actor
          flow-actor
          tracking-flow-actor
          flow-velocity
          flow-errors
          flow-loss
          flow-policy-loss
          integrate-flow
          sample-flow
          motor-targets
          flow-parameters)
  (import
   (snail core base)
   (rename (snail shell tensor) (exp tensor-exp) (log tensor-log)
           (sin tensor-sin) (cos tensor-cos)))
  (begin

    ;; ---- Token representation ----

    (record Flow-Actor
      ((width I64)
       (heads I64)
       (blocks I64)))

    (define (flow-actor (width I64) (heads I64) (blocks I64)) (→ Flow-Actor)
      (unless (and (> width 0) (> heads 0) (= (modulo width heads) 0) (> blocks 0))
        (panic "flow: width must be divisible by heads, with at least one block"))
      (new Flow-Actor (width width) (heads heads) (blocks blocks)))

    (define (tracking-flow-actor) (→ Flow-Actor) (flow-actor 512 8 8))

    (define (dim (x View) (axis I64)) (→ I64) (list-ref (shape-of x) axis))

    (define (weight (name String) (shape (List I64))) (→ View)
      (param (string-append "flow/" name) shape (Float)))

    ;; Applying the same matrix to every token keeps batch items independent.
    (define (project (name String) (x View) (width I64)) (→ View)
      (let* ((channels (dim x 2)) (batch (dim x 0)) (tokens (dim x 1))
             (rows (reshape x (list (* batch tokens) channels)))
             (out (matmul rows (weight name (list channels width)))))
        (reshape out (list batch tokens width))))

    (define (time-token (t View) (width I64)) (→ View)
      (let ((angle (* (scalar 3.141592653589793) t)))
        (project "time" (concat (list t (tensor-sin angle) (tensor-cos angle)) 2) width)))

    ;; ---- Transformer velocity field ----

    (define (rms-norm (name String) (x View)) (→ View)
      (let* ((width (dim x 2)) (energy (/ (sum (square x) (list 2)) (scalar (i64->f64 width))))
             (scale (+ (scalar 1.0) (weight name (list width)))))
        (* scale (/ x (sqrt (+ energy (scalar 1e-5)))))))

    (define (as-heads (x View) (heads I64)) (→ View)
      (permute (reshape x (list (dim x 0) (dim x 1) heads (quotient (dim x 2) heads)))
               (list 0 2 1 3)))

    ;; Every action token is visible, even when all context is padding.
    (define (attention-weights (q View) (k View) (visible View)) (→ View)
      (let* ((scale (scalar (/ 1.0 (sqrt (i64->f64 (dim q 3))))))
             (logits (* scale (matmul q (transpose k))))
             (masked (where visible logits (scalar -3.4e38)))
             (positive (tensor-exp (- masked (amax masked (list 3))))))
        (/ positive (sum positive (list 3)))))

    (define (attention (name String) (x View) (heads I64) (visible View)) (→ View)
      (define (head (suffix String)) (→ View)
        (as-heads (project (string-append name suffix) x (dim x 2)) heads))
      (let* ((probs (attention-weights (head "/q") (head "/k") visible))
             (mixed (matmul probs (head "/v")))
             (joined (reshape (permute mixed (list 0 2 1 3)) (shape-of x))))
        (project (string-append name "/out") joined (dim x 2))))

    (define (block (model Flow-Actor) (i I64) (x View) (visible View)) (→ View)
      (let* ((name (string-append "block/" (show i)))
             (normalized (rms-norm (string-append name "/attention-norm") x))
             (h (+ x (attention name normalized (● model heads) visible)))
             (ff (project (string-append name "/expand")
                          (rms-norm (string-append name "/ff-norm") h) (* 4 (● model width)))))
        (+ h (project (string-append name "/contract") (* ff (sigmoid ff)) (● model width)))))

    ;; context [batch, context slots, features], valid [batch, context slots, 1],
    ;; x [batch, action groups, axes], t [batch, 1, 1]. Slot order is part of the
    ;; checkpoint contract: it identifies the body part, modality and time offset.
    (define (flow-velocity (model Flow-Actor) (context View) (valid View) (x View) (t View))
      (→ View)
      (unless (and (= (rank x) 3) (= (rank context) 3)
                   (every? (lambda (v) (same-etype? (etype-of v) (Float))) (list x context valid t))
                   (every? (lambda (n) (> n 0)) (append (shape-of x) (shape-of context)))
                   (= (dim x 0) (dim context 0))
                   (equal-lists? (shape-of valid) (list (dim x 0) (dim context 1) 1))
                   (equal-lists? (shape-of t) (list (dim x 0) 1 1)))
        (panic "flow: invalid context, mask, action or time tensor"))
      (let* ((width (● model width)) (c (dim context 1)) (a (dim x 1))
             (ctx (project "context" (where valid context (scalar 0.0)) width))
             (tokens (concat (list ctx (project "action" x width)) 1))
             (start (+ (+ tokens (weight "slots" (list (+ c a) width))) (time-token t width)))
             (bits (concat (list valid (fill 1.0 (list (dim x 0) a 1) (Float))) 1))
             (visible (reshape bits (list (dim x 0) 1 1 (+ c a))))
             (result
              (fold-left (lambda (h i) (block model i h visible)) start (iota (● model blocks)))))
        (project "velocity" (rms-norm "readout-norm" (narrow result 1 c a)) (dim x 2))))

    ;; ---- Conditional flow matching ----

    ;; The caller supplies independent Gaussian noise and a uniform interpolation
    ;; time per batch item. The target is an observed action in motor coordinates.
    (define (flow-errors (model Flow-Actor) (context View) (valid View)
                         (noise View) (target View) (t View)) (→ View)
                         (unless (and (= (rank noise) 3)
                                      (equal-lists? (shape-of noise) (shape-of target))
                                      (equal-lists? (shape-of t) (list (dim noise 0) 1 1)))
                           (panic
                            "flow: endpoints must have identical shapes and one time per batch item"))
                         (let* ((direction (- target noise)) (point (+ noise (* t direction)))
                                (prediction (flow-velocity model context valid point t)))
                           (square (- prediction direction))))

    (define (flow-loss (model Flow-Actor) (context View) (valid View)
                       (noise View) (target View) (t View)) (→ View)
                       (mean (flow-errors model context valid noise target t)))

    ;; One conditional flow matching draw per transition. Both endpoint errors
    ;; are squared L2 norms [batch, 1, 1], evaluated at the same point and time.
    ;; The rollout supplies the frozen old error and the signed advantage.
    (define (flow-policy-loss (old View) (current View) (advantage View) (clip F64)) (→ View)
      (unless (and (> clip 0.0) (< clip 1.0) (= (rank current) 3)
                   (= (dim current 1) 1) (= (dim current 2) 1)
                   (equal-lists? (shape-of old) (shape-of current))
                   (equal-lists? (shape-of advantage) (shape-of current)))
        (panic "flow: expected one old error, current error and advantage per action"))
      (let* ((ratio (tensor-exp (- old current)))
             (bounded (minimum (scalar (+ 1.0 clip)) (maximum (scalar (- 1.0 clip)) ratio))))
        (negate (mean (minimum (* ratio advantage) (* bounded advantage))))))

    ;; Integrate from the noise endpoint t=0 to the data endpoint t=1. The field
    ;; is evaluated at the updated point on each step. Clip only the final target.
    (define (integrate-flow (field (Fn View F64 → View)) (noise View) (steps I64)) (→ View)
      (unless (> steps 0) (panic "flow: expected a positive Euler step count"))
      (let ((dt (/ 1.0 (i64->f64 steps))))
        (fold-left (lambda (x i) (+ x (* (scalar dt) (field x (* (i64->f64 i) dt)))))
                   noise (iota steps))))

    (define (sample-flow (model Flow-Actor) (context View) (valid View)
                         (noise View) (steps I64)) (→ View)
                         (define (field (x View) (time F64)) (→ View)
                           (flow-velocity model
                                          context
                                          valid
                                          x
                                          (fill time (list (dim x 0) 1 1) (Float))))
                         (integrate-flow field noise steps))

    (define (motor-targets (model Flow-Actor) (context View) (valid View)
                           (noise View) (steps I64)) (→ View)
                           (minimum (scalar 1.0)
                                    (maximum (scalar -1.0)
                                             (sample-flow model context valid noise steps))))

    ;; Model-owned leaves for initialization, gradients, and named checkpoints.
    ;; Callers reserve the flow/ prefix for this model.
    (define (flow-parameters (root View)) (→ (List (Pair String View)))
      (fold-right
       (lambda (n found)
         (match (● n kind)
           ((Param name)
            (if (and (>= (string-length name) 5) (string=? (substring name 0 5) "flow/"))
                (Cons (new Pair (first name) (second (node-view n default-port))) found)
                found))
           (_ found)))
       (Nil)
       (toposort (list root))))
    ))
