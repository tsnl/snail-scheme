;; Tensor graphs on the CPU: views that slice, transpose and broadcast
;; without a node; each kind of node evaluated; every gradient `grad`
;; builds checked against finite differences of the evaluated loss; and
;; fused graphs, which compute exactly what they fused.
(import
 (snail core base)
 (snail core io)
 (snail core table)
 (only (snail shell math) half-bits)
 (rename (snail shell tensor)
         (exp tensor-exp)
         (log tensor-log)
         (sin tensor-sin)
         (cos tensor-cos))
 (snail shell tensor)
 (snail shell tensor lower))

;; ---- Printing ----

(define (rounded-text (x F64)) (→ String)
  (let ((r (/ (i64->f64 (f64->i64 (round (* x 1000.0)))) 1000.0)))
    (f64->string (if (= r 0.0) 0.0 r))))

(define (show-values (out Standard-Output) (label String) (values (Array F64)))
  (→ (Result Unit Io-Error))
  (write-line out
              (string-append label ": " (string-join (map rounded-text (array->list values)) " "))))

(define (show-shape (out Standard-Output) (label String) (view View)) (→ (Result Unit Io-Error))
  (write-line out (string-append label ": " (string-join (map repr (shape-of view)) "x"))))

;; ---- Inputs ----

(define (ramp (count I64) (scale F64) (shift F64)) (→ (Array F64))
  (array-generate count (lambda (i) (f32-round (+ shift (* scale (i64->f64 i)))))))

(define (f32-round (x F64)) (→ F64) (f32->f64 (f64->f32 x)))

(define (inputs-of (pairs (List (Pair String (Array F64))))) (→ (Table (Array F64)))
  (fold-left (lambda (table pair) (table-set table (● pair first) (● pair second)))
             (empty-table)
             pairs))

(define (only-value (roots (List View)) (inputs (Table (Array F64)))) (→ (Array F64))
  (list-ref (evaluate roots inputs) 0))

;; ---- Views and kinds ----

;; Reusing the caller's upload bytes and label must preserve both constants.
(define (constants (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((bytes (values->bytes (list->array (list 2.0)) (Signed)))
         (a (constant "weight" (Nil) (Signed) bytes)))
    (array-set! bytes 0 (i32->u8 5))
    (let ((b (constant "weight" (Nil) (Signed) bytes)))
      (show-values out "constants" (only-value (list (stack (list a b) 0)) (empty-table))))))

(define (views (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 2 3) (Float)))
         (inputs (inputs-of (list (Pair "x" (ramp 6 1.0 0.0))))))
    (result-let* ((_ (show-values out "x" (only-value (list x) inputs)))
                  (_ (show-values out "transpose" (only-value (list (transpose x)) inputs)))
                  (_ (show-values out "narrow" (only-value (list (narrow x 1 1 2)) inputs)))
                  (_ (show-values out "row sums" (only-value (list (sum x (list 1))) inputs)))
                  (_ (show-shape out "row sums" (sum x (list 1))))
                  (_ (show-values out
                                  "broadcast add"
                                  (only-value (list (+ x (param "x" (list 2 3) (Float)))) inputs)))
                  (_
                   (show-values out "column add" (only-value (list (+ x (narrow x 0 0 1))) inputs)))
                  (_ (show-values out "matmul" (only-value (list (matmul x (transpose x))) inputs)))
                  (_ (show-values out "max" (only-value (list (amax x (list 0 1))) inputs)))
                  (_ (show-values out "where"
                                  (only-value
                                   (list (where (greater x (fill 2.5 (Nil) (Float))) x (negate x)))
                                   inputs)))
                  (_ (show-values out
                                  "concat"
                                  (only-value (list (concat (list x (narrow x 1 0 1)) 1)) inputs))))
      (show-shape out "stack" (stack (list x x x) 2)))))

(define (rows (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 3 2) (Float)))
         (i (param "i" (list 4) (Unsigned)))
         (inputs (inputs-of (list (Pair "x" (ramp 6 1.0 0.0))
                                  (Pair "i" (list->array (list 2.0 0.0 2.0 1.0)))))))
    (result-let* ((_ (show-values out "gather" (only-value (list (gather x i)) inputs)))
                  (_ (show-values out
                                  "scatter-add"
                                  (only-value (list (scatter-add (gather x i) i 3)) inputs)))
                  (_ (show-values out "scan" (only-value (list (exclusive-scan i)) inputs)))
                  (_ (let ((sorted (sort-pairs i
                                               (convert (narrow (reshape x (list 6)) 0 0 4)
                                                        (Unsigned))
                                               8)))
                       (result-let* ((_ (show-values out
                                                     "sorted keys"
                                                     (only-value (list (● sorted first)) inputs))))
                         (show-values out
                                      "sorted values"
                                      (only-value (list (● sorted second)) inputs))))))
      (show-values out "bytes"
                   (bytes->values (values->bytes (list->array (list 1.5 -2.0)) (Float)) (Float))))))

