;; Pack 16,384 vertices with WGSL alignment and check the complete upload.
(import
 (snail core base)
 (snail core io)
 (snail shell graphics pod)
 (only (snail shell zip) crc32))

(record Vertex
  ((position Vec3f)
   (uv Vec2f)
   (material I32))
  (deriving Pod))

(define layout (→ (Shape Vertex)) (shape))
(define (vertex (i I64)) (→ Vertex)
  (let ((x (f64->f32 (i64->f64 i))))
    (new Vertex (position (new Vec3f (x x) (y 2.0) (z -1.0)))
         (uv (new Vec2f (x 0.5) (y 0.25))) (material (i64->i32 i)))))

(define (main (clock Host-Clock) (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((rows (map vertex (iota 16384))))
    (let samples ((i 0))
      (if (= i 12) (Ok (unit))
          (let* ((t (monotonic-nanoseconds clock)) (b (pack layout rows))
                 (dt (- (monotonic-nanoseconds clock) t)))
            (result-let* ((_ (write-line out (string-append (repr dt) " " (repr (crc32 b))))))
              (samples (+ i 1))))))))
