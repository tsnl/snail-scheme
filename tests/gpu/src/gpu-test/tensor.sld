;; Tensor programs on the device, against the CPU's evaluation of the same
;; graph: elementwise operations through views, reductions small and in
;; levels, a matrix product, gathers and float scatters, sorts of every
;; pair and of as many as the device counts, scans, f16s unpacked from
;; words, floats saturating into integers, integer quotients by zero,
;; ties rounded to even, shifts by 32 or more, a power, a gather by a
;; column of indices, choices of zero, which lowering computes inside an `if`, and a
;; gradient through slices, unfused and fused, and the same program
;; profiled; params
;; swapped and assigned, and one bound to the caller's buffer, in the
;; caller's pass. Then a line fitted by Adam, its loss read back after 300
;; steps of one lowered program.
(define-library (gpu-test tensor)
  (export
   tensor-checks
   half-checks)
  (import
   (snail core base)
   (snail core io)
   (snail core table)
   (only (snail shell gpu)
         Host-Gpu
         Buffer-Descriptor
         Storage
         Copy-Src
         Copy-Dst
         begin-compute-pass
         create-buffer
         create-command-encoder
         end-compute-pass
         finish
         submit
         write-buffer)
   (only (snail shell math) sin half-bits)
   (rename (snail shell tensor)
           (exp tensor-exp)
           (sin tensor-sin))
   (snail shell tensor lower))
  (begin

    (define (tensor-checks (gpu Host-Gpu) (out Standard-Output)) (→ (Result Unit Io-Error))
      (result-let* ((_ (write-line out (string-append "tensor: " (tensor-agreement gpu))))
                    (_ (write-line out (string-append "fused tensor: " (fused-agreement gpu))))
                    (_ (write-line out (string-append "matmul: " (matmul-agreement gpu))))
                    (_ (write-line out (string-append "profiled: " (profiled-steps gpu))))
                    (_ (write-line out (string-append "swapped: " (swapped-params gpu))))
                    (_ (write-line out (string-append "assigned: " (assigned-param gpu))))
                    (_ (write-line out (string-append "bound: " (bound-param gpu)))))
        (write-line out (string-append "fitted: " (fitted-line gpu)))))

    ;; ---- Inputs ----

    (define (wave (count I64) (scale F64)) (→ (Array F64))
      (array-generate count
                      (lambda (i) (f32->f64 (f64->f32 (* scale (sin (* 0.37 (i64->f64 i)))))))))

    ;; Words of two f16s each, low first, from two waves.
    (define (packed (count I64)) (→ (Array F64))
      (let ((low (wave count 3.0)) (high (wave (+ count 7) 0.25)))
        (array-generate count
                        (lambda (i)
                          (i64->f64 (i64-or (half-bits (f64->f32 (array-ref low i)))
                                            (i64-shift-left
                                             (half-bits (f64->f32 (array-ref high (+ i 7))))
                                             16)))))))

    (define (labels (count I64) (rows I64)) (→ (Array F64))
      (array-generate count (lambda (i) (i64->f64 (remainder (* i 7) rows)))))

    (define inputs
      (→ (Table (Array F64)))
      (fold-left (lambda (table pair) (table-set table (● pair first) (● pair second)))
                 (empty-table)
                 (list (Pair "x" (wave (* 64 48) 2.0))
                       (Pair "w" (wave (* 48 8) 0.5))
                       (Pair "big" (wave 20000 1.0))
                       (Pair "rows" (labels 100 64))
                       (Pair "packed" (packed (* 40 6)))
                       (Pair "keys" (array-generate 3000
                                                    (lambda (i)
                                                      (i64->f64
                                                       (remainder (* i 2654435761) 65536))))))))

    (define (params) (→ (List View))
      (list (param "x" (list 64 48) (Float))
            (param "w" (list 48 8) (Float))
            (param "big" (list 20000) (Float))
            (param "rows" (list 100) (Unsigned))
            (param "keys" (list 3000) (Unsigned))
            (param "packed" (list 40 6) (Unsigned))))

    ;; ---- Sinks ----

    ;; Choices of zero, which lowering computes inside an `if`: one a
    ;; value an element, and one a row's condition over its elements.
    (define (guarded (x View)) (→ (List View))
      (list (where (greater x (scalar 0.2)) (tensor-exp (* (scalar 0.1) x)) (scalar 0.0))
            (where (greater (narrow x 1 0 1) (scalar 0.0))
                   (* (tensor-sin x) (narrow x 1 1 1))
                   (scalar 0.0))))

    ;; A filter's rows: their indices, which rows are live, the count, and
    ;; the kept rows gathered, zero past the count.
    (define (filtered (x View)) (→ (List View))
      (let ((f (filter-rows (reshape (greater (narrow x 1 0 1) (scalar 0.3)) (list 64)))))
        (list (● f ids)
              (● f live)
              (● f count)
              (kept-rows f x))))

    (define (sinks) (→ (List View))
      (let* ((x (list-ref (params) 0))
             (w (list-ref (params) 1))
             (big (list-ref (params) 2))
             (rows (list-ref (params) 3))
             (keys (list-ref (params) 4))
             (packed (list-ref (params) 5))
             (loss (sum-all (square (narrow (transpose (matmul x w)) 0 2 4))))
             (order (exclusive-scan (ones-like keys)))
             (sorted (sort-pairs keys order 16))
             (first-sorted (sort-first-pairs (narrow keys 0 0 2000)
                                             (narrow order 0 0 2000)
                                             (+ (narrow order 0 999 1)
                                                (fill 1.0 (list 1) (Unsigned)))
                                             8))
             (m (reshape (narrow x 1 0 9) (list 64 3 3)))
             (gram (matmul m (transpose (reshape (narrow x 1 9 9) (list 64 3 3))))))
        (append (list (* (tensor-exp (* (scalar 0.1) x)) (tensor-sin x))
                      (where (greater x (scalar 0.5)) x (negate (absolute x)))
                      (sum (transpose x) (list 1))
                      (sum-all big)
                      (amax big (list 0))
                      (matmul x w)
                      (stack (list (narrow x 1 0 8) (matmul x w) (absolute (narrow x 1 8 8))) 1)
                      (scatter-add (gather x rows) rows 64)
                      (list-ref (grad loss (list x)) 0)
                      (● sorted first)
                      (● sorted second)
                      (amax (fill -2147483648.0 (list 512) (Signed)) (list 0))
                      gram
                      (+ (narrow (reshape gram (list 64 9)) 1 4 1) (sum (narrow x 1 0 5) (list 1)))
                      (concat (list (narrow x 1 0 1) (tensor-exp (narrow x 1 1 2)) (narrow x 1 5 3))
                              1)
                      (amin (narrow x 1 3 7) (list 1))
                      (matmul (narrow x 1 0 12) (narrow (narrow w 0 0 12) 1 0 3))
                      (list-ref (grad (sum-all (square (matmul m (transpose m)))) (list x)) 0)
                      (narrow (● first-sorted first) 0 0 1000)
                      (narrow (● first-sorted second) 0 0 1000)
                      (halves packed)
                      (sum (narrow (halves packed) 1 3 7) (list 1))
                      (convert (* x (scalar 3e9)) (Unsigned))
                      (convert (* x (scalar 3e9)) (Signed))
                      (/ rows (binary (Bit-And) (narrow keys 0 0 100) (fill 3.0 (Nil) (Unsigned))))
                      (round (* (scalar 0.5) (floor (* x (scalar 4.0)))))
                      (gather x (narrow (reshape rows (list 50 2)) 1 1 1))
                      (binary (Shift-Left) rows (fill 33.0 (Nil) (Unsigned)))
                      (binary (Shift-Right)
                              (narrow keys 0 0 100)
                              (+ rows (fill 30.0 (Nil) (Unsigned))))
                      (power (absolute x) (scalar 2.5)))
                (append (guarded x) (filtered x)))))

    ;; ---- Agreement ----

    ;; Integer sinks agree exactly. Float sinks agree to a part in a thousand.

    (define (tensor-agreement (gpu Host-Gpu)) (→ String)
      (agreement gpu "agreement" (sinks)))

    ;; The same sinks fused, against the unfused graph's evaluation.
    (define (fused-agreement (gpu Host-Gpu)) (→ String)
      (agreement gpu "fused agreement" (fuse (sinks))))

    (define (agreement (gpu Host-Gpu) (label String) (roots (List View))) (→ String)
      (let* ((program (lower gpu label roots (Nil)))
             (expected (evaluate (sinks) inputs)))
        (for-each (lambda (p)
                    (let ((name (param-label p)))
                      (write-param gpu program
                                   name
                                   (values->bytes (table-value inputs name) (etype-of p)))))
                  (params))
        (run-program gpu program)
        (let ((report (disagreement gpu program roots expected 0)))
          (release-program gpu program)
          report)))

    ;; ---- Matrix products ----

    ;; Products large enough to be lowered a block at a time, against the
    ;; evaluator: of floats, of shapes no block divides, batched over an
    ;; operand the batch shares, transposed, and by a fill; and the
    ;; gradients of a loss through one, more products. Products of halves
    ;; are among the half checks.
    (define (matrix (name String) (shape (List I64)) (seed I64)) (→ View)
      (constant name
                shape
                (Float)
                (values->bytes (array-generate (product shape)
                                               (lambda (i)
                                                 (/
                                                  (i64->f64 (- (modulo (* (+ i seed) 7919) 37) 18))
                                                  9.0)))
                               (Float))))

    (define (matrix-products) (→ (List View))
      (let* ((a (matrix "a" (list 70 50) 1))
             (z (matrix "z" (list 40 37) 8))
             (w (matrix "w" (list 37 50) 7))
             (gradients (grad (sum-all (square (matmul z w))) (list z w))))
        (append (list (matmul a (matrix "b" (list 50 90) 2))
                      (matmul (matrix "batched" (list 3 40 33) 3) (matrix "shared" (list 33 64) 4))
                      (matmul (transpose (matrix "x" (list 50 70) 5)) (matrix "y" (list 50 40) 6))
                      (matmul a (fill 0.5 (list 50 40) (Float))))
                gradients)))

    ;; Each candidate blocking of every product (a product of halves on
    ;; cooperative matrices has four, any other five), then the ones a
    ;; sweep chooses.
    (define (matmul-agreement (gpu Host-Gpu)) (→ String)
      (blockings-agreement gpu (matrix-products)))

    (define (blockings-agreement (gpu Host-Gpu) (roots (List View))) (→ String)
      (let* ((expected (evaluate roots (empty-table)))
             (givens
              (append (map (lambda (k) (Given-candidate-set nothing-given (Some k))) (iota 5))
                      (list nothing-given)))
             (reports (map (lambda (given)
                             (let ((program (lower-with gpu "matmul" roots (Nil) given)))
                               (run-program gpu program)
                               (let ((report (disagreement gpu program roots expected 0)))
                                 (release-program gpu program)
                                 report)))
                           givens))
             (wrong
              (filter (lambda (r) (not (= r (string-append (repr (length roots)) " sinks agree"))))
                      reports)))
        (if (null? wrong)
            (string-append (repr (length roots)) " sinks agree in each blocking and as swept")
            (string-join wrong "; "))))

    (define (param-label (view View)) (→ String)
      (match (● view node kind)
        ((Param name) name)
        (_ (panic "not a param"))))

    (define (table-value (table (Table (Array F64))) (key String)) (→ (Array F64))
      (match (table-ref table key)
        ((Some value) value)
        ((None) (panic key))))

    ;; A float within a part in a thousand, a half within a part in a
    ;; hundred, which allows its transcendental functions a few units in
    ;; its last place; an infinity the same one; an integer exactly.
    (define (values-agree? (etype Etype) (got F64) (want F64)) (→ Bool)
      (let ((near (lambda (part)
                    (or (= got want) (< (abs (- got want)) (* part (max 1.0 (abs want))))))))
        (match etype
          ((Float) (near 0.001))
          ((Half) (near 0.01))
          (_ (= got want)))))

    (define (disagreement (gpu Host-Gpu) (program Program)
                          (roots (List View))
                          (expected (List (Array F64)))
                          (k I64))
      (→ String)
      (match (Pair roots expected)
        ((Pair (Cons root more) (Cons want rest))
         (let* ((got (bytes->values (read-sink gpu program k) (etype-of root)))
                (bad (find (lambda (i)
                             (not
                              (values-agree? (etype-of root) (array-ref got i) (array-ref want i))))
                           (iota (array-length want)))))
           (match bad
             ((Some i)
              (string-append "sink " (repr k) " element " (repr i) ": "
                             (f64->string (array-ref got i))
                             " not "
                             (f64->string (array-ref want i))))
             ((None) (disagreement gpu program more rest (+ k 1))))))
        (_ (string-append (repr k) " sinks agree"))))

    ;; ---- Halves ----

    ;; Halves, on a device with WGSL's `f16`, as Node's has and a page's may
    ;; not: each operation on halves against the evaluator, which rounds
    ;; each to a half as the device does; a param and sinks of an odd number
    ;; of halves, whose last word is half padding; floats converted past
    ;; 65504, an infinity, as a gradient too large for halves would be; tanh
    ;; past where e^2x overflows a float, and erf, in floats; a gradient
    ;; through halves; and products of halves in each blocking.
    (define (half-checks (gpu Host-Gpu) (out Standard-Output)) (→ (Result Unit Io-Error))
      (result-let* ((_ (write-line out (string-append "halves: " (half-agreement gpu))))
                    (_ (write-line out
                                   (string-append "half matmul: "
                                                  (blockings-agreement gpu (half-products))))))
        (write-line out (string-append "scaled fit: " (scaled-fit gpu)))))

    (define (half-params) (→ (List View))
      (list (param "x" (list 64 48) (Float))
            (param "big" (list 20000) (Float))
            (param "rows" (list 100) (Unsigned))
            (param "odd" (list 7) (Half))))

    (define half-inputs (→ (Table (Array F64))) (table-set inputs "odd" (wave 7 3.0)))

    (define (half-sinks) (→ (List View))
      (let* ((x (list-ref (half-params) 0))
             (big (convert (list-ref (half-params) 1) (Half)))
             (rows (list-ref (half-params) 2))
             (odd (list-ref (half-params) 3))
             (h (convert x (Half)))
             (half (lambda (value) (fill value (Nil) (Half))))
             (product (matmul h (transpose (narrow h 0 0 8)))))
        (list (convert (* x (scalar 1e5)) (Half))
              (* h h)
              (/ (+ h (half 0.5)) (half 3.0))
              (tensor-exp h)
              (sigmoid h)
              (tanh h)
              (erf h)
              (sqrt (absolute h))
              (power (absolute h) (half 2.5))
              (where (greater h (half 0.2)) (tensor-sin h) (half 0.0))
              (convert h (Signed))
              (sum big (list 0))
              (amax big (list 0))
              (amin (narrow h 1 3 7) (list 1))
              (mean h)
              (scatter-add (gather h rows) rows 64)
              (transpose h)
              (concat (list (narrow h 1 0 1) (narrow h 1 5 2)) 1)
              (+ odd odd)
              (sum-all odd)
              (fill 1.5 (list 3) (Half))
              (constant "three"
                        (list 3)
                        (Half)
                        (values->bytes (list->array (list 0.25 -4.0 1000.0)) (Half)))
              (tanh (* x (scalar 40.0)))
              (erf x)
              (erf (* x (scalar 1e-3)))
              (convert (list-ref (grad (sum-all (convert (square product) (Float))) (list x)) 0)
                       (Half)))))

    (define (half-agreement (gpu Host-Gpu)) (→ String)
      (let ((program (lower gpu "halves" (half-sinks) (Nil))))
        (for-each (lambda (p)
                    (let ((name (param-label p)))
                      (write-param gpu program
                                   name
                                   (values->bytes (table-value half-inputs name) (etype-of p)))))
                  (half-params))
        (run-program gpu program)
        (let ((report
               (disagreement gpu program (half-sinks) (evaluate (half-sinks) half-inputs) 0)))
          (release-program gpu program)
          report)))

    ;; Products of halves: on cooperative matrices, whole blocks and not,
    ;; batched over an operand the batch shares; one small enough to be a
    ;; product of floats, converted; and the gradients through one.
    (define (half-products) (→ (List View))
      (let* ((half (lambda (name shape seed) (convert (matrix name shape seed) (Half))))
             (z (half "z" (list 40 37) 8))
             (w (half "w" (list 37 50) 7)))
        (append (list (matmul (half "h1" (list 64 48) 9) (half "h2" (list 48 128) 10))
                      (matmul (half "a" (list 70 50) 1) (half "b" (list 50 90) 2))
                      (matmul (half "batched" (list 3 40 33) 3) (half "shared" (list 33 64) 4))
                      (matmul (half "s1" (list 5 3) 11) (half "s2" (list 3 4) 12)))
                (grad (sum-all (convert (square (matmul z w)) (Float))) (list z w)))))

    ;; A line fitted through halves with its loss scaled, from 2^16, which
    ;; doubles every 50 good steps until the gradients overflow halves: the
    ;; loss falls as in floats, some steps are skipped, and none of them
    ;; leaves an infinity in the params.
    (define (scaled-fit (gpu Host-Gpu)) (→ String)
      (let* ((x (param "points" (list 256 3) (Float)))
             (y (param "targets" (list 256 1) (Float)))
             (w (param "w" (list 3 1) (Float)))
             (b (param "b" (list 1) (Float)))
             (half (lambda (v) (convert v (Half))))
             (predicted (convert (+ (matmul (half x) (half w)) (half b)) (Float)))
             (loss (mean (square (- predicted y))))
             (scaling (new Loss-Scaling (prefix "scale") (initial 65536.0) (interval 50)))
             (grads (grad (scaled-loss scaling loss) (list w b)))
             (trained (lambda (p g) (new Trained (param p) (grad g) (rate (scalar 0.05)))))
             (step (scaled-adam-updates "adam"
                                        (adam 0.9 0.999 1e-8)
                                        scaling
                                        (list (trained w (list-ref grads 0))
                                              (trained b (list-ref grads 1)))))
             (program (lower gpu "scaled fit" (list loss (● step skipped)) (● step updates)))
             (points (wave (* 256 3) 1.0))
             (value
              (lambda (k etype) (array-ref (bytes->values (read-sink gpu program k) etype) 0))))
        (write-param gpu program "points" (values->bytes points (Float)))
        (write-param gpu program
                     "targets"
                     (values->bytes (array-generate 256 (lambda (i) (target points i))) (Float)))
        (run-program gpu program)
        (let* ((first-loss (value 0 (Float)))
               (skips (fold-left (lambda (count _)
                                   (run-program gpu program)
                                   (+ count (f64->i64 (value 1 (Unsigned)))))
                                 0
                                 (iota 1000)))
               (last-loss (value 0 (Float))))
          (release-program gpu program)
          (string-append (if (> first-loss 1.0) "from above 1" "from below 1")
                         (if (< last-loss 0.001)
                             " to below 1e-3"
                             (string-append " to " (f64->string last-loss)))
                         (if (and (> skips 0) (< skips 100))
                             ", some steps skipped"
                             (string-append ", " (repr skips) " steps skipped"))))))

    ;; ---- Profiling ----

    ;; A time for each step of the agreement program, each at least none
    ;; and under a second, as a time on the device need only plausibly be:
    ;; bytes read wrongly make a time of centuries, or one before its start.
    (define (profiled-steps (gpu Host-Gpu)) (→ String)
      (let* ((program (lower gpu "profiled" (sinks) (Nil)))
             (times (map (lambda (pair) (● pair second)) (profile-program gpu program)))
             (steps (length (● program steps))))
        (release-program gpu program)
        (cond ((not (= (length times) steps))
               (string-append (repr (length times)) " times for " (repr steps) " steps"))
              ((every? (lambda (t) (and (>= t 0.0) (< t 1.0))) times)
               "a time for each step, between 0 and 1 seconds")
              (else (string-join (map f64->string times) " ")))))

    ;; ---- Parameter updates ----

    (define (signed-words (bytes Bytes)) (→ String)
      (string-join (map (lambda (x) (repr (f64->i64 x)))
                        (array->list (bytes->values bytes (Signed))))
                   " "))

    ;; A takes B transposed, B takes A, and the sink keeps A before the swap.
    (define (swapped-params (gpu Host-Gpu)) (→ String)
      (let* ((a (param "a" (list 2 2) (Signed)))
             (b (param "b" (list 2 2) (Signed)))
             (program (lower gpu "swap" (list a)
                             (list (Pair a (transpose b))
                                   (Pair b a)))))
        (write-param gpu program "a" (values->bytes (list->array (list 1.0 2.0 3.0 4.0)) (Signed)))
        (write-param gpu program "b" (values->bytes (list->array (list 5.0 6.0 7.0 8.0)) (Signed)))
        (run-program gpu program)
        (let ((report (string-join (list (signed-words (read-param gpu program "a"))
                                         (signed-words (read-param gpu program "b"))
                                         (signed-words (read-sink gpu program 0)))
                                   " / ")))
          (release-program gpu program)
          report)))

    ;; An assignment can be the only reference to the destination.
    (define (assigned-param (gpu Host-Gpu)) (→ String)
      (let* ((a (param "a" (Nil) (Signed)))
             (program (lower gpu "assign" (Nil)
                             (list
                              (Pair a (fill 9.0 (Nil) (Signed)))))))
        (run-program gpu program)
        (let ((report (signed-words (read-param gpu program "a"))))
          (release-program gpu program)
          report)))

    ;; A param in a buffer the caller made: the program doubles it into its
    ;; sink and adds one to it, its steps encoded into the caller's own
    ;; pass. Released, it leaves the buffer, which a second program bound
    ;; to it reads back.
    (define (bound-param (gpu Host-Gpu)) (→ String)
      (let* ((a (param "a" (list 4) (Signed)))
             (buffer (create-buffer gpu (new Buffer-Descriptor
                                          (label "caller's a")
                                          (size 16)
                                          (usage (list (Storage) (Copy-Src) (Copy-Dst))))))
             (given (bound nothing-given a buffer))
             (program (lower-with gpu "bound"
                                  (list (+ a a))
                                  (list
                                   (Pair a (+ a (fill 1.0 (list 4) (Signed)))))
                                  given))
             (encoder (create-command-encoder gpu))
             (pass (begin-compute-pass gpu encoder)))
        (write-buffer gpu
                      buffer
                      0
                      (values->bytes (list->array (list 1.0 2.0 3.0 4.0)) (Signed)))
        (encode-steps gpu pass program)
        (end-compute-pass gpu pass)
        (submit gpu (list (finish gpu encoder)))
        (let ((doubled (signed-words (read-sink gpu program 0))))
          (release-program gpu program)
          (let* ((reader (lower-with gpu "reader" (list a) (Nil) given))
                 (_ (run-program gpu reader))
                 (kept (signed-words (read-sink gpu reader 0))))
            (release-program gpu reader)
            (string-append doubled " / " kept)))))

    ;; ---- Training ----

    ;; y = 2 x0 - 3 x1 + 0.5 x2 + 1 over 256 points, fitted from zeros.

    (define (fitted-line (gpu Host-Gpu)) (→ String)
      (let* ((x (param "points" (list 256 3) (Float)))
             (y (param "targets" (list 256 1) (Float)))
             (w (param "w" (list 3 1) (Float)))
             (b (param "b" (list 1) (Float)))
             (loss (mean (square (- (+ (matmul x w) b) y))))
             (grads (grad loss (list w b)))
             (updates (adam-updates "adam"
                                    (adam 0.9 0.999 1e-8)
                                    (list (new Trained
                                            (param w)
                                            (grad (list-ref grads 0))
                                            (rate (scalar 0.05)))
                                          (new Trained
                                            (param b)
                                            (grad (list-ref grads 1))
                                            (rate (scalar 0.05))))))
             (program (lower gpu "fit" (list loss) updates))
             (points (wave (* 256 3) 1.0)))
        (write-param gpu program "points" (values->bytes points (Float)))
        (write-param gpu program
                     "targets"
                     (values->bytes (array-generate 256 (lambda (i) (target points i))) (Float)))
        (run-program gpu program)
        (let ((first-loss (array-ref (bytes->values (read-sink gpu program 0) (Float)) 0)))
          (for-each (lambda (_) (run-program gpu program)) (iota 1000))
          (let ((last-loss (array-ref (bytes->values (read-sink gpu program 0) (Float)) 0))
                (b-value (array-ref (bytes->values (read-param gpu program "b") (Float)) 0)))
            (release-program gpu program)
            (string-append (if (> first-loss 1.0) "from above 1" "from below 1")
                           (if (< last-loss 0.0001)
                               " to below 1e-4"
                               (string-append " to " (f64->string last-loss)))
                           ", b "
                           (f64->string (/ (round (* b-value 100.0)) 100.0)))))))

    (define (target (points (Array F64)) (i I64)) (→ F64)
      (+ 1.0
         (+ (* 2.0 (array-ref points (* 3 i)))
            (+ (* -3.0 (array-ref points (+ (* 3 i) 1)))
               (* 0.5 (array-ref points (+ (* 3 i) 2)))))))

    ))
