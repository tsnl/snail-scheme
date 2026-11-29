;; How Siegework's view is drawn: a `Frame` of batches of items, unit
;; shapes placed, colored and glowing, becomes the forward renderer's
;; frame. Each shape is a solid and a translucent mesh, both drawing with
;; one palette of two matte white materials whose frames are the paints
;; seen so far, once opaque and once at each of sixteen opacities. An item
;; is an instance of its shape's mesh: its bone places it, and its frame
;; gives its paint and its batch's opacity. A batch's items are placed
;; again only when its version changes.
;;
;; The pack is the shapes, the sky and the sun. A frame with a paint the
;; palette lacks makes a palette and shapes with it, releases the last
;; renderer and frees the old shapes, then draws with a renderer of the new
;; ones; the sky and the sun outlive the renderers they are drawn by.
(define-library (apps siegework draw)
  (export
   Frame
   Light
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
   Drawing
   start-drawing
   draw!)
  (import
   (snail core base)
   (snail core io)
   (snail core table)
   (snail shell math)
   (snail shell gpu)
   (only (snail shell app) Vec3 Camera Perspective Orthographic)
   (snail shell graphics pod)
   (snail shell graphics mesh)
   (snail shell graphics gltf)
   (only (snail shell graphics animation) v4)
   (only (snail shell game rigid-body) V3 v3)
   (only (snail shell graphics raster) Camera3D camera-3d Pinhole Parallel)
   (only (snail shell graphics passes) Neutral)
   (only (snail shell graphics forward scene) MaterialFrame)
   (only (snail shell graphics forward bake) bake-environment)
   (snail shell graphics resources)
   (prefix (snail shell graphics renderer) api:))
  (begin

    ;; ---- Frames ----

    ;; A 3D scene: a camera, the light, a 0xRRGGBB background, how far from
    ;; 0 to 1 every item has moved from where it was toward where it is,
    ;; and the batches of items.
    (record Frame
      ((camera Camera)
       (light Light)
       (background I32)
       (motion F32)
       (batches (List Batch))))

    ;; Sunlight shining from `direction` with strength `sun`, and the light
    ;; every surface receives whichever way it faces.
    (record Light
      ((direction Vec3)
       (sun F32)
       (ambient F32)))

    ;; A mesh instance: position, scale, rotation about the vertical axis, a
    ;; 0xRRGGBB color, and a glow from 0, lit by the light, to 1, its own
    ;; color. It moves from `from` to `position` as the frame's motion goes
    ;; from 0 to 1, so a frame animates it without new items.
    (record Item
      ((mesh Mesh)
       (position Vec3)
       (scale Vec3)
       (yaw F32)
       (color I32)
       (glow F32)
       (from Vec3)))

    ;; A 0xRRGGBB color.
    (define (rgb (red I32) (green I32) (blue I32)) (→ I32)
      (+ (* red 65536) (+ (* green 256) blue)))

    ;; An unlit, plain item standing still.
    (define (item (mesh Mesh) (position Vec3) (scale Vec3) (yaw F32) (color I32)) (→ Item)
      (new Item (mesh mesh) (position position) (scale scale) (yaw yaw) (color color) (glow 0.0)
           (from position)))

    ;; Solid batches hide what is behind them; translucent ones are drawn
    ;; over them, farthest first.
    (enum Style
      (Solid)
      (Translucent ((opacity F32))))

    ;; A batch's items are kept until its version changes, so `items` runs
    ;; only when its version is new.
    (record Batch
      ((key I32)
       (version I32)
       (style Style)
       (items (Fn → (List Item)))))

    ;; ---- Kept between frames ----

    ;; A color and how much it glows.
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
    ;; The shapes' meshes with a palette of `paints` paints, freed together.
    (record Shapes
      ((paints I64)
       (palette (Handle PaletteResource))
       (meshes (List (Pair String (Handle MeshResource))))))
    ;; The manager; the sky baked for a background and an ambient light; the
    ;; sun; the paints seen, by key and in order; the shapes; the renderer of
    ;; them; and the batches kept.
    (record Drawing
      ((recording (Option OutputPort))
       (manager (Option ResourceManager))
       (sky (Option (Pair (Pair I32 F32) (Handle Sky))))
       (sun (Option (Handle DirectionalLight)))
       (paints (Table I64))
       (seen (List Paint))
       (shapes (Option Shapes))
       (renderer (Option api:Renderer))
       (kept (List Kept))))
    (define (start-drawing (recording (Option OutputPort))) (→ Drawing)
      (new Drawing
        (recording recording)
        (manager (None))
        (sky (None))
        (sun (None))
        (paints (empty-table))
        (seen (Nil)) (shapes (None)) (renderer (None)) (kept (Nil))))

    ;; ---- Placing ----

    (define (paint-key (p Paint))
      (→ String)
      (string-append (show (● p color)) " " (show (● p glow))))
    ;; The paint's index, a new one appended when it was not seen before.
    (define (paint! (d Drawing) (p Paint)) (→ I64)
      (match (table-ref (● d paints) (paint-key p))
        ((Some i) i)
        ((None)
         (let ((i (length (● d seen))))
           (set! (● d paints) (table-set (● d paints) (paint-key p) i))
           (set! (● d seen) (Cons p (● d seen)))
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
    (define (placed! (d Drawing) (it Item)) (→ Placement)
      (new Placement
        (paint (paint! d (new Paint (color (● it color)) (glow (● it glow)))))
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
    (define (kept! (d Drawing) (batch Batch)) (→ Kept)
      (match (find
              (lambda (k) (and (= (● k key) (● batch key)) (= (● k version) (● batch version))))
              (● d kept))
        ((Some k) k)
        ((None)
         (let ((items (map (lambda (it) (placed! d it)) ((● batch items)))))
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

    ;; ---- The palette ----

    ;; Opacities a translucent batch is drawn at: sixteenths, after opaque.
    (define levels (→ I64) 16)
    (define (level (style Style)) (→ I64)
      (match style
        ((Solid) 0)
        ((Translucent o)
         (max 1 (min levels (f64->i64 (round (* (f32->f64 o) (i64->f64 levels)))))))))
    (define (channel (color I32) (shift I32)) (→ F32)
      (/ (i32->f32 (i32-and (i32-shift-right/logical color shift) 255)) 255.0))
    (define (look (p Paint) (opacity F32)) (→ MaterialFrame)
      (let ((c (● p color)))
        (new MaterialFrame
          (tint (v4 (channel c 16) (channel c 8) (channel c 0) opacity))
          (region (v4 0.0 0.0 1.0 1.0))
          (light (v4 (● p glow) 0.0 0.0 0.0)))))
    ;; Every paint opaque, then at each opacity: paint p at level l is frame
    ;; l·P + p, P being how many paints there are.
    (define (looks (paints (List Paint))) (→ (List MaterialFrame))
      (concatenate (map (lambda (l)
                          (map
                           (lambda (p) (look p (if (= l 0) 1.0 (/ (i64->f32 l) (i64->f32 levels)))))
                           paints))
                        (iota (+ 1 levels)))))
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
        (water #f) (subsurface 0.0) (diffuse-transmission 0.0) (fiber-anisotropy 0.0)))
    (define materials
      (→ (List Material))
      (list (matte (OpaqueMaterial) #t) (matte (BlendedMaterial) #f)))
    (define (shape-name (shape I64) (translucent Bool)) (→ String)
      (string-append (show shape) (if translucent "/translucent" "/solid")))
    ;; Every shape's two meshes with a palette of the paints seen.
    (define (make-shapes (m ResourceManager) (paints (List Paint))) (→ Shapes)
      (let* ((table (looks paints))
             (palette
              (make-palette-resource m (new PaletteSource (materials materials) (images (Nil))
                                            (frames (list table table)))))
             (none (lambda ((_ (List String))) (→ (List Bytes)) (Nil)))
             (meshes (concatenate
                      (map (lambda (shape)
                             (map (lambda (material)
                                    (entry (shape-name (mesh-index shape) (= material 1))
                                           (make-mesh m
                                                      (shape-gltf shape materials material)
                                                      none
                                                      palette
                                                      (None))))
                                  (list 0 1)))
                           all-meshes))))
        (new Shapes (paints (length paints)) (palette palette) (meshes meshes))))
    (define (free-shapes! (m ResourceManager) (shapes Shapes)) (→ Unit)
      (for-each (lambda (e) (free! m (● e second))) (● shapes meshes))
      (free! m (● shapes palette)))

    ;; ---- The sky and the sun ----

    ;; The sky's radiance is the background's everywhere; the diffuse light
    ;; its first 144 bytes hold is that of the ambient light instead.
    (define (sky-bytes (background I32) (ambient F32)) (→ Bytes)
      (let* ((uniform (lambda ((c V3)) (→ Bytes) (bake-environment (lambda ((_ V3)) (→ V3) c))))
             (a (f32->f64 ambient))
             (sky (uniform (v3 (f32->f64 (channel background 16)) (f32->f64 (channel background 8))
                               (f32->f64 (channel background 0))))))
        (array-append (subarray (uniform (v3 a a a)) 0 144) (subarray sky 144 (array-length sky)))))
    ;; The drawing's sky for this background and ambient light, baked again
    ;; only when either changes: the renderer is released, the old sky
    ;; freed, and the next frame makes the renderer again.
    (define (sky! (d Drawing) (m ResourceManager) (background I32) (ambient F32)) (→ Unit)
      (unless (match (● d sky)
                ((Some s) (and (= (● s first first) background) (= (● s first second) ambient)))
                ((None) #f))
        (unrender! d)
        (match (● d sky) ((Some s) (free! m (● s second))) ((None) (unit)))
        (set! (● d sky) (Some (new Pair (first (new Pair (first background) (second ambient)))
                                   (second
                                    (make-sky-resource m (sky-bytes background ambient))))))))
    ;; The sun's strength is its color's; a matte surface facing it takes
    ;; that much of its own color, as π times the irradiance gives.
    (define (sunlight (light Light)) (→ api:Shining)
      (let* ((d (● light direction))
             (n (sqrt (+ (* (● d x) (● d x)) (+ (* (● d y) (● d y)) (* (● d z) (● d z))))))
             (e (* 3.14159265 (f32->f64 (● light sun)))))
        (new api:Shining
          (light "sun")
          (direction
           (v3 (f32->f64 (/ (● d x) n)) (f32->f64 (/ (● d y) n)) (f32->f64 (/ (● d z) n))))
          (irradiance (v3 e e e))
          (disc 1.0))))

    ;; ---- Drawing ----

    (define (unrender! (d Drawing)) (→ Unit)
      (match (● d renderer) ((Some old) (api:release-renderer! old)) ((None) (unit)))
      (set! (● d renderer) (None)))
    (define (held (option (Option T))) (→ T) (∀ (T))
      (match option ((Some v) v) ((None) (panic "the drawing has not started"))))
    ;; The shapes with every paint seen so far: when there are more paints,
    ;; the renderer is released, the old shapes freed and new ones made.
    (define (shapes! (d Drawing) (m ResourceManager)) (→ Shapes)
      (match (● d shapes)
        ((Some s) (if (= (● s paints) (length (● d seen)))
                      s
                      (begin
                        (unrender! d)
                        (free-shapes! m s)
                        (set! (● d shapes) (None))
                        (shapes! d m))))
        ((None) (let ((s (make-shapes m (reverse (● d seen)))))
                  (set! (● d shapes) (Some s))
                  s))))
    ;; The renderer of the shapes, the sun and the sky.
    (define (renderer! (d Drawing) (m ResourceManager)) (→ api:Renderer)
      (let ((shapes (shapes! d m)))
        (match (● d renderer)
          ((Some r) r)
          ((None)
           (let ((r (api:make-renderer m (resource-pack (● shapes meshes) (Nil)
                                                        (list (entry "sun" (held (● d sun))))
                                                        (list
                                                         (entry "sky" (● (held (● d sky)) second))))
                                       1)))
             (set! (● d renderer) (Some r))
             r)))))
    ;; Each kept batch's shapes as draws: solid ones with the opaque frames,
    ;; a translucent one with those of its opacity.
    (define (batch-draws (k Kept) (style Style) (paints I64) (motion F32)) (→ (List api:Draw))
      (let ((base (* (level style) paints))
            (translucent (match style ((Solid) #f) ((Translucent _) #t))))
        (map (lambda (pair)
               (new api:Draw
                 (mesh (shape-name (● pair first) translucent))
                 (bones (map (lambda (it) (moved it motion)) (● pair second)))
                 (frames (map (lambda (it) (+ base (● it paint))) (● pair second)))))
             (● k shapes))))
    (define (vec3f (v Vec3)) (→ Vec3f) (new Vec3f (x (● v x)) (y (● v y)) (z (● v z))))
    (define (frame-camera (frame Frame) (width I32) (height I32)) (→ Camera3D)
      (let ((view (● frame camera)))
        (camera-3d (vec3f (● view eye))
                   (vec3f (● view target))
                   (match (● view projection)
                     ((Perspective fov) (Pinhole (f32->f64 fov)))
                     ((Orthographic height) (Parallel (f32->f64 height))))
                   (/ (i32->f64 width) (i32->f64 (max 1 height))))))
    ;; The renderer's frame of a view, its batches kept or placed again.
    (define (renderer-frame! (d Drawing) (frame Frame) (w I32) (h I32)) (→ api:RendererFrame)
      (let* ((kept (map (lambda (batch) (kept! d batch)) (● frame batches)))
             (paints (length (● d seen))))
        (set! (● d kept) kept)
        (api:RendererFrame-shining-set
         (api:renderer-frame (frame-camera frame w h) w h 1 1.0 (Neutral) "sky"
                             (concatenate (map (lambda (pair)
                                                 (batch-draws (● pair second)
                                                              (● pair first style)
                                                              paints
                                                              (● frame motion)))
                                               (zip (● frame batches) kept))))
         (list (sunlight (● frame light))))))
    ;; A view drawn onto the canvas, the first frame making the manager,
    ;; the sun and the sky.
    (define (draw! (gpu Gpu) (frame Frame) (d Drawing)) (→ Drawing)
      (let ((m (match (● d manager)
                 ((Some m) m)
                 ((None) ((● gpu request-device))
                  (let ((m (make-resource-manager gpu (● d recording))))
                    (set! (● d manager) (Some m))
                    (set! (● d sun) (Some (make-directional-light m (None))))
                    m))))
            (canvas ((● gpu current-texture))))
        (sky! d m (● frame background) (● frame light ambient))
        (let ((f (renderer-frame! d frame (● canvas width) (● canvas height))))
          (api:present-render! (renderer! d m) f canvas))
        d))))
