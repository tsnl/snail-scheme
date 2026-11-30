(import
 (snail core base)
 (snail core io)
 (snail shell math)
 (snail shell resource)
 (snail shell game rigid-body)
 (snail shell game stride)
 (apps iygtw walk)
 (apps iygtw walking body)
 (apps iygtw walking corpus)
 (apps iygtw walking control)
 (apps iygtw walking pose))

;; Measure the rendered ankle against the planted contact independently of
;; the tracking reward. An unreachable contact can slide on the screen even
;; though its physical support point stays fixed.
(record Contacts
  ((previous (Array V3))
   (planted (Array Bool))
   (samples I64)
   (outside I64)
   (gap F64)
   (peak F64)
   (settle F64)
   (eligible I64)
   (eligible-gap F64)
   (eligible-peak F64)
   (pairs I64)
   (travel F64)))
(define (contacts) (→ Contacts)
  (new Contacts (previous (make-array 2 (v3 0.0 0.0 0.0))) (planted (make-array 2 #f))
       (samples 0) (outside 0) (gap 0.0) (peak 0.0) (settle 0.0)
       (eligible 0) (eligible-gap 0.0) (eligible-peak 0.0) (pairs 0) (travel 0.0)))
(define (measure! (s Contacts) (c Cycle) (p F64)) (→ Unit)
  (let ((points (body-markers c p 1.0)) (lift (ankle-height (● c body))))
    (set! (● s settle) (+ (● s settle) (- (stride-state 1) (● (array-ref points 0) y))))
    (for-each (lambda (i)
                (let* ((index (+ 11 (* i 3))) (ankle (array-ref points (+ 5 (* i 4))))
                       (target (v3 (stride-state index)
                                   (+ lift (stride-state (+ index 1)))
                                   (stride-state (+ index 2))))
                       (touch (> (stride-state (+ 17 i)) 0.5))
                       (gap (sqrt (squared (v- ankle target)))))
                  (when touch
                    (when (> (stride-state (+ 20 i)) 0.5)
                      (set! (● s eligible) (+ (● s eligible) 1))
                      (set! (● s eligible-gap) (+ (● s eligible-gap) gap))
                      (set! (● s eligible-peak) (max (● s eligible-peak) gap)))
                    (set! (● s samples) (+ (● s samples) 1)) (set! (● s gap) (+ (● s gap) gap))
                    (set! (● s peak) (max (● s peak) gap))
                    (when (> gap 0.02) (set! (● s outside) (+ (● s outside) 1)))
                    (when (array-ref (● s planted) i)
                      (let ((v (v- ankle (array-ref (● s previous) i))))
                        (set! (● s pairs) (+ (● s pairs) 1))
                        (set! (● s travel)
                              (+ (● s travel)
                                 (sqrt (+ (* (● v x) (● v x)) (* (● v z) (● v z)))))))))
                  (array-set! (● s previous) i ankle) (array-set! (● s planted) i touch)))
              (iota 2))))
(define (replay (c Cycle) (w (Array F64)) (site I64) (kick F64) (s Contacts)) (→ I64)
  (start! site 0.75 c 0.0)
  (let loop ((tick 0) (phase 0.0))
    (if (or (= tick 180) (not (upright?))) tick
        (begin
          (when (= tick 48) (push-stride! kick 0.0 0.0))
          (let ((x (if (and (>= tick 90) (< tick 150)) 0.7 0.0))
                (z (cond ((< tick 90) 1.0) ((< tick 150) 0.5) (else 0.0))))
            (let ((next (move! w c phase x z))) (measure! s c next) (loop (+ tick 1) next)))))))
(define (main (r Resources) (out Output-Port)) (→ Unit)
  (let ((terrain (walking-ground r))
        (corpus (motion-corpus r))
        (base (generalist-gains r))
        (v (saved-response r)))
    (for-each (lambda (i)
                (install-patch! terrain
                                (list-ref (list mill-bridge foxglove-farm high-meadow) i)
                                i))
              (iota 3))
    (write-line out
                "shape\ttake\tpatch\tpush_Ns\tticks\tplanted_samples\tgap_over_2cm\tgap_sum_m\tmax_gap_m\tstance_pairs\thorizontal_travel_m\tpelvis_settle_sum_m\teligible_samples\teligible_gap_sum_m\teligible_peak_m")
    (for-each (lambda (b)
                (let ((shape (string-join (map (lambda (i) (f64->string (body-ratio b i))) (iota 5))
                                          ",")))
                  (for-each (lambda (i)
                              (let* ((c (fit-cycle
                                         (array-ref (● corpus cycles) (+ (● corpus training) i))
                                         b))
                                     (w (conditioned-gains base v b #f)))
                                (for-each (lambda (site)
                                            (for-each (lambda (kick)
                                                        (let* ((s (contacts))
                                                               (ticks (replay c w site kick s)))
                                                          (write-line out
                                                                      (string-join (list shape
                                                                                         (show (● c
                                                                                                  take))
                                                                                         (show site)
                                                                                         (f64->string
                                                                                          kick)
                                                                                         (show
                                                                                          ticks)
                                                                                         (show (● s
                                                                                                  samples))
                                                                                         (show (● s
                                                                                                  outside))
                                                                                         (f64->string
                                                                                          (● s gap))
                                                                                         (f64->string
                                                                                          (● s
                                                                                             peak))
                                                                                         (show (● s
                                                                                                  pairs))
                                                                                         (f64->string
                                                                                          (● s
                                                                                             travel))
                                                                                         (f64->string
                                                                                          (● s
                                                                                             settle))
                                                                                         (show (● s
                                                                                                  eligible))
                                                                                         (f64->string
                                                                                          (● s
                                                                                             eligible-gap))
                                                                                         (f64->string
                                                                                          (● s
                                                                                             eligible-peak)))
                                                                                   "\t"))))
                                                      (list 0.0 24.0))) (iota 3)))) (iota 4))))
              (list standard-body (make-body 0.90 1.10 1.05 0.95 1.10)
                    (make-body 1.10 0.90 0.95 1.05 0.90) (make-body 0.80 0.86 1.15 1.20 0.90)
                    (make-body 1.20 1.14 0.85 0.80 1.10)))))
