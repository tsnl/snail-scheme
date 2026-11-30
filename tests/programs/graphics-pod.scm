;; Records deriving Pod: their WGSL declarations, layouts by WGSL's rules,
;; vertex attributes, and the bytes they pack to.
(import
 (snail core base)
 (snail core io)
 (snail shell gpu)
 (snail shell graphics pod))

(legacy-mutation)

;; An F32 after a vec3f shares its 16 bytes; the next vec4f aligns to 16.
(record Sun-Light
  ((direction Vec3f)
   (intensity F32)
   (color Vec4f))
  (deriving Pod))

;; A struct field aligns to its largest field, and the size rounds up to it.
;; The nested type and the field use their WGSL spellings in the declaration.
(record Scene
  ((count I32)
   (sun Sun-Light)
   (exposure-bias F32))
  (deriving Pod))

(record Vertex
  ((position Vec3f)
   (uv Vec2f)
   (material I32))
  (deriving Pod))

(define scene-shape (→ (Shape Scene)) (shape))

(define vertex-shape (→ (Shape Vertex)) (shape))

(define (bytes-text (bytes Bytes)) (→ String)
  (string-join (map (lambda (byte) (repr (u8->i32 byte))) (array->list bytes)) " "))

(define (layout-text (layout Layout)) (→ String)
  (string-join (map (lambda (field)
                      (string-append (● field name) "@" (repr (● field offset))))
                    (● layout fields))
               " "))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (ok-or-panic (write-string out (declarations scene-shape)))
  (result-let* ((_ (write-line out (string-append "scene: size "
                                                  (repr (● scene-shape layout size))
                                                  ", align "
                                                  (repr (● scene-shape layout align))
                                                  ", "
                                                  (layout-text (● scene-shape layout)))))
                (_ (write-line out (string-append "vertex: stride "
                                                  (repr (stride vertex-shape))
                                                  ", "
                                                  (layout-text (● vertex-shape layout)))))
                (_ (result-for-each (lambda (attribute)
                                      (write-line out (string-append "  location "
                                                                     (repr (● attribute location))
                                                                     " at "
                                                                     (repr (● attribute offset)))))
                                    (● (vertex-layout vertex-shape (Per-Vertex) 0) attributes)))
                (_ (write-line out (bytes-text (pack vertex-shape (list (new Vertex
                                                                          (position
                                                                           (new Vec3f
                                                                             (x 1.0)
                                                                             (y 2.0)
                                                                             (z -1.0)))
                                                                          (uv (new Vec2f
                                                                                (x 0.5)
                                                                                (y 0.25)))
                                                                          (material 258))))))))
    (write-line out (repr (array-length (pod-bytes scene-shape (new Scene
                                                                 (count 1)
                                                                 (sun (new Sun-Light
                                                                        (direction
                                                                         (new Vec3f
                                                                           (x 0.0)
                                                                           (y 1.0)
                                                                           (z 0.0)))
                                                                        (intensity
                                                                         2.0)
                                                                        (color
                                                                         (new Vec4f
                                                                           (x 1.0)
                                                                           (y 1.0)
                                                                           (z 1.0)
                                                                           (w
                                                                            1.0)))))
                                                                 (exposure-bias
                                                                  1.0))))))))
