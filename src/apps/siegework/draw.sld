;; How Siegework's view is drawn: a `Frame` of batches of items, unit
;; shapes placed, colored and glowing, becomes the forward renderer's
;; frame. Each shape is a solid and a translucent mesh, both drawing with
;; one palette of two matte white materials whose frames are the paints
;; seen so far, once opaque and once at each of sixteen opacities. An item
;; is an instance of its shape's mesh: its bone places it, and its frame
;; gives its paint and its batch's opacity. A batch's items are placed
;; again only when its version changes.
;;
;; A frame with a paint the palette lacks disposes of the shapes and their
;; palette and makes them again, under the same names; a new background or
;; ambient light disposes of the sky and bakes it again. The sun lasts as
;; long as the renderer.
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
   (snail shell graphics gltf)
   (only (snail shell game rigid-body) V3 v3)
   (only (snail shell graphics forward) Camera-3D camera-3d Pinhole Parallel Neutral Material-Frame)
   (only (snail shell graphics forward bake) bake-environment)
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
    ;; The shapes' meshes with a palette of `paints` paints, disposed of
    ;; together.
    (record Shapes
      ((paints I64)
       (palette (api:Handle api:Palette-Resource))
       (meshes (List (api:Handle api:Mesh-Resource)))))
    ;; The recording asked for; the renderer, made with the first frame; the
    ;; sky baked for a background and an ambient light; the paints seen, by
    ;; key and in order; the shapes; and the batches kept.
    (record Drawing
      ((recording (Option api:Recording))
       (renderer (Option (api:Renderer Host-Gpu)))
       (sky (Option (Pair (Pair I32 F32) (api:Handle api:Sky))))
       (paints (Table I64))
       (seen (List Paint))
       (shapes (Option Shapes))
       (kept (List Kept))))
    (define (start-drawing (recording (Option api:Recording))) (→ Drawing)
      (new Drawing
        (recording recording)
        (renderer (None))
        (sky (None))
        (paints (empty-table))
        (seen (Nil)) (shapes (None)) (kept (Nil))))

    ;; ---- Placing ----

    (define (paint-key (p Paint))
      (→ String)
      (string-append (repr (● p color)) " " (repr (● p glow))))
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
                                    (Pair (mesh-index shape) (filter (lambda (it)
                                                                       (= (mesh-index
                                                                           (● it item mesh))
                                                                          (mesh-index shape)))
                                                                     items)))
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
    (define (look (p Paint) (opacity F32)) (→ Material-Frame)
      (let ((c (● p color)))
        (new Material-Frame
          (tint (v4 (channel c 16) (channel c 8) (channel c 0) opacity))
          (region (v4 0.0 0.0 1.0 1.0))
          (light (v4 (● p glow) 0.0 0.0 0.0)))))
    ;; Every paint opaque, then at each opacity: paint p at level l is frame
    ;; l·P + p, P being how many paints there are.
    (define (looks (paints (List Paint))) (→ (List Material-Frame))
      (concatenate (map (lambda (l)
                          (map
                           (lambda (p) (look p (if (= l 0) 1.0 (/ (i64->f32 l) (i64->f32 levels)))))
                           paints))
                        (iota (+ 1 levels)))))
    (define (matte (alpha Alpha-Mode) (both Bool)) (→ Material)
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
      (list (matte (Opaque-Material) #t) (matte (Blended-Material) #f)))
    (define (shape-name (shape I64) (translucent Bool)) (→ String)
      (string-append (repr shape) (if translucent "/translucent" "/solid")))
    ;; Every shape's two meshes with a palette of the paints seen.
    (define (make-shapes (r (api:Renderer Host-Gpu)) (paints (List Paint)))
      (→ Shapes)
      (! IO Suspend)
      (handle Invalid-Gltf ((invalid-gltf (lambda (why) (panic why))))
              (let* ((table (looks paints))
                     (palette
                      (api:create-palette! r
                                           (new api:Palette-Source
                                             (materials materials)
                                             (images (Nil))
                                             (frames (list table table)))))
                     (none (lambda ((_ (List String))) (→ (List Bytes)) (Nil)))
                     (meshes (concatenate
                              (map (lambda (shape)
                                     (map (lambda (material)
                                            (api:create-mesh! r
                                                              (shape-name (mesh-index shape)
                                                                          (= material 1))
                                                              (shape-gltf shape materials material)
                                                              none
                                                              palette
                                                              (None)))
                                          (list 0 1)))
                                   all-meshes))))
                (new Shapes (paints (length paints)) (palette palette) (meshes meshes)))))
    (define (dispose-shapes! (r (api:Renderer Host-Gpu)) (shapes Shapes)) (→ Unit) (! IO Suspend)
      (for-each (lambda (mesh) (api:dispose! r mesh)) (● shapes meshes))
      (api:dispose! r (● shapes palette)))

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
    ;; only when either changes, the old one disposed of.
    (define (sky! (d Drawing) (r (api:Renderer Host-Gpu)) (background I32) (ambient F32))
      (→ Unit)
      (! IO Suspend)
      (unless (match (● d sky)
                ((Some s) (and (= (● s first first) background) (= (● s first second) ambient)))
                ((None) #f))
        (match (● d sky) ((Some s) (api:dispose! r (● s second))) ((None) (unit)))
        (set! (● d sky)
              (Some (Pair (Pair background ambient)
                          (api:create-sky! r "sky" (sky-bytes background ambient)))))))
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

    ;; The shapes with every paint seen so far: when there are more paints,
    ;; the old shapes are disposed of and new ones made.
    (define (shapes! (d Drawing) (r (api:Renderer Host-Gpu))) (→ Unit) (! IO Suspend)
      (match (● d shapes)
        ((Some s) (unless (= (● s paints) (length (● d seen)))
                    (dispose-shapes! r s)
                    (set! (● d shapes) (None))
                    (shapes! d r)))
        ((None) (set! (● d shapes) (Some (make-shapes r (reverse (● d seen))))))))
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
    (define (frame-camera (frame Frame) (width I32) (height I32)) (→ Camera-3D)
      (let ((view (● frame camera)))
        (camera-3d (vec3f (● view eye))
                   (vec3f (● view target))
                   (match (● view projection)
                     ((Perspective fov) (Pinhole (f32->f64 fov)))
                     ((Orthographic height) (Parallel (f32->f64 height))))
                   (/ (i32->f64 width) (i32->f64 (max 1 height))))))
    ;; The renderer's frame of a view, its batches kept or placed again.
    (define (renderer-frame! (d Drawing) (frame Frame) (w I32) (h I32)) (→ api:Renderer-Frame)
      (let* ((kept (map (lambda (batch) (kept! d batch)) (● frame batches)))
             (paints (length (● d seen))))
        (set! (● d kept) kept)
        (api:Renderer-Frame-shining-set
         (api:renderer-frame (frame-camera frame w h) w h 1 1.0 (Neutral) "sky"
                             (concatenate (map (lambda (pair)
                                                 (batch-draws (● pair second)
                                                              (● pair first style)
                                                              paints
                                                              (● frame motion)))
                                               (zip (● frame batches) kept))))
         (list (sunlight (● frame light))))))
    ;; A view drawn onto the canvas, the first frame making the renderer and
    ;; the sun.
    (define (draw! (gpu Host-Gpu) (frame Frame) (d Drawing)) (→ Drawing) (! IO Suspend)
      (let ((r (match (● d renderer)
                 ((Some r) r)
                 ((None) (request-device gpu)
                  (let ((r (api:make-renderer gpu (● d recording))))
                    (api:create-directional-light! r "sun" (None))
                    (set! (● d renderer) (Some r))
                    r))))
            (canvas (current-texture gpu)))
        (sky! d r (● frame background) (● frame light ambient))
        (let ((f (renderer-frame! d frame (● canvas width) (● canvas height))))
          (shapes! d r)
          (api:present-render! r f canvas))
        d))))