;; Indices of any shape, read in order: a gather by a 2 x 2 view and by a
;; column of a wider view, which takes no copy, and a scatter by a 2 x 2.
(define (index-shapes (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 3 2) (Float)))
         (i (param "i" (list 2 3) (Unsigned)))
         (inputs (inputs-of (list (Pair "x" (ramp 6 1.0 0.0))
                                  (Pair "i" (list->array (list 2.0 1.0 0.0 1.0 2.0 2.0))))))
         (column (gather x (narrow i 1 1 1))))
    (result-let* ((_ (show-values out
                                  "gather by 2x2"
                                  (only-value (list (gather x (narrow i 1 0 2))) inputs)))
                  (_ (show-values out "gather by a column" (only-value (list column) inputs)))
                  (_ (show-shape out "gather by a column" column))
                  (_ (write-line out (string-append "gather by a column: "
                                                    (repr (length (toposort (list column))))
                                                    " nodes"))))
      (show-values out
                   "scatter by 2x2"
                   (only-value
                    (list (scatter-add (reshape (narrow (reshape x (list 6)) 0 0 4) (list 4 1))
                                       (reshape (narrow (reshape i (list 6)) 0 0 4) (list 2 2))
                                       3))
                    inputs)))))

;; Conversions, quotients, rounding and shifts as WGSL computes them: a
;; float saturates into an integer type, at the bounds a float holds; an
;; integer quotient by zero is the dividend; a tie rounds to even; and a
;; shift takes its amount's low five bits.
(define (as-wgsl (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 5) (Float)))
         (n (param "n" (list 3) (Signed)))
         (d (param "d" (list 3) (Signed)))
         (inputs (inputs-of
                  (list (Pair "x" (list->array (list -1.5 0.5 2.5 5e9 -3e9)))
                        (Pair "n" (list->array (list 7.0 -7.0 -7.0)))
                        (Pair "d" (list->array (list 0.0 2.0 0.0)))))))
    (result-let* ((_ (show-values out
                                  "u32 of floats"
                                  (only-value (list (convert x (Unsigned))) inputs)))
                  (_ (show-values out
                                  "i32 of floats"
                                  (only-value (list (convert x (Signed))) inputs)))
                  (_ (show-values out "i32 quotients" (only-value (list (/ n d)) inputs)))
                  (_ (show-values out "rounded" (only-value (list (round x)) inputs)))
                  (_ (show-values out
                                  "u32 shifted left 33"
                                  (only-value (list (binary (Shift-Left)
                                                            (bitcast n (Unsigned))
                                                            (fill 33.0 (Nil) (Unsigned))))
                                              inputs))))
      (show-values out
                   "i32 shifted right 33"
                   (only-value (list (binary (Shift-Right) n (fill 33.0 (Nil) (Signed))))
                               inputs)))))

;; Floats rounded to binary16 two to a u32, low half first, and read back
;; by `halves`: rounding to even, the largest half, ties past it to
;; infinity, subnormals, and under half the smallest, zero.
(define (halves-line (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((floats (list 1.0
                       -2.0
                       0.1
                       65504.0
                       65519.0
                       65520.0
                       1e5
                       5.960464477539063e-8
                       2.9802322387695312e-8
                       4.5e-8
                       6.103515625e-5
                       0.333333
                       (negate 0.0)
                       0.0))
         (bits (map (lambda (x) (half-bits (f64->f32 x))) floats))
         (words (map (lambda (j)
                       (i64->f64 (i64-or (list-ref bits (* 2 j))
                                         (i64-shift-left (list-ref bits (+ (* 2 j) 1)) 16))))
                     (iota 7)))
         (w (param "words" (list 7) (Unsigned)))
         (inputs (inputs-of (list (Pair "words" (list->array words))))))
    (write-line out
                (string-append "halves: "
                               (string-join (map f64->string
                                                 (array->list
                                                  (only-value (list (halves w)) inputs)))
                                            " ")))))

;; Rows kept by a filter: their indices packed to the front, 1 for each
;; live row, the count, and the kept rows gathered, zero past the count.
(define (filtered-rows (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((keep (param "keep" (list 6) (Float)))
         (x (param "x" (list 6 2) (Float)))
         (inputs (inputs-of (list (Pair "keep" (list->array (list 0.0 1.0 2.0 0.0 -1.0 0.0)))
                                  (Pair "x" (ramp 12 1.0 0.0)))))
         (f (filter-rows keep))
         (rows (kept-rows f x)))
    (result-let* ((_ (show-values out "kept ids" (only-value (list (● f ids)) inputs)))
                  (_ (show-values out "kept live" (only-value (list (● f live)) inputs)))
                  (_ (show-values out "kept count" (only-value (list (● f count)) inputs))))
      (show-values out "kept rows" (only-value (list rows) inputs)))))

;; ---- Gradients ----

;; Float params are uploaded as f32. Adding one at 2^24 rounds back to
;; 2^24 on each step of a sequential reduction or scatter.
;; Floats converted to halves: to the nearest, a tie to the even one,
;; and past 65504 an infinity of its sign; halves added in halves; a
;; product of halves summed in floats and rounded once; a sum of more
;; ones than halves count to, and a mean of more than a half holds,
;; both in floats; and halves as their bytes, two each.
(define (half-values (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 8) (Float)))
         (a (param "a" (list 1 2) (Float)))
         (b (param "b" (list 2 1) (Float)))
         (half (lambda (v) (convert v (Half))))
         (float (lambda (v) (convert v (Float))))
         (inputs (inputs-of (list (Pair "x"
                                        (list->array (list 1.0
                                                           0.1
                                                           65519.0
                                                           65520.0
                                                           1e5
                                                           -1e5
                                                           2.9802322387695312e-8
                                                           0.333333)))
                                  (Pair "a" (list->array (list 0.1 0.333333)))
                                  (Pair "b" (list->array (list 3.0 3.0))))))
         (results (evaluate (list (float (half x))
                                  (float (+ (half x) (half x)))
                                  (float (matmul (half a) (half b)))
                                  (float (sum-all (fill 1.0 (list 4096) (Half))))
                                  (float (mean (fill 1.0 (list 100000) (Half)))))
                            inputs))
         (bytes (values->bytes (list->array (list 1.5 -2.0 65504.0)) (Half))))
    (result-let* ((_ (exact-values out "f16 of f32" (list-ref results 0)))
                  (_ (exact-values out "f16 doubled" (list-ref results 1)))
                  (_ (exact-values out
                                   "f16 product, sum, mean"
                                   (list->array (map (lambda (r) (array-ref r 0))
                                                     (list-tail results 2))))))
      (exact-values out
                    (string-append "f16 bytes: " (repr (array-length bytes)))
                    (bytes->values bytes (Half))))))

