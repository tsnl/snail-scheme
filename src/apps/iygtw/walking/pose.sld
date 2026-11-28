(define-library (apps iygtw walking pose)
  (export body-markers)
  (import
   (snail core base)
   (snail shell math)
   (snail shell game rigid-body)
   (snail shell game stride)
   (apps iygtw walking corpus))
  (begin
    (define (observation (i I64)) (→ V3)
      (v3 (stride-state i) (stride-state (+ i 1)) (stride-state (+ i 2))))
    ;; Bend in the plane of the captured leg, with the ankle directly above
    ;; its simulated sole. A leg near full extension has very little bend.
    (define (knee-position (hip V3) (knee V3) (ankle V3) (target V3)) (→ V3)
      (let* ((thigh (sqrt (squared (v- knee hip)))) (shin (sqrt (squared (v- ankle knee))))
             (axis (unit-vector (v- target hip))) (hint (v- knee hip))
             (bend (unit-vector (v- hint (scaled axis (dot hint axis)))))
             (span (max 0.001 (sqrt (squared (v- target hip)))))
             (reach
              (min thigh (/ (+ (- (* thigh thigh) (* shin shin)) (* span span)) (* 2.0 span)))))
        (v+ hip
            (v+ (scaled axis reach)
                (scaled bend (sqrt (max 0.0 (- (* thigh thigh) (* reach reach)))))))))
    (define (body-markers (c Cycle) (p F64) (activity F64)) (→ (Array V3))
      (let* ((root (observation 0)) (up (observation 6)) (yaw (stride-state 9))
             (right (unit-vector (cross up (v3 (sin yaw) 0.0 (cos yaw))))) (face (cross right up))
             (origin (at-phase c p 1)))
        (define (marker (i I64)) (→ V3)
          (let* ((k (* i 3)) (x (at-phase c p k)) (y (- (at-phase c p (+ k 1)) origin))
                 (z (at-phase c p (+ k 2))))
            (v+ root (v+ (scaled up y) (v+ (scaled right x) (scaled face (* z activity)))))))
        (let ((points (array-generate 17 marker)))
          (for-each (lambda (side)
                      (let* ((hip (+ 3 (* 4 side)))
                             (ankle (+ hip 2))
                             (foot (observation (+ 11 (* 3 side))))
                             (old (array-ref points ankle)) (target (v+ foot (v3 0.0 0.065 0.0)))
                             (raw-toe (v- (array-ref points (+ ankle 1)) old)))
                        (array-set! points
                                    (+ hip 1)
                                    (knee-position (array-ref points hip)
                                                   (array-ref points (+ hip 1))
                                                   old
                                                   target))
                        (array-set! points ankle target)
                        (array-set! points
                                    (+ ankle 1)
                                    (v+ target
                                        (v3 (● raw-toe x)
                                            (max -0.065 (● raw-toe y))
                                            (● raw-toe z))))))
                    (iota 2))
          points)))))
