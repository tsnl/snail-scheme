;; A scene graph of glTF models, each placed by its groups' transforms,
;; which `scene-geometry` flattens into one glTF in world coordinates; and
;; where a tool's sky comes from.
(define-library (snail shell graphics scene)
  (export Scene-Node
          Model-Node
          Group-Node
          scene-geometry
          Sky-Source
          Baked-Sky
          Panorama)
  (import
   (snail core base)
   (snail shell wire)
   (only (snail shell graphics gltf) Gltf Gltf-placed-set gltf-transformed append-gltf unreadable)
   (only (snail shell graphics pod) Vec4f Mat4x4f)
   (only (snail shell graphics animation) unit-matrix matrix-product))
  (begin
    ;; glTF supplies geometry and materials. A group's local transform places its children.
    (enum Scene-Node
      (Model-Node ((asset String)))
      (Group-Node ((transform Mat4x4f) (children (List Scene-Node))))
      (deriving Serialize Deserialize))

    (define (placements (node Scene-Node) (world Mat4x4f)) (→ (List (Pair String Mat4x4f)))
      (match node
        ((Model-Node asset) (list (new Pair (first asset) (second world))))
        ((Group-Node local children)
         (let ((parent (matrix-product world local)))
           (concatenate (map (lambda (child) (placements child parent)) children))))))
    (define (columns (m Mat4x4f)) (→ (List F64))
      (concatenate (map (lambda ((v Vec4f)) (→ (List F64))
                          (map f32->f64 (list (● v x) (● v y) (● v z) (● v w))))
                        (list (● m x) (● m y) (● m z) (● m w)))))
    ;; Read each referenced asset once. Repeated placements share its buffers and materials.
    (define (scene-geometry (node Scene-Node) (load (Fn String → Gltf))) (→ Gltf)
      (match node
        ((Model-Node path) (load path))
        (_
         (let* ((items (placements node unit-matrix))
                (assets (delete-duplicates string=? (map (lambda (p) (● p first)) items)))
                (models (map (lambda (asset)
                               (let* ((g (load asset))
                                      (copies
                                       (filter (lambda (p) (string=? asset (● p first))) items)))
                                 (Gltf-placed-set g (concatenate (map (lambda (p)
                                                                        (● (gltf-transformed g
                                                                                             (columns
                                                                                              (● p
                                                                                                 second)))
                                                                           placed))
                                                                      copies)))))
                             assets)))
           (match models ((Nil) (unreadable "the scene has no models"))
                  ((Cons first rest) (fold-left append-gltf first rest)))))))
    (enum Sky-Source
      (Baked-Sky ((period I64)))
      (Panorama ((file String)))
      (deriving Serialize Deserialize))))