;; tanh and erf in floats and in halves, and their gradients, through
;; halves too: a loss in floats of a product of halves hands each half
;; its gradient as a half, and each float its own as a float.
(define (tanh-erf (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 7) (Float)))
         (w (param "w" (list 3 2) (Float)))
         (b (param "b" (list 2) (Float)))
         (y (param "y" (list 4 3) (Float)))
         (inputs (inputs-of (list (Pair "x" (list->array (list -30.0 -1.0 0.0 1e-8 0.5 1.0 30.0)))
                                  (Pair "w" (ramp 6 0.2 -0.4))
                                  (Pair "b" (ramp 2 0.5 0.1))
                                  (Pair "y" (ramp 12 0.1 -0.5)))))
         (half (lambda (v) (convert v (Half))))
         (results (evaluate (list (tanh x)
                                  (erf x)
                                  (convert (tanh (half x)) (Float))
                                  (convert (erf (half x)) (Float)))
                            inputs))
         (loss (sum-all (* (tanh (matmul y w)) (erf b))))
         (through (sum-all (convert (* (half w) (fill 3.0 (list 3 2) (Half))) (Float))))
         (dw (list-ref (grad through (list w)) 0)))
    (result-let* ((_ (show-values out "tanh" (list-ref results 0)))
                  (_ (show-values out "erf" (list-ref results 1)))
                  (_ (exact-values out
                                   "erf near 0"
                                   (list->array (list (array-ref (list-ref results 1) 3)))))
                  (_ (show-values out "f16 tanh" (list-ref results 2)))
                  (_ (show-values out "f16 erf" (list-ref results 3)))
                  (_ (check out "tanh erf dw" loss w inputs))
                  (_ (check out "tanh erf db" loss b inputs)))
      (show-values out
                   (string-append "f16 product dw, " (etype-wgsl (etype-of dw)))
                   (only-value (list dw) inputs)))))

