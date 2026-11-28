;; What a frame draws is ordinary data, one `Scene` a frame: the renderer
;; keeps meshes, lights, environments and ground fields, which a scene names
;; by ID, and keeps nothing of the scene itself. Recording it retains no
;; device, command encoder, texture, or closure over the game.
(define-library (snail shell graphics scene)
  (export SceneNode
          ModelNode
          GroupNode
          scene-geometry
          DirectionalLight
          MeshId LightsId EnvironmentId FieldId
          Draw LightDraw
          Scene Scene-shadows-set Scene-draws-set Scene-lights-set Scene-field-set
          Scene-directional-set Scene-sun-set Scene-shading-set Scene-cascade-set
          scene
          SkySource BakedSky Panorama)
  (import
   (snail core base)
   (snail shell wire)
   (only (snail shell graphics gltf) Gltf Gltf-placed-set gltf-transformed append-gltf unreadable)
   (only (snail shell graphics pod) Vec4f Mat4x4f)
   (only (snail shell graphics animation) unit-matrix matrix-product)
   (only (snail shell game rigid-body) V3)
   (only (snail shell graphics raster) Camera3D)
   (only (snail shell graphics passes) Tone)
   (only (snail shell graphics forward render) DirectionalLight Shading MetallicRoughness))
  (begin
    ;; glTF supplies geometry and materials. A group's local transform places its children.
    (enum SceneNode
      (ModelNode ((asset String)))
      (GroupNode ((transform Mat4x4f) (children (List SceneNode))))
      (deriving Serialize Deserialize))

    (define (placements (node SceneNode) (world Mat4x4f)) (→ (List (Pair String Mat4x4f)))
      (match node
        ((ModelNode asset) (list (new Pair (first asset) (second world))))
        ((GroupNode local children)
         (let ((parent (matrix-product world local)))
           (concatenate (map (lambda (child) (placements child parent)) children))))))
    (define (columns (m Mat4x4f)) (→ (List F64))
      (concatenate (map (lambda ((v Vec4f)) (→ (List F64))
                          (map f32->f64 (list (● v x) (● v y) (● v z) (● v w))))
                        (list (● m x) (● m y) (● m z) (● m w)))))
    ;; Read each referenced asset once. Repeated placements share its buffers and materials.
    (define (scene-geometry (node SceneNode) (load (Fn String → Gltf))) (→ Gltf)
      (match node
        ((ModelNode path) (load path))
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
    (enum SkySource
      (BakedSky ((period I64)))
      (Panorama ((file String)))
      (deriving Serialize Deserialize))
    ;; ---- Frames ----

    ;; What the renderer keeps, each named by an ID it gave.
    (record MeshId
      ((id I64)) (deriving Serialize Deserialize))
    (record LightsId
      ((id I64)) (deriving Serialize Deserialize))
    (record EnvironmentId
      ((id I64)) (deriving Serialize Deserialize))
    (record FieldId
      ((id I64)) (deriving Serialize Deserialize))

    ;; A mesh drawn k times: its n bones for each instance in turn, k·n in
    ;; all, bone 0 of each the instance's root, and each instance's frame ID.
    (record Draw
      ((mesh MeshId)
       (bones (List Mat4x4f))
       (frames (List I64)))
      (deriving Serialize Deserialize))

    ;; A set of lights placed by a transform.
    (record LightDraw
      ((lights LightsId)
       (transform Mat4x4f))
      (deriving Serialize Deserialize))

    ;; Everything one frame draws and how: the camera and the target's size,
    ;; samples, exposure and tone curve; the environment, the sun's direction
    ;; and the other directional lights; whether the sun casts shadows; the
    ;; shading and the cascade to inspect, -1 for none; the lights placed;
    ;; the ground field the ground materials read; and the meshes drawn.
    (record Scene
      ((camera Camera3D)
       (width I32)
       (height I32)
       (samples I32)
       (exposure F32)
       (tone Tone)
       (environment EnvironmentId)
       (sun V3)
       (directional (List DirectionalLight))
       (shadows Bool)
       (shading Shading)
       (cascade I32)
       (lights (List LightDraw))
       (field (Option FieldId))
       (draws (List Draw)))
      (deriving Serialize Deserialize))

    ;; A scene of no lights, shadows on and no ground field, drawing `draws`.
    (define (scene (camera Camera3D) (w I32) (h I32) (samples I32) (exposure F32) (tone Tone)
                   (environment EnvironmentId) (sun V3) (draws (List Draw)))
      (→ Scene)
      (new Scene
        (camera camera)
        (width w)
        (height h)
        (samples samples)
        (exposure exposure)
        (tone tone)
        (environment environment)
        (sun sun)
        (directional (Nil))
        (shadows #t)
        (shading (MetallicRoughness))
        (cascade -1)
        (lights (Nil))
        (field (None))
        (draws draws)))))
