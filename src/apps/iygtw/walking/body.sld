(define-library (apps iygtw walking body)
  (export Proportions
          standard-body
          standard?
          make-body
          sample-body
          body-ratio
          leg-scale
          ankle-height
          fit-markers
          response-size
          decode-response
          saved-response
          body-feature
          log-gains
          apply-log-gains
          conditioned-gains)
  (import
   (snail core base)
   (snail shell math)
   (snail shell random)
   (snail shell resource)
   (only (snail shell little-endian) u32)
   (snail shell game rigid-body))
  (begin
    ;; Ratios are relative to the subject's calibrated, leg-normalized rig.
    ;; Multiplying a child offset keeps its parent attached and its direction intact.
    (record Proportions
      ((thigh F64)
       (shin F64)
       (torso F64)
       (breadth F64)
       (arms F64)))
    (define (make-body (thigh F64) (shin F64) (torso F64) (breadth F64) (arms F64)) (→ Proportions)
      (for-each (lambda (v)
                  (unless (and (>= v 0.8) (<= v 1.2)) (panic "body ratio must be within 80–120%")))
                (list thigh shin torso breadth arms))
      (new Proportions (thigh thigh) (shin shin) (torso torso) (breadth breadth) (arms arms)))
    (define standard-body (→ Proportions) (make-body 1.0 1.0 1.0 1.0 1.0))
    (define (body-ratio (b Proportions) (axis I64)) (→ F64)
      (case axis ((0) (● b thigh)) ((1) (● b shin)) ((2) (● b torso))
            ((3) (● b breadth)) ((4) (● b arms)) (else (panic "unknown body ratio"))))
    (define (standard? (b Proportions)) (→ Bool)
      (and (= (● b thigh) 1.0) (= (● b shin) 1.0) (= (● b torso) 1.0)
           (= (● b breadth) 1.0) (= (● b arms) 1.0)))
    (define (sample-body (seed I64)) (→ Proportions)
      (define (ratio (axis I64)) (→ F64)
        (let ((rng (make-random (+ seed (* axis 104729)))))
          (/ (i64->f64 (+ 85 (random-below rng 31))) 100.0)))
      (make-body (ratio 0) (ratio 1) (ratio 2) (ratio 3) (ratio 4)))
    (define (leg-scale (b Proportions)) (→ F64)
      (/ (+ (* 0.421546 (● b thigh)) (* 0.409870 (● b shin))) 0.831416))
    (define (ankle-height (b Proportions)) (→ F64) (* 0.065 (leg-scale b)))
    (define (sole-level (p (Array V3))) (→ F64)
      (min (min (● (array-ref p 5) y) (● (array-ref p 6) y))
           (min (● (array-ref p 9) y) (● (array-ref p 10) y))))
    (define (fit-markers (b Proportions) (p (Array V3))) (→ (Array V3))
      (let* ((q (array-generate 17 (lambda (i) (array-ref p i)))) (leg (leg-scale b)))
        (define (attach (child I64) (parent I64) (across F64) (along F64)) (→ Unit)
          (let* ((d (v- (array-ref p child) (array-ref p parent)))
                 (offset (v3 (* across (● d x)) (* along (● d y)) (* along (● d z)))))
            (array-set! q child (v+ (array-ref q parent) offset))))
        (attach 1 0 (● b torso) (● b torso)) (attach 2 1 (● b torso) (● b torso))
        (for-each (lambda (side)
                    (let ((hip (+ 3 (* 4 side))) (shoulder (+ 11 (* 3 side))))
                      (attach hip 0 (● b breadth) leg)
                      (attach (+ hip 1) hip (● b thigh) (● b thigh))
                      (attach (+ hip 2) (+ hip 1) (● b shin) (● b shin))
                      (attach (+ hip 3) (+ hip 2) (● b breadth) leg)
                      (attach shoulder 1 (● b breadth) (● b torso))
                      (attach (+ shoulder 1) shoulder (● b arms) (● b arms))
                      (attach (+ shoulder 2) (+ shoulder 1) (● b arms) (● b arms)))) (iota 2))
        ;; Preserve the lowest captured sole relative to the floor, including at the loop seam.
        (let ((shift (v3 0.0 (- (* leg (sole-level p)) (sole-level q)) 0.0)))
          (array-generate 17 (lambda (i) (v+ (array-ref q i) shift))))))
    ;; Four adjustments to the established controller: velocity feedback, foot
    ;; placement, angular balance and stance width. Unit ratios reproduce it exactly.
    (define response-size (→ I64) 20)
    (define (decode-response (b Bytes)) (→ (Array F64))
      (unless (= (array-length b) (* 4 response-size))
        (panic "expected twenty body response weights"))
      (array-generate response-size (lambda (i) (f32->f64 (bits->f32 (i64->i32 (u32 b (* 4 i))))))))
    (define (saved-response (r Resources)) (→ (Array F64))
      (decode-response (read-resource r (link-file "body-response.bin"))))
    (define (body-feature (b Proportions) (axis I64) (blind Bool)) (→ F64)
      (if blind (if (= axis 0) 1.0 0.0) (/ (- (body-ratio b axis) 1.0) 0.15)))
    (define (log-gains (response (Array F64)) (b Proportions) (blind Bool)) (→ (Array F64))
      (array-generate 4 (lambda (row)
                          (let loop ((i 0) (sum 0.0))
                            (if (= i 5) sum (loop (+ i 1) (+ sum (* (body-feature b i blind)
                                                                    (array-ref response
                                                                               (+ (* 5 row)
                                                                                  i))))))))))
    (define (apply-log-gains (base (Array F64)) (offsets (Array F64))) (→ (Array F64))
      (define (factor (row I64)) (→ F64) (exp (min 0.6 (max -0.6 (array-ref offsets row)))))
      (let ((v (factor 0)) (step (factor 1)) (balance (factor 2)) (width (factor 3)))
        (array-generate 12 (lambda (i)
                             (* (array-ref base i)
                                (case i
                                  ((0) v)
                                  ((3 4) step)
                                  ((7 8) balance)
                                  ((10) width)
                                  (else 1.0)))))))
    (define (conditioned-gains (base (Array F64))
                               (response (Array F64))
                               (b Proportions)
                               (blind Bool))
      (→ (Array F64)) (apply-log-gains base (log-gains response b blind)))))