;; Loss scaling: a gradient through halves that a half flushes to zero
;; unscaled, kept by a scaled loss; a step whose gradient overflows
;; halves, skipped, every update keeping its param and the scale
;; halving; and a good step ending the interval, which doubles it.
(define (loss-scaling (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((w (param "w" (list 2) (Float)))
         (scaling (new Loss-Scaling (prefix "scale") (initial 1024.0) (interval 3)))
         (h (convert w (Half)))
         (tiny (* (scalar 1e-8) (sum-all (convert h (Float)))))
         (loss (sum-all (convert (* h h) (Float))))
         (step (scaled-adam-updates "adam"
                                    (adam 0.9 0.999 1e-8)
                                    scaling
                                    (list (new Trained
                                            (param w)
                                            (grad
                                             (list-ref (grad (scaled-loss scaling loss) (list w))
                                                       0))
                                            (rate (scalar 0.1))))))
         (start (lambda (values good)
                  (inputs-of (list (Pair "w" (list->array values))
                                   (Pair "scale/exponent" (list->array (list 0.0)))
                                   (Pair "scale/good" (list->array (list good)))
                                   (Pair "adam/step" (list->array (list 0.0)))
                                   (Pair "adam/m/w" (list->array (list 0.0 0.0)))
                                   (Pair "adam/v/w" (list->array (list 0.0 0.0)))))))
         (after (lambda (inputs)
                  (evaluate (Cons (convert (● step skipped) (Float))
                                  (map (lambda (u) (● u second)) (● step updates)))
                            inputs)))
         (shown (lambda (label inputs)
                  (exact-values out
                                (string-append label ": skipped, step, m, v, w, exponent, good")
                                (list->array (concatenate (map array->list (after inputs))))))))
    (result-let* ((_ (exact-values out
                                   "tiny gradient, unscaled then scaled"
                                   (list->array
                                    (append (array->list (only-value (grad tiny (list w))
                                                                     (start (list 1.0 2.0) 0.0)))
                                            (array->list
                                             (only-value
                                              (list (/ (list-ref (grad (scaled-loss scaling
                                                                                    tiny)
                                                                       (list w))
                                                                 0)
                                                       (loss-scale scaling)))
                                              (start (list 1.0 2.0) 0.0)))))))
                  (_ (shown "overflowed" (start (list 300.0 1.0) 0.0))))
      (shown "third good" (start (list 0.5 -0.25) 2.0)))))

(define (exact-values (out Standard-Output) (label String) (values (Array F64)))
  (→ (Result Unit Io-Error))
  (write-line out
              (string-append label ": " (string-join (map f64->string (array->list values)) " "))))

;; A product large enough to be a matrix product node, against the same
;; sum of products written out, in floats, and in halves, whose sum the
;; node takes in floats and rounds once.
(define (large-product (out Standard-Output) (etype Etype)) (→ (Result Unit Io-Error))
  (let* ((a (param "a" (list 40 37) (Float)))
         (b (param "b" (list 37 50) (Float)))
         (wave (lambda (n s)
                 (array-generate n
                                 (lambda (i) (/ (i64->f64 (- (modulo (* (+ i s) 31) 17) 8)) 4.0)))))
         (inputs (table-set (table-set (empty-table) "a" (wave 1480 1)) "b" (wave 1850 2)))
         (product (matmul (convert a etype) (convert b etype)))
         (written (convert (sum (* (unsqueeze a 2) (unsqueeze b 0)) (list 1)) etype))
         (results (evaluate (list (convert product (Float)) (convert written (Float))) inputs))
         (same (every? (lambda (i)
                         (= (array-ref (list-ref results 0) i) (array-ref (list-ref results 1) i)))
                       (iota 2000))))
    (write-line out (string-append "large "
                                   (etype-wgsl etype)
                                   " product: "
                                   (match (● product node kind)
                                     ((Matrix-Product) "a matrix product node")
                                     (_ "another node"))
                                   (if same ", the same values" ", other values")))))

(define (precision (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 17) (Float)))
         (values
          (list->array (append (list 16777217.0 1.0 -16777216.0) (map (lambda (_) 0.0) (iota 14)))))
         (inputs (table-set (empty-table) "x" values))
         (results (evaluate (list (narrow x 0 0 1) (sum-all x)
                                  (scatter-add x (fill 0.0 (list 17) (Unsigned)) 1)) inputs)))
    (show-values out
                 "f32 input, sum, scatter"
                 (list->array (map (lambda (a) (array-ref a 0)) results)))))

(define (discrete-gradients (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 2) (Float)))
         (inputs (table-set (empty-table) "x" (list->array (list 0.0 3.0))))
         (power-loss (sum-all (power x (scalar 0.0))))
         (live-loss (sum-all (● (filter-rows x) live))))
    (result-let* ((_ (show-values out "x^0 dx" (only-value (grad power-loss (list x)) inputs))))
      (show-values out "live mask dx" (only-value (grad live-loss (list x)) inputs)))))

;; Each element of `x`'s gradient beside the central difference of the
;; loss, nudging that element.

(define (check (out Standard-Output)
               (label String)
               (loss View)
               (x View)
               (inputs (Table (Array F64))))
  (→ (Result Unit Io-Error))
  (let* ((name (match (● x node kind)
                 ((Param name) name)
                 (_ (panic "check: x must be a param"))))
         (base (match (table-ref inputs name)
                 ((Some values) values)
                 ((None) (panic "check: no input"))))
         (analytic (only-value (grad loss (list x)) inputs))
         (worst (fold-left max 0.0
                           (map (lambda (k)
                                  (abs
                                   (- (array-ref analytic k) (difference loss name base k inputs))))
                                (iota (array-length base))))))
    (write-line out (string-append label
                                   ": "
                                   (if (< worst 0.02)
                                       "agrees"
                                       (string-append "off by " (f64->string worst)))))))

