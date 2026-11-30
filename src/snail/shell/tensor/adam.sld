;; Adam (Kingma and Ba, 2015) as more graph: the update of each trained
;; param, and of the moments Adam keeps for it, built as views a program
;; commits after each run. Nothing here runs or holds state; the moments
;; and the step count are params of the program, which start at zeros as
;; every buffer does, and which a host may write, as densification does
;; when it changes how many gaussians a param holds.
;;
;;   (adam-updates "adam" (adam 0.9 0.999 1e-15)
;;                 (list (new Trained (param w) (grad dw) (rate (scalar 0.01)))))
;;
;; A learning rate is a view, so a schedule is a param the host writes
;; each step. For each param p with gradient g, at step t from 1:
;;
;;   m := b1 m + (1 - b1) g            v := b2 v + (1 - b2) g^2
;;   p := p - rate (m / (1 - b1^t)) / (sqrt(v / (1 - b2^t)) + epsilon)
(define-library (snail shell tensor adam)
  (export
   Adam
   adam
   Trained
   adam-updates
   moment-names)
  (import
   (snail core base)
   (snail shell tensor))
  (begin

    ;; ---- Settings ----

    (record Adam
      ((beta1 F64)
       (beta2 F64)
       (epsilon F64)))

    (define (adam (beta1 F64) (beta2 F64) (epsilon F64)) (→ Adam)
      (new Adam (beta1 beta1) (beta2 beta2) (epsilon epsilon)))

    ;; A param trained with its gradient at its rate.
    (record Trained
      ((param View)
       (grad View)
       (rate View)))

    ;; ---- Updates ----

    ;; The names of a param's first and second moments under `prefix`.
    (define (moment-names (prefix String) (param View)) (→ (Pair String String))
      (let ((name (param-name param)))
        (Pair (string-append prefix "/m/" name) (string-append prefix "/v/" name))))

    (define (param-name (view View)) (→ String)
      (match (● view node kind)
        ((Param name) name)
        (_ (panic "adam: a trained view must be a param"))))

    ;; The step count's update, then each param's and its moments'.
    (define (adam-updates (prefix String) (settings Adam) (trained (List Trained)))
      (→ (List (Pair View View)))
      (let* ((step (param (string-append prefix "/step") (Nil) (Float)))
             (t (+ step (scalar 1.0))))
        (Cons (Pair step t)
              (concatenate
               (map (lambda (each) (param-updates prefix settings t each)) trained)))))

    (define (param-updates (prefix String) (settings Adam) (t View) (each Trained))
      (→ (List (Pair View View)))
      (unless (equal-lists? (shape-of (● each grad)) (shape-of (● each param)))
        (panic "adam: the gradient must have its parameter's shape"))
      (let* ((p (● each param))
             (g (● each grad))
             (names (moment-names prefix p))
             (m (param (● names first) (shape-of p) (Float)))
             (v (param (● names second) (shape-of p) (Float)))
             (b1 (● settings beta1))
             (b2 (● settings beta2))
             (m2 (+ (* (scalar b1) m) (* (scalar (- 1.0 b1)) g)))
             (v2 (+ (* (scalar b2) v) (* (scalar (- 1.0 b2)) (square g))))
             (step (/ (* (broadcast-to (● each rate) (shape-of p)) (corrected m2 b1 t))
                      (+ (sqrt (corrected v2 b2 t)) (scalar (● settings epsilon))))))
        (list (Pair m m2)
              (Pair v v2)
              (Pair p (- p step)))))


    ;; A moment over its bias correction, m / (1 - beta^t), as one map of
    ;; the moment and the step. As three maps, the correction a map of its
    ;; own, a kernel taking the quotient in would bind the correction as one
    ;; buffer more before taking it in too; at its eight, fusing declines
    ;; that, and the harmonics' updates split into two kernels each, which
    ;; computed their gradient twice: 1.6 ms of a step on an RTX 5090 at
    ;; 4,194,304 gaussians. In one map the step is bound already.
    (define (corrected (moment View) (beta F64) (t View)) (→ View)
      (mapped (Apply (Div)
                     (list (Load 0 (Float) (Nil))
                           (Apply (Sub)
                                  (list (Literal 1.0 (Float))
                                        (Apply (Pow)
                                               (list (Literal beta (Float)) (Load 1 (Float) (Nil)))
                                               (Float)
                                               (Nil)))
                                  (Float)
                                  (Nil)))
                     (Float)
                     (Nil))
              (list moment (broadcast-to t (shape-of moment)))
              (shape-of moment)))

    ))
