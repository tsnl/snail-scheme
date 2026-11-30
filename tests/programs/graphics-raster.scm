;; A camera's inverse undoes its view-projection for either lens, and a
;; pinhole's range reaches the horizon.
(import
 (snail core base)
 (snail core io)
 (snail shell math)
 (snail shell graphics pod)
 (snail shell graphics forward))

(define (column (m Mat4x4f) (c I64)) (→ (List F64))
  (let ((v (list-ref (list (● m x) (● m y) (● m z) (● m w)) c)))
    (list (f32->f64 (● v x)) (f32->f64 (● v y)) (f32->f64 (● v z)) (f32->f64 (● v w)))))

;; The largest entry of inverse × view-projection − identity.
(define (error-of (camera Camera-3D)) (→ F64)
  (fold-left max
             0.0
             (map (lambda (index)
                    (let* ((c (quotient index 4))
                           (r (remainder index 4))
                           (sum (fold-left (lambda (sum k)
                                             (+ sum (* (list-ref (column (● camera inverse) k) r)
                                                       (list-ref
                                                        (column (● camera view-projection) c)
                                                        k))))
                                           0.0
                                           (iota 4))))
                      (abs (- sum (if (= c r) 1.0 0.0)))))
                  (iota 16))))

(define (camera (lens Lens)) (→ Camera-3D)
  (camera-3d (new Vec3f (x 3.0) (y 9.0) (z 6.0)) (new Vec3f (x 1.0) (y 0.0) (z -2.0)) lens 1.5))

;; On the optical axis, clip z/w must still be less than one at 20 km.
(define (axial-depth (m Mat4x4f) (metres F64)) (→ F64)
  (/ (- (f32->f64 (● m w z)) (* metres (f32->f64 (● m z z))))
     (- (f32->f64 (● m w w)) (* metres (f32->f64 (● m z w))))))

(define (horizon-in-range?) (→ Bool)
  (let* ((lens (Pinhole-Range 1.0 0.35 32000.0))
         (view (camera-3d (new Vec3f (x 0.0) (y 0.0) (z 0.0)) (new Vec3f (x 0.0) (y 0.0) (z -1.0))
                          lens 1.0))
         (m (● view view-projection)))
    (and (< (error-of view) 0.0001)
         (< (axial-depth m 20000.0) 1.0)
         (> (axial-depth m 64000.0) 1.0))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out
                               (string-append "20 km horizon in range: "
                                              (repr (horizon-in-range?)))))
                (_ (write-line out (string-append "pinhole inverse within 1e-4: "
                                                  (repr
                                                   (< (error-of (camera (Pinhole 0.8))) 0.0001))))))
    (write-line out (string-append "parallel inverse within 1e-4: "
                                   (repr (< (error-of (camera (Parallel 20.0)))
                                            0.0001))))))