(define (difference (loss View)
                    (name String)
                    (base (Array F64))
                    (k I64)
                    (inputs (Table (Array F64))))
  (→ F64)
  (let ((at (lambda (delta)
              (array-ref (only-value (list loss)
                                     (table-set inputs
                                                name
                                                (array-generate (array-length base)
                                                                (lambda (i)
                                                                  (if (= i k)
                                                                      (+ (array-ref base i) delta)
                                                                      (array-ref base i))))))
                         0)))
        (h 0.01))
    (/ (- (at h) (at (negate h))) (* 2.0 h))))

(define (gradients (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 4 3) (Float)))
         (w (param "w" (list 3 2) (Float)))
         (b (param "b" (list 2) (Float)))
         (y (param "y" (list 4 2) (Float)))
         (inputs (inputs-of (list (Pair "x" (ramp 12 0.1 -0.5))
                                  (Pair "w" (ramp 6 0.2 -0.4))
                                  (Pair "b" (ramp 2 0.5 0.1))
                                  (Pair "y" (ramp 8 0.3 -1.05)))))
         (fit (mean (square (- (+ (matmul x w) b) y))))
         (smooth (sum-all (* (sigmoid (matmul x w)) (tensor-exp (* (scalar 0.5) (tensor-sin b))))))
         (sliced
          (sum-all (* (narrow (transpose w) 1 1 2) (transpose (narrow (narrow x 0 0 2) 1 1 2)))))
         (picked (sum-all (absolute (- (amax (matmul x w) (list 1)) (amin y (list 1))))))
         (stacked (sum-all (square (concat (list (narrow w 1 0 1)
                                                 (* w (narrow w 1 1 1))
                                                 (transpose (narrow x 0 0 2)))
                                           1)))))
    (result-let* ((_ (check out "fit dw" fit w inputs))
                  (_ (check out "fit db" fit b inputs))
                  (_ (check out "fit dx" fit x inputs))
                  (_ (check out "smooth dw" smooth w inputs))
                  (_ (check out "smooth db" smooth b inputs))
                  (_ (check out "sliced dw" sliced w inputs))
                  (_ (check out "sliced dx" sliced x inputs))
                  (_ (check out "picked dw" picked w inputs))
                  (_ (check out "picked dy" picked y inputs))
                  (_ (check out "stacked dw" stacked w inputs))
                  (_ (check out "stacked dx" stacked x inputs))
                  (_ (check out "tiled dx" (sum-all (square (gram (narrow x 0 0 2)))) x inputs))
                  (_ (check out
                            "filled dw"
                            (sum-all (square (matmul (fill 0.5 (list 4 3) (Float)) w)))
                            w
                            inputs)))
      (show-shape out "fit dx" (list-ref (grad fit (list x)) 0)))))

(define (rows-gradient (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 3 2) (Float)))
         (i (param "i" (list 4) (Unsigned)))
         (inputs (inputs-of (list (Pair "x" (ramp 6 0.25 -0.5))
                                  (Pair "i" (list->array (list 2.0 0.0 2.0 1.0))))))
         (loss (sum-all (square (gather x i)))))
    (result-let* ((_ (check out "gather dx" loss x inputs)))
      (show-values out "gather dx" (only-value (grad loss (list x)) inputs)))))

;; Views that read no elements hand back no share: an empty slice beside
;; a one-element one at the same offset, and a slice of an empty port.
(define (empty-gradients (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 3) (Float)))
         (e (param "e" (list 0 3) (Float)))
         (inputs (inputs-of (list (Pair "x" (ramp 3 1.0 0.0))
                                  (Pair "e" (ramp 0 1.0 0.0)))))
         (beside (+ (sum-all (narrow x 0 0 0)) (sum-all (narrow x 0 0 1))))
         (de (list-ref (grad (sum-all (narrow e 1 1 1)) (list e)) 0)))
    (result-let* ((_ (show-values out
                                  "empty beside one dx"
                                  (only-value (grad beside (list x)) inputs))))
      (write-line out
                  (string-append "empty port dx: "
                                 (string-join (map repr (shape-of de)) "x")
                                 ", "
                                 (repr (array-length (only-value (list de) inputs)))
                                 " values")))))

