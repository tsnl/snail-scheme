;; A low-poly 3D scene of unit shapes in batches, drawn by the forward
;; renderer. Each shape is two meshes, solid and translucent, sharing one
;; palette of two matte white materials, and an item is an instance of
;; one: its bone places it, and its material frame gives its color, its
;; glow and its batch's opacity. A batch's items are made only when its
;; version changes; every frame places them all again.
;;
;; The sun is a directional light that follows the frame. The ambient
;; light and the background are one environment, baked once: its diffuse
;; light the ambient's, everywhere, and its sky the background's.
(define-library (snail shell graphics batches)
  (export
   Frame
   Vec3
   Camera
   Light
   Projection
   Perspective
   Orthographic
   Item
   Item-position-set
   Item-scale-set
   Item-yaw-set
   Item-color-set
   Item-glow-set
   Item-from-set
   item
   rgb
   Style
   Solid
   Translucent
   Batch
   Batches
   batches
   draw-batches!)
  (import
   (snail core base)
   (snail core table)
   (snail shell math)
   (snail shell gpu)
   (snail shell graphics pod)
   (snail shell graphics mesh)
   (snail shell graphics gltf)
   (only (snail shell graphics animation) v4)
   (only (snail shell game rigid-body) V3 v3)
   (only (snail shell graphics raster) Camera3D camera-3d Pinhole Parallel)
   (only (snail shell graphics passes) Neutral)
   (only (snail shell graphics forward scene) MaterialFrame)
   (only (snail shell graphics forward render) DirectionalLight)
   (only (snail shell graphics forward bake) bake-environment)
   (only (snail shell graphics forward environment) make-environment)
   (snail shell graphics scene)
   (prefix (snail shell graphics renderer) api:))
  (begin

    ;; ---- Frames ----

    ;; A 3D scene: a camera, the light, a 0xRRGGBB background, how far from
    ;; 0 to 1 every item has moved from where it was toward where it is,
    ;; and the batches of items. Its meshes are those of
    ;; `(snail shell graphics mesh)`, each standing on y = 0 within the
    ;; unit cell around the origin.
    (record Frame
      ((camera Camera)
       (light Light)
       (background I32)
       (motion F32)
       (batches (List Batch))))

    (record Vec3
      ((x F32)
       (y F32)
       (z F32))
      (deriving Serialize Deserialize))

    ;; A perspective projection with a vertical field of view, or an
    ;; orthographic one showing `height` world units from the bottom of the
    ;; screen to the top.
    (enum Projection
      (Perspective ((fov F32)))
      (Orthographic ((height F32)))
      (deriving Serialize Deserialize))

    ;; Up is +y.
    (record Camera
      ((eye Vec3)
       (target Vec3)
       (projection Projection))
      (deriving Serialize Deserialize))

    ;; Sunlight shining from `direction` with strength `sun`, and the light
    ;; every surface receives whichever way it faces.
    (record Light
      ((direction Vec3)
       (sun F32)
       (ambient F32))
      (deriving Serialize Deserialize))

    ;; ---- Items ----

    ;; A mesh instance: position, scale, rotation about the vertical axis, a
    ;; 0xRRGGBB color, and a glow from 0, lit by the light, to 1, its own
    ;; color. It moves from `from` to `position` as the frame's motion goes
    ;; from 0 to 1, so a frame animates it without new items. Surfaces are
    ;; matte.
    (record Item
      ((mesh Mesh)
       (position Vec3)
       (scale Vec3)
       (yaw F32)
       (color I32)
       (glow F32)
       (from Vec3))
      (deriving Serialize Deserialize))

    ;; A 0xRRGGBB color.
    (define (rgb (red I32) (green I32) (blue I32)) (→ I32)
      (+ (* red 65536) (+ (* green 256) blue)))

    ;; An unlit, plain item standing still.
    (define (item (mesh Mesh) (position Vec3) (scale Vec3) (yaw F32) (color I32)) (→ Item)
      (new Item
        (mesh mesh)
        (position position)
        (scale scale)
        (yaw yaw)
        (color color)
        (glow 0.0)
        (from position)))

    ;; Solid batches hide what is behind them; translucent ones are drawn
    ;; over them, farthest first. Styles cost nothing to change between
    ;; frames.
    (enum Style
      (Solid)
      (Translucent ((opacity F32)))
      (deriving Serialize Deserialize))

    ;; A batch's items are kept until its version changes, so `items` runs
    ;; only when its version is new.
    (record Batch
      ((key I32)
       (version I32)
       (style Style)
       (items (Fn → (List Item)))))

    ;; ---- Kept between frames ----

    ;; A color and how much it glows: the frames of the palette are every
    ;; paint seen, once for the solid batches and once for each translucent
    ;; batch in the frame, at its opacity.
    (record Paint
      ((color I32)
       (glow F32)))
    ;; An item as its batch's version placed it: its paint, and its bone,
    ;; or none when it moves.
    (record Placement
      ((paint I64)
       (still (Option Mat4x4f))
       (item Item)))
    ;; A batch's items by shape, as its version made them.
    (record Kept
      ((key I32)
       (version I32)
       (shapes (List (Pair I64 (List Placement))))))
    ;; The environment baked for a background and an ambient light.
    (record Sky
      ((background I32)
       (ambient F32)
       (environment EnvironmentId)))
    (record Batches
      ((solid (Array MeshId))
       (translucent (Array MeshId))
       (paints (Table I64))
       (seen (List Paint))
       (frames (Option (Pair I64 (List F32))))
       (sky (Option Sky))
       (kept (List Kept))))

    (define (matte (alpha AlphaMode) (both Bool)) (→ Material)
      (new Material
        (occlusion-texture -1)
        (occlusion-strength 1.0)
        (base-color (list 1.0 1.0 1.0 1.0))
        (metallic 0.0)
        (roughness 1.0)
        (base-texture -1) (metal-rough-texture -1) (normal-texture -1) (normal-scale 1.0)
        (emissive (list 0.0 0.0 0.0))
        (emissive-texture -1)
        (alpha alpha)
        (alpha-cutoff 0.5)
        (double-sided both)
        (water #f) (ground-layer #f)
        (subsurface 0.0) (diffuse-transmission 0.0) (fiber-anisotropy 0.0)))
    (define materials
      (→ (List Material))
      (list (matte (OpaqueMaterial) #t) (matte (BlendedMaterial) #f)))

    ;; Every shape's two meshes, the first box's palette shared by the rest.
    (define (batches (r api:Renderer)) (→ Batches)
      (let* ((none (lambda ((_ (List String))) (→ (List Bytes)) (Nil)))
             (first (api:create-mesh! r (shape-gltf (Box) materials 0) none (None) (None)))
             (mesh (lambda ((shape Mesh) (material I64)) (→ MeshId)
                     (if (and (= material 0) (= (mesh-index shape) 0))
                         first
                         (api:create-mesh! r
                                           (shape-gltf shape materials material)
                                           none
                                           (Some first)
                                           (None))))))
        (new Batches
          (solid (list->array (map (lambda (shape) (mesh shape 0)) all-meshes)))
          (translucent (list->array (map (lambda (shape) (mesh shape 1)) all-meshes)))
          (paints (empty-table))
          (seen (Nil))
          (frames (None))
          (sky (None))
          (kept (Nil)))))

    ;; ---- Placing ----

    (define (paint-key (p Paint))
      (→ String)
      (string-append (show (● p color)) " " (show (● p glow))))
    ;; The paint's index, a new one appended when it was not seen before.
    (define (paint! (b Batches) (p Paint)) (→ I64)
      (match (table-ref (● b paints) (paint-key p))
        ((Some i) i)
        ((None)
         (let ((i (length (● b seen))))
           (set! (● b paints) (table-set (● b paints) (paint-key p) i))
           (set! (● b seen) (Cons p (● b seen)))
           i))))

    ;; Scaled, turned by its yaw about y, then moved to `at`.
    (define (pose (it Item) (at Vec3)) (→ Mat4x4f)
      (let* ((s (● it scale)) (angle (f32->f64 (● it yaw)))
             (c (f64->f32 (cos angle))) (a (f64->f32 (sin angle))))
        (new Mat4x4f
          (x (v4 (* c (● s x)) 0.0 (negate (* a (● s x))) 0.0))
          (y (v4 0.0 (● s y) 0.0 0.0))
          (z (v4 (* a (● s z)) 0.0 (* c (● s z)) 0.0))
          (w (v4 (● at x) (● at y) (● at z) 1.0)))))
    (define (still? (it Item)) (→ Bool)
      (let ((p (● it position)) (f (● it from)))
        (and (= (● p x) (● f x)) (= (● p y) (● f y)) (= (● p z) (● f z)))))
    (define (placed! (b Batches) (it Item)) (→ Placement)
      (new Placement
        (paint (paint! b (new Paint (color (● it color)) (glow (● it glow)))))
        (still (if (still? it) (Some (pose it (● it position))) (None)))
        (item it)))
    (define (moved (it Placement) (motion F32)) (→ Mat4x4f)
      (match (● it still)
        ((Some m) m)
        ((None)
         (let* ((p (● it item position)) (f (● it item from))
                (at (lambda ((a F32) (b F32)) (→ F32) (+ a (* motion (- b a))))))
           (pose (● it item)
                 (new Vec3
                   (x (at (● f x) (● p x)))
                   (y (at (● f y) (● p y)))
                   (z (at (● f z) (● p z)))))))))

    ;; The batch's items as kept, or placed again when its version is new.
    (define (kept! (b Batches) (batch Batch)) (→ Kept)
      (match (find
              (lambda (k) (and (= (● k key) (● batch key)) (= (● k version) (● batch version))))
              (● b kept))
        ((Some k) k)
        ((None)
         (let ((items (map (lambda (it) (placed! b it)) ((● batch items)))))
           (new Kept
             (key (● batch key))
             (version (● batch version))
             (shapes (filter (lambda (pair) (not (null? (● pair second))))
                             (map (lambda (shape)
                                    (new Pair
                                      (first (mesh-index shape))
                                      (second (filter (lambda (it)
                                                        (= (mesh-index (● it item mesh))
                                                           (mesh-index shape)))
                                                      items))))
                                  all-meshes))))))))

    ;; ---- Frames of the palette ----

    (define (channel (color I32) (shift I32)) (→ F32)
      (/ (i32->f32 (i32-and (i32-shift-right/logical color shift) 255)) 255.0))
    (define (look (p Paint) (opacity F32)) (→ MaterialFrame)
      (let ((c (● p color)))
        (new MaterialFrame
          (tint (v4 (channel c 16) (channel c 8) (channel c 0) opacity))
          (region (v4 0.0 0.0 1.0 1.0))
          (light (v4 (● p glow) 0.0 0.0 0.0)))))
    (define (opacities (frame Frame)) (→ (List F32))
      (Cons 1.0 (concatenate (map (lambda (batch)
                                    (match (● batch style)
                                      ((Translucent o) (list o))
                                      ((Solid) (Nil))))
                                  (● frame batches)))))
    ;; Every paint at every opacity, set again only when either changed.
    ;; Until a paint is seen, nothing is drawn, and every material keeps
    ;; the frame it was made with.
    (define (reframe! (r api:Renderer) (b Batches) (levels (List F32))) (→ Unit)
      (let ((key (new Pair (first (length (● b seen))) (second levels)))
            (paints (reverse (● b seen))))
        (unless (or (null? paints)
                    (match (● b frames)
                      ((Some k) (and (= (● k first) (● key first))
                                     (= (length (● k second)) (length levels))
                                     (every? (lambda (pair) (= (● pair first) (● pair second)))
                                             (zip (● k second) levels))))
                      ((None) #f)))
          (let ((table
                 (concatenate (map (lambda (o) (map (lambda (p) (look p o)) paints)) levels))))
            (api:set-mesh-frames! r (array-ref (● b solid) 0) (list table table))
            (set! (● b frames) (Some key))))))

    ;; ---- Drawing ----

    ;; Each kept batch's shapes as draws: solid ones with frames of the
    ;; first opacity, the `t`th translucent batch with those of its own.
    (define (batch-draws (b Batches) (k Kept) (style Style) (level I64) (motion F32))
      (→ (List Draw))
      (let ((meshes (match style ((Solid) (● b solid)) ((Translucent _) (● b translucent))))
            (base (* level (length (● b seen)))))
        (map (lambda (pair)
               (new Draw
                 (mesh (array-ref meshes (● pair first)))
                 (bones (map (lambda (it) (moved it motion)) (● pair second)))
                 (frames (map (lambda (it) (+ base (● it paint))) (● pair second)))))
             (● k shapes))))
    (define (frame-draws (b Batches) (frame Frame) (kept (List Kept))) (→ (List Draw))
      (let loop ((left (zip (● frame batches) kept)) (level 1) (out (Nil)))
        (match left
          ((Nil) (concatenate (reverse out)))
          ((Cons pair rest)
           (match (● pair first style)
             ((Solid)
              (loop rest
                    level
                    (Cons (batch-draws b (● pair second) (Solid) 0 (● frame motion)) out)))
             ((Translucent o)
              (loop rest (+ level 1)
                    (Cons (batch-draws b (● pair second) (Translucent o) level (● frame motion))
                          out))))))))

    ;; The sky's radiance is the background's everywhere; the diffuse light
    ;; its first 144 bytes hold is that of the ambient light instead.
    (define (sky! (r api:Renderer) (gpu Gpu) (b Batches) (background I32) (ambient F32))
      (→ EnvironmentId)
      (match (● b sky)
        ((Some s) (if (and (= (● s background) background) (= (● s ambient) ambient))
                      (● s environment)
                      (begin (api:delete-environment! r (● s environment)) (set! (● b sky) (None))
                             (sky! r gpu b background ambient))))
        ((None)
         (let* ((uniform (lambda ((c V3)) (→ Bytes) (bake-environment (lambda ((_ V3)) (→ V3) c))))
                (a (f32->f64 ambient))
                (sky
                 (uniform (v3 (f32->f64 (channel background 16)) (f32->f64 (channel background 8))
                              (f32->f64 (channel background 0)))))
                (bytes (array-append (subarray (uniform (v3 a a a)) 0 144)
                                     (subarray sky 144 (array-length sky))))
                (id (api:create-environment! r
                                             (make-environment
                                               gpu
                                               bytes
                                               (v3 0.0 1.0 0.0)
                                               (v3 0.0 0.0 0.0)
                                               1.0))))
           (set! (● b sky)
                 (Some (new Sky (background background) (ambient ambient) (environment id))))
           id))))

    (define (vec3f (v Vec3)) (→ Vec3f) (new Vec3f (x (● v x)) (y (● v y)) (z (● v z))))
    (define (frame-camera (frame Frame) (width I32) (height I32)) (→ Camera3D)
      (let ((view (● frame camera)))
        (camera-3d (vec3f (● view eye))
                   (vec3f (● view target))
                   (match (● view projection)
                     ((Perspective fov) (Pinhole (f32->f64 fov)))
                     ((Orthographic height) (Parallel (f32->f64 height))))
                   (/ (i32->f64 width) (i32->f64 (max 1 height))))))
    ;; The sun's strength is its color's; a matte surface facing it takes
    ;; that much of its own color, as `π` times the irradiance gives.
    (define (sunlight (light Light)) (→ DirectionalLight)
      (let* ((d (● light direction))
             (n (sqrt (+ (* (● d x) (● d x)) (+ (* (● d y) (● d y)) (* (● d z) (● d z))))))
             (e (* 3.14159265 (f32->f64 (● light sun)))))
        (new DirectionalLight
          (direction
           (v3 (f32->f64 (/ (● d x) n)) (f32->f64 (/ (● d y) n)) (f32->f64 (/ (● d z) n))))
          (irradiance (v3 e e e)))))

    ;; A frame drawn onto `surface`: its batches kept or placed again, the
    ;; palette's frames set for its paints and opacities, then its scene.
    (define (draw-batches! (r api:Renderer)
                           (gpu Gpu)
                           (b Batches)
                           (frame Frame)
                           (w I32)
                           (h I32)
                           (surface Image))
      (→ Unit)
      (let* ((kept (map (lambda (batch) (kept! b batch)) (● frame batches)))
             (env (sky! r gpu b (● frame background) (● frame light ambient)))
             (_ (reframe! r b (opacities frame)))
             (s (scene (frame-camera frame w h) w h 1 1.0 (Neutral) env (v3 0.0 1.0 0.0)
                       (frame-draws b frame kept))))
        (set! (● b kept) kept)
        (api:present-render! r
                             (Scene-directional-set (Scene-shadows-set s #f)
                                                    (list (sunlight (● frame light))))
                             surface)))))