;; A body of several operations differentiated as one expression: a
;; row's elements picked apart, combined, and packed again, whose gradient
;; is one map; and a map of two ports, the loss reading one of them, whose
;; other adds nothing, then both.
(define (expression-gradients (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 4 3) (Float)))
         (inputs (inputs-of (list (Pair "x" (ramp 12 0.1 -0.5)))))
         (row (Load 0 (Float) (list 3)))
         (at (lambda (i) (Apply (Pick (list i)) (list row) (Float) (Nil))))
         (k (lambda (c) (Literal c (Float))))
         (of (lambda (op a) (Apply op (list a) (Float) (Nil))))
         (on (lambda (op a b) (Apply op (list a b) (Float) (Nil))))
         (u (at 0))
         (v (at 1))
         (w (at 2))
         (body (Apply (Pack)
                      (list (k 0.0)
                            (on (Mul) (k 1.5) (on (Mul) u v))
                            (on (Sub) (on (Mul) w w) (of (Sqrt) (on (Add) (on (Mul) u u) (k 1.0))))
                            (on (Div) (of (Exp) v) (on (Add) (on (Mul) w w) (k 2.0)))
                            (on (Max) u (on (Mul) v w)))
                      (Float)
                      (list 5)))
         (one (mapped body (list x) (list 4)))
         (two (mapped-ports (list body (on (Mul) u (of (Sin) w))) (list x) (list 4)))
         (first-port (node-view two (map-port-name 0)))
         (second-port (node-view two (map-port-name 1)))
         (loss (sum-all (square one))))
    (result-let* ((_ (check out "one map dx" loss x inputs))
                  (_ (check out "two ports, one read, dx" (sum-all (square first-port)) x inputs))
                  (_ (check out
                            "two ports dx"
                            (+ (sum-all (square first-port)) (sum-all second-port))
                            x
                            inputs)))
      (write-line out
                  (string-append "one map dx: "
                                 (repr (length (toposort (grad loss (list x)))))
                                 " nodes, "
                                 (repr (length (toposort (list loss))))
                                 " in the loss")))))

;; Gradients the single rules once missed: a power at 0; the largest of
;; tied elements, folded and reduced, whose gradient they share; a body
;; of one pick, and of one pack into a 2 x 2 tile; and a matrix product
;; inside a body, of tiles and of a row.
(define (body-gradients (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 4 3) (Float)))
         (p (param "p" (list 2 4) (Float)))
         (q (param "q" (list 4 2 2) (Float)))
         (inputs (inputs-of (list (Pair "x" (ramp 12 0.1 -0.5))
                                  (Pair "p" (ramp 8 0.2 -0.7))
                                  (Pair "q" (ramp 16 -0.1 0.8)))))
         (column (narrow x 1 0 1))
         (load (lambda (k tile) (Load k (Float) tile)))
         (on (lambda (op a b tile) (Apply op (list a b) (Float) tile)))
         (picked
          (mapped (Apply (Pick (list 1)) (list (load 0 (list 3))) (Float) (Nil)) (list x) (list 4)))
         (tile (mapped (Apply (Pack) (map (lambda (k) (load k (Nil))) (iota 4)) (Float) (list 2 2))
                       (map (lambda (k) (reshape (narrow p 1 k 1) (list 2))) (iota 4))
                       (list 2)))
         (a (reshape p (list 2 2 2)))
         (b (reshape (narrow (reshape q (list 16)) 0 0 8) (list 2 2 2)))
         (tiles (mapped (on (Add) (on (Product) (load 0 (list 2 2)) (load 1 (list 2 2)) (list 2 2))
                            (load 0 (list 2 2))
                            (list 2 2))
                        (list a b)
                        (list 2)))
         (row (mapped (on (Mul) (on (Product) (load 0 (list 2)) (load 1 (list 2 2)) (list 2))
                          (load 0 (list 2))
                          (list 2))
                      (list (reshape p (list 4 2)) q)
                      (list 4))))
    (result-let* ((_ (show-values out
                                  "power dx"
                                  (only-value
                                   (grad (sum-all (power (absolute x) (scalar 2.0))) (list x))
                                   inputs)))
                  (_ (check out "power dx" (sum-all (power (absolute x) (scalar 2.0))) x inputs))
                  (_ (check out
                            "tied fold dx"
                            (sum-all (amax (broadcast-to column (list 4 3)) (list 1)))
                            x
                            inputs))
                  (_ (check out
                            "tied reduction dx"
                            (sum-all (amax (broadcast-to column (list 4 20)) (list 1)))
                            x
                            inputs))
                  (_ (check out "one pick dx" (sum-all (square picked)) x inputs))
                  (_ (check out "one 2x2 pack dp" (sum-all (square tile)) p inputs))
                  (_ (check out "product in a body dp" (sum-all (square tiles)) p inputs))
                  (_ (check out "product in a body dq" (sum-all (square tiles)) q inputs))
                  (_ (check out "row product in a body dp" (sum-all (square row)) p inputs)))
      (check out "row product in a body dq" (sum-all (square row)) q inputs))))

;; ---- Fusion ----

;; A fused graph computes exactly what it fused, since the evaluator rounds
;; each operation as the GPU does, with the nodes it needs left.

(define (fused-line (out Standard-Output) (label String) (root View) (inputs (Table (Array F64))))
  (→ (Result Unit Io-Error))
  (let* ((fused (list-ref (fuse (list root)) 0))
         (same (every? (lambda (pair) (= (● pair first) (● pair second)))
                       (zip (array->list (only-value (list root) inputs))
                            (array->list (only-value (list fused) inputs))))))
    (write-line out (string-append label
                                   ": "
                                   (repr (length (toposort (list root))))
                                   " nodes, fused "
                                   (repr (length (toposort (list fused))))
                                   (if same ", the same values" ", other values")))))

(define (fusion (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((x (param "x" (list 2 3) (Float)))
         (inputs (inputs-of (list (Pair "x" (ramp 6 0.25 -0.5))))))
    (result-let* ((_
                   (fused-line out "chain" (tensor-exp (+ (* x (scalar 2.0)) (scalar 1.0))) inputs))
                  (_ (fused-line out "transposed" (+ (transpose (* x x)) (scalar 1.0)) inputs))
                  (_ (fused-line out
                                 "narrowed"
                                 (* (narrow (tensor-exp x) 1 1 2) (scalar 3.0))
                                 inputs))
                  (_ (fused-line out
                                 "broadcast"
                                 (* x (broadcast-to (tensor-exp (narrow x 1 0 1)) (list 2 3)))
                                 inputs))
                  (_ (fused-line out "converted"
                                 (convert
                                  (* (convert (greater x (scalar 0.0)) (Unsigned))
                                     (fill 3.0 (Nil) (Unsigned)))
                                  (Float))
                                 inputs))
                  (_ (fused-line out
                                 "merged"
                                 (* (reshape (tensor-exp (transpose x)) (list 6)) (scalar 2.0))
                                 inputs))
                  (_ (fused-line out "reduced" (sum (tensor-exp x) (list 1)) inputs))
                  (_ (fused-line out "across" (sum (tensor-exp x) (list 0)) inputs))
                  (_ (fused-line out "product" (matmul (tensor-exp x) (transpose (* x x))) inputs))
                  (_ (fused-line out
                                 "shared"
                                 (+ (tensor-exp x) (* (tensor-exp x) (tensor-exp x)))
                                 inputs))
                  (_ (fused-line out "tiled" (gram x) inputs))
                  (_ (fused-line out "picked"
                                 (* (narrow (reshape (gram x) (list 2 9)) 1 4 1)
                                    (narrow (tensor-exp x) 1 0 1))
                                 inputs))
                  (_ (let ((wide (param "wide" (list 2 20) (Float))))
                       (fused-line out "kept"
                                   (kept-once wide)
                                   (inputs-of (list (Pair "wide" (ramp 40 0.05 -1.0))))))))
      (let ((a (param "a" (list 2 3 3) (Float)))
            (b (param "b" (list 2 3 3) (Float))))
        (fused-line out "picked thrice"
                    (picked-thrice a b)
                    (inputs-of (list (Pair "a" (ramp 18 0.1 -0.9))
                                     (Pair "b" (ramp 18 -0.05 0.4)))))))))

;; Each row's tile of three packed rows, scaled by the row, times its
;; transpose: a pack, a map and a product of tiles, which fuse into one
;; kernel, each thread computing its row's 3 x 3 tile.
(define (gram (x View)) (→ View)
  (let* ((rows (concat (list (tensor-exp x) (* x x) (+ x (scalar 1.0))) 1))
         (m (* (reshape rows (list 2 3 3)) (unsqueeze x 1))))
    (matmul m (transpose m))))

;; A sum of two reductions that two kernels read is written once: taking
;; it into both would keep both reductions' buffers alive until the second.
;; Their spans of 20 are too long to fold as tiles.
(define (kept-once (x View)) (→ View)
  (let ((p (+ (sum (* x x) (list 1)) (amax x (list 1)))))
    (+ (tensor-exp p) (sum (* p x) (list 1)))))

;; A product of two params that three kernels each pick one element of is
;; written once: taking it into each would read both params' tiles in all
;; three, more than its own kernel reads and writes. A concat along the
;; first axis keeps the three kernels apart.
(define (picked-thrice (a View) (b View)) (→ View)
  (let ((p (reshape (matmul a b) (list 2 9))))
    (concat
     (list (tensor-exp (narrow p 1 0 1)) (square (narrow p 1 4 1)) (absolute (narrow p 1 8 1)))
     0)))

;; Eight params summed: a kernel binds at most seven buffers besides its
;; port, so the sum is two maps. And a chain whose every step reads the
;; last three times: as a tree its body triples each step, far past 256
;; expressions, but its distinct expressions, which lowering emits, are
;; two a step, so it is one kernel. Fourteen steps pass the largest tree
;; a body may be, and fuse into a few kernels, quickly.
(define (fusion-limits (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((names (map (lambda (k) (string-append "p" (repr k))) (iota 8)))
         (ps (map (lambda (name) (param name (list 4) (Float))) names))
         (inputs (inputs-of (map-indexed (lambda (k name)
                                           (Pair name (ramp 4 1.0 (i64->f64 k))))
                                         names))))
    (result-let* ((_ (fused-line out
                                 "eight params"
                                 (fold-left + (list-ref ps 0) (list-drop ps 1))
                                 inputs)))
      (result-let* ((_ (fused-line out
                                   "shared chain"
                                   (fold-left (lambda (v _) (+ (* v v) v))
                                              (* (scalar 0.1) (list-ref ps 0))
                                              (iota 8))
                                   inputs)))
        (fused-line out
                    "longer shared chain"
                    (fold-left (lambda (v _) (+ (* v v) v))
                               (* (scalar 0.1) (list-ref ps 0))
                               (iota 14))
                    inputs)))))

;; Updates whose maps read each other's values whole, as Adam's do, fused:
;; the map reading the others writes them too, so their ports are one
;; kernel's. Read in another order, a value keeps its own kernel.
(define (written-ports (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((names (list "p" "m" "v" "g"))
         (ps (map (lambda (name) (param name (list 4 3) (Float))) names))
         (p (list-ref ps 0))
         (m (list-ref ps 1))
         (v (list-ref ps 2))
         (g (list-ref ps 3))
         (inputs (inputs-of (map-indexed (lambda (k name)
                                           (Pair name (ramp 12 0.05 (* 0.1 (i64->f64 k)))))
                                         names)))
         (m2 (+ (* (scalar 0.9) m) (* (scalar 0.1) g)))
         (v2 (+ (* (scalar 0.999) v) (* (scalar 0.001) (square g))))
         (p2 (- p (/ (* (scalar 0.01) m2) (+ (sqrt v2) (scalar 1e-8)))))
         (turned (concat (list (narrow m2 0 2 2) (narrow m2 0 0 2)) 0)))
    (result-let* ((_ (updates-line out
                                   "adam"
                                   (list (Pair m m2)
                                         (Pair v v2)
                                         (Pair p p2))
                                   inputs))
                  (_ (updates-line out
                                   "reordered"
                                   (list (Pair m m2)
                                         (Pair g (- g turned)))
                                   inputs)))
      (later-line out m g inputs))))

;; A map reading a producer whole, which a gather after it reads too: the
;; map writes the producer's port, which the gather then reads.
(define (later-line (out Standard-Output) (m View) (g View) (inputs (Table (Array F64))))
  (→ (Result Unit Io-Error))
  (let* ((shared (+ (* m m) g))
         (sum (+ shared (scalar 1.0)))
         (rows (gather shared
                       (constant "rows"
                                 (list 2)
                                 (Unsigned)
                                 (values->bytes (list->array (list 3.0 0.0)) (Unsigned)))))
         (roots (list sum rows))
         (fused (fuse roots))
         (same (every? (lambda (pair)
                         (every? (lambda (xy) (= (● xy first) (● xy second)))
                                 (zip (array->list (● pair first)) (array->list (● pair second)))))
                       (zip (evaluate roots inputs) (evaluate fused inputs)))))
    (write-line out (string-append "read later: "
                                   (repr (length (toposort roots)))
                                   " nodes, fused "
                                   (repr (length (toposort fused)))
                                   ", the map of "
                                   (repr (length (● (list-ref fused 0) node ports)))
                                   " ports"
                                   (if same ", the same values" ", other values")))))

;; How many nodes the updates' values need before and after fusing, the
;; ports of the node computing the last, and whether they agree.
(define (updates-line (out Standard-Output)
                      (label String)
                      (updates (List (Pair View View)))
                      (inputs (Table (Array F64))))
  (→ (Result Unit Io-Error))
  (let* ((fused (● (fuse-program (Nil) updates) second))
         (values (lambda (us) (map (lambda (u) (● u second)) us)))
         (same (every? (lambda (pair)
                         (every? (lambda (xy) (= (● xy first) (● xy second)))
                                 (zip (array->list (● pair first)) (array->list (● pair second)))))
                       (zip (evaluate (values updates) inputs) (evaluate (values fused) inputs))))
         (last (list-ref (values fused) (- (length fused) 1))))
    (write-line out (string-append label
                                   ": "
                                   (repr (length (toposort (values updates))))
                                   " nodes, fused "
                                   (repr (length (toposort (values fused))))
                                   ", the last of "
                                   (repr (length (● last node ports)))
                                   " ports"
                                   (if same ", the same values" ", other values")))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (constants out))
                (_ (views out))
                (_ (rows out))
                (_ (index-shapes out))
                (_ (as-wgsl out))
                (_ (halves-line out))
                (_ (filtered-rows out))
                (_ (half-values out))
                (_ (tanh-erf out))
                (_ (loss-scaling out))
                (_ (large-product out (Float)))
                (_ (large-product out (Half)))
                (_ (precision out))
                (_ (discrete-gradients out))
                (_ (gradients out))
                (_ (rows-gradient out))
                (_ (empty-gradients out))
                (_ (expression-gradients out))
                (_ (body-gradients out))
                (_ (fusion out))
                (_ (fusion-limits out))
                (_ (written-ports out)))
    (Ok (unit))))
