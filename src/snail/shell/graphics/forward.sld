;; The forward renderer's passes over a glTF scene: the cameras and planes
;; every rasterizing pass shares, a scene's buffers and textures on the
;; device, its lights and environment, the frame's shadow, opaque,
;; translucent and full-screen passes, and reading a frame back.
(define-library (snail shell graphics forward)
  (export
   Lens
   Pinhole
   Pinhole-Range
   Parallel
   Camera-3D
   Camera-3D-view-projection-set
   Camera-3D-inverse-set
   Camera-3D-scene-time-set
   camera-3d
   Plane
   make-plane
   release-plane
   light-format
   Post
   Post-Targets
   Tone
   Neutral
   Filmic
   Photographic
   make-post
   resize-post
   release-post
   draw-post
   screen-pass
   screen-group
   Compositor
   make-compositor
   composite!
   present!
   release-compositor
   Hdr
   read-hdr
   Sky
   make-sky
   release-sky
   daylight-bytes
   furnace-bytes
   hdr-bytes
   Daylight
   daylight
   make-brdf
   display-plane
   begin-forward-pass
   rgb-color
   Punctual
   point-light
   spot-light
   Light-Grid
   light-grid
   update-moving-lights!
   check-transparent-meshes
   convex-shell?
   Unpacker
   make-unpacker
   release-unpacker
   Model
   Palette
   Map-Image
   Draw-Range
   Surface-Material
   material-shape
   surface-material
   make-palette
   release-palette
   default-frames
   gltf-images
   upload-model
   release-model
   model-buffers
   model-files
   model-buffer-files
   release-scene-images
   read-model-file
   drawable
   vertex-stride
   Skin-Layout
   pack-skin
   influence-shape
   blank-images
   Scene-Images
   Object-Pose
   pose-matrix
   Material-Frame
   frame-shape
   default-frame
   Placing
   placing-shape
   identity-bone
   Forward-Device
   make-forward-device
   release-forward-device
   Forward
   make-forward
   release-forward
   resize-forward!
   retone-forward!
   draw-forward
   set-directional-lights!
   Bound-Material
   bind-palette
   rebase-palette!
   release-materials
   Instanced
   Cascades
   make-cascades
   release-cascades
   cascade-side
   Key-Light
   write-bones!
   write-records!
   write-frames!
   write-influences!
   Beam
   cascade-views
   Lighting
   Shading
   Metallic-Roughness
   Blinn-Phong
   read-rgba
   read-plane
   read-region
   read-linear
   Piece
   piece
   rgb
   with-shapes)
  (import
   (snail core base)
   (snail shell math)
   (snail shell wire)
   (snail shell gpu)
   (snail shell graphics pod)
   (snail shell graphics shaders)
   (only (snail shell game rigid-body) V3 v3 v+ v- scaled dot cross squared unit-vector)
   (snail shell graphics kernel)
   (snail shell graphics forward bake)
   (snail shell graphics forward skies)
   (only (snail shell little-endian) uint-le u16)
   (snail core table)
   (snail shell build-mode)
   (snail shell graphics gltf)
   (snail shell graphics forward shaders))
  (begin

    ;; ---- Cameras and planes ----

    ;; What every rasterizing pass shares: cameras, `Camera-3D`, whose uniform
    ;; the shaders read as the struct `Camera3D`, and `Plane`, a texture with the
    ;; view passes draw to and read.

    ;; ---- Cameras ----

    ;; A perspective lens's vertical field of view in radians, or how many
    ;; world units a parallel one shows up the screen.
    (enum Lens
      (Pinhole ((fov F64)))
      (Pinhole-Range ((fov F64) (near F64) (far F64)))
      (Parallel ((height F64))))

    ;; The view-projection and its inverse, the eye with 1 in w for a
    ;; parallel lens, the direction it looks, and the scene's time.
    (record Camera-3D
      ((view-projection Mat4x4f)
       (inverse Mat4x4f)
       (eye Vec4f)
       (forward Vec4f)
       (scene-time F32))
      (deriving Pod Serialize Deserialize))

    ;; Matrices here are 16 numbers, column by column.

    (define (camera-3d (eye Vec3f) (target Vec3f) (lens Lens) (aspect F64))
      (→ Camera-3D)
      (let* ((e (vec eye))
             (forward (normalized (minus (vec target) e)))
             (projection (projected lens aspect (length-of (minus (vec target) e))))
             (view (look e forward))
             (vp (multiply (● projection first) (● view first)))
             (direction (new Vec4f (x (f64->f32 (list-ref forward 0)))
                             (y (f64->f32 (list-ref forward 1)))
                             (z (f64->f32 (list-ref forward 2)))
                             (w 0.0))))
        (new Camera-3D
          (view-projection (matrix vp))
          (inverse (matrix (multiply (● view second) (● projection second))))
          (scene-time 0.0)
          (eye (new Vec4f
                 (x (● eye x))
                 (y (● eye y))
                 (z (● eye z))
                 (w (match lens ((Parallel _) 1.0) (_ 0.0)))))
          (forward direction))))

    ;; The view matrix and its inverse. Looking straight down, the top of
    ;; the screen is -z.
    (define (look (eye (List F64)) (forward (List F64))) (→ (Pair (List F64) (List F64)))
      (let* ((sky (if (> (abs (list-ref forward 1)) 0.999) (list 0.0 0.0 -1.0) (list 0.0 1.0 0.0)))
             (r (normalized (list-cross forward sky)))
             (u (list-cross r forward))
             (f forward))
        (Pair (list (list-ref r 0) (list-ref u 0) (negate (list-ref f 0)) 0.0
                    (list-ref r 1) (list-ref u 1) (negate (list-ref f 1)) 0.0
                    (list-ref r 2) (list-ref u 2) (negate (list-ref f 2)) 0.0
                    (negate (list-dot r eye)) (negate (list-dot u eye)) (list-dot f eye) 1.0)
              (list (list-ref r 0) (list-ref r 1) (list-ref r 2) 0.0
                    (list-ref u 0) (list-ref u 1) (list-ref u 2) 0.0
                    (negate (list-ref f 0)) (negate (list-ref f 1)) (negate (list-ref f 2)) 0.0
                    (list-ref eye 0) (list-ref eye 1) (list-ref eye 2) 1.0))))

    (define (perspective (fov F64) (aspect F64) (near F64) (far F64))
      (→ (Pair (List F64) (List F64)))
      (unless (and (> near 0.0) (> far near)) (panic "perspective needs 0 < near < far"))
      (let* ((f (/ 1.0 (tan (/ fov 2.0)))) (a (/ far (- near far))) (b (* near a)))
        (Pair (list (/ f aspect) 0.0 0.0 0.0 0.0 f 0.0 0.0 0.0 0.0 a -1.0 0.0 0.0 b 0.0)
              (list (/ aspect f) 0.0 0.0 0.0 0.0 (/ 1.0 f) 0.0 0.0 0.0 0.0 0.0 (/ 1.0 b)
                    0.0 0.0 -1.0 (/ a b)))))

    ;; The projection and its inverse; depth runs from 0 at the near plane
    ;; to 1 at the far one, as WebGPU expects. A parallel lens sees from a
    ;; plane as far behind the eye as the target is ahead of it to four
    ;; times as far, so zooming never clips the ground.
    (define (projected (lens Lens) (aspect F64) (distance F64)) (→ (Pair (List F64) (List F64)))
      (match lens
        ((Pinhole fov) (perspective fov aspect 0.1 500.0))
        ((Pinhole-Range fov near far) (perspective fov aspect near far))
        ((Parallel height)
         (let* ((y (/ 2.0 height))
                (x (/ y aspect))
                (near (negate distance))
                (z (/ 1.0 (- near (* distance 4.0)))))
           (Pair (list x 0.0 0.0 0.0 0.0 y 0.0 0.0 0.0 0.0 z 0.0 0.0 0.0 (* near z) 1.0)
                 (list (/ 1.0 x)
                       0.0
                       0.0
                       0.0
                       0.0
                       (/ 1.0 y)
                       0.0
                       0.0
                       0.0
                       0.0
                       (/ 1.0 z)
                       0.0
                       0.0
                       0.0
                       (negate near)
                       1.0))))))

    (define (multiply (a (List F64)) (b (List F64))) (→ (List F64))
      (map (lambda (index)
             (let ((column (quotient index 4)) (row (remainder index 4)))
               (fold-left (lambda (sum k)
                            (+ sum
                               (* (list-ref a (+ (* k 4) row)) (list-ref b (+ (* column 4) k)))))
                          0.0
                          (iota 4))))
           (iota 16)))

    (define (matrix (m (List F64))) (→ Mat4x4f)
      (let ((column (lambda (c)
                      (new Vec4f
                        (x (f64->f32 (list-ref m (* c 4))))
                        (y (f64->f32 (list-ref m (+ (* c 4) 1))))
                        (z (f64->f32 (list-ref m (+ (* c 4) 2))))
                        (w (f64->f32 (list-ref m (+ (* c 4) 3))))))))
        (new Mat4x4f (x (column 0)) (y (column 1)) (z (column 2)) (w (column 3)))))

    (define (vec (v Vec3f)) (→ (List F64))
      (list (f32->f64 (● v x)) (f32->f64 (● v y)) (f32->f64 (● v z))))

    (define (minus (a (List F64)) (b (List F64))) (→ (List F64))
      (map (lambda (i) (- (list-ref a i) (list-ref b i))) (iota 3)))

    (define (list-dot (a (List F64)) (b (List F64))) (→ F64)
      (fold-left (lambda (sum i) (+ sum (* (list-ref a i) (list-ref b i)))) 0.0 (iota 3)))

    (define (length-of (v (List F64))) (→ F64) (sqrt (list-dot v v)))

    (define (normalized (v (List F64))) (→ (List F64))
      (let ((l (length-of v))) (map (lambda (x) (/ x l)) v)))

    (define (list-cross (a (List F64)) (b (List F64))) (→ (List F64))
      (list (- (* (list-ref a 1) (list-ref b 2)) (* (list-ref a 2) (list-ref b 1)))
            (- (* (list-ref a 2) (list-ref b 0)) (* (list-ref a 0) (list-ref b 2)))
            (- (* (list-ref a 0) (list-ref b 1)) (* (list-ref a 1) (list-ref b 0)))))

    ;; ---- Planes ----

    ;; A target and the view the passes draw to and read. The two are made
    ;; together and let go together, so no view outlives its texture.
    (record Plane
      ((texture Gpu-Texture)
       (view Gpu-Texture-View)))

    (define (make-plane (gpu G) (label String)
                        (width I32)
                        (height I32)
                        (format Texture-Format)
                        (usage (List Texture-Usage)))
      (→ Plane) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((texture (create-texture gpu (new Texture-Descriptor
                                           (label label)
                                           (width (max 1 width))
                                           (height (max 1 height))
                                           (layers 1)
                                           (mips 1)
                                           (format format)
                                           (usage usage)))))
        (new Plane (texture texture) (view (view-of gpu texture 1)))))

    (define (release-plane (gpu G) (plane Plane)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (destroy gpu (View-Object (● plane view)))
      (destroy gpu (Texture-Object (● plane texture))))

    ;; ---- Full-screen passes ----

    ;; Full-screen passes. A frame is lit into a `Post`'s light target,
    ;; `light-format` so a highlight can be brighter than 1, and `draw-post`
    ;; brings it to the screen in two more passes: tone mapping into an 8-bit
    ;; target, then FXAA into the canvas (post.wgsl.scm). A `Post` is made once for the canvas's
    ;; format and size and a `Tone`, and resized with the canvas.

    ;; ---- Tone mapping and FXAA ----

    (define light-format (→ Texture-Format) (Rgba16-Float))

    ;; How light becomes the screen's colors: `Neutral` for light already
    ;; in display terms, which keeps colors below 0.8 as they are;
    ;; `Filmic` applies Hable's curve per channel. `Photographic` preserves
    ;; hue through the shoulder. Both encode scene-linear light as sRGB.
    (enum Tone
      (Neutral)
      (Filmic)
      (Photographic)
      (deriving Serialize Deserialize))

    ;; The tone curve and its pipeline, FXAA's pipeline and sampler, and
    ;; the targets for the canvas's size.
    (record Post
      ((curve Tone)
       (tone Gpu-Compute-Pipeline)
       (fxaa Gpu-Render-Pipeline)
       (sampler Gpu-Sampler)
       (targets Post-Targets)))

    ;; The light the frame is lit into, the tone-mapped 8-bit target, and
    ;; the groups each pass reads them through.
    (record Post-Targets
      ((width I32)
       (height I32)
       (light Gpu-Texture)
       (light-view Gpu-Texture-View)
       (toned Gpu-Texture)
       (toned-view Gpu-Texture-View)
       (tone-group Gpu-Bind-Group)
       (fxaa-group Gpu-Bind-Group)))

    (define (make-post (gpu G) (format Texture-Format) (width I32) (height I32) (curve Tone))
      (→ Post) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let* ((module
              (create-shader-module gpu
                                    (new Shader-Module-Descriptor (label "post")
                                         (code (string-append tone-shader post-shader)))))
             (tone (compute-kernel gpu module "post"
                                   (match curve
                                     ((Neutral) "tone_neutral")
                                     ((Filmic) "tone_filmic")
                                     ((Photographic) "tone_photographic"))))
             (fxaa (screen-pipeline gpu module "fxaa_fragment" format))
             (sampler (create-sampler gpu (new Sampler-Descriptor
                                            (label "post/bilinear")
                                            (mag-filter (Linear))
                                            (min-filter (Linear))
                                            (mipmap-filter (Nearest))
                                            (address (Clamp-To-Edge))))))
        (destroy gpu (Module-Object module))
        (new Post
          (curve curve)
          (tone tone)
          (fxaa fxaa)
          (sampler sampler)
          (targets (post-targets gpu tone fxaa sampler width height)))))

    ;; Targets of the new size; the old go.
    (define (resize-post (gpu G) (post Post) (width I32) (height I32))
      (→ Post)
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((old (● post targets)))
        (for-each (lambda (group) (destroy gpu (Bind-Group-Object group)))
                  (list (● old tone-group) (● old fxaa-group)))
        (for-each (lambda (view) (destroy gpu (View-Object view)))
                  (list (● old light-view) (● old toned-view)))
        (for-each (lambda (texture) (destroy gpu (Texture-Object texture)))
                  (list (● old light) (● old toned)))
        (Post-targets-set post
                          (post-targets gpu (● post tone)
                                        (● post fxaa)
                                        (● post sampler)
                                        width
                                        height))))

    (define (release-post (gpu G) (post Post)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((t (● post targets)))
        (for-each (lambda (obj) (destroy gpu obj))
                  (list (Compute-Pipeline-Object (● post tone))
                        (Pipeline-Object (● post fxaa))
                        (Sampler-Object (● post sampler))
                        (Bind-Group-Object (● t tone-group)) (Bind-Group-Object (● t fxaa-group))
                        (View-Object (● t light-view)) (View-Object (● t toned-view))
                        (Texture-Object (● t light)) (Texture-Object (● t toned))))))
    (define (post-targets (gpu G) (tone Gpu-Compute-Pipeline)
                          (fxaa Gpu-Render-Pipeline)
                          (sampler Gpu-Sampler)
                          (width I32)
                          (height I32))
      (→ Post-Targets) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let* ((light (screen-target gpu "post/light" width height light-format))
             (toned (create-texture gpu
                                    (new Texture-Descriptor
                                      (label "post/toned")
                                      (width width)
                                      (height height)
                                      (layers 1)
                                      (mips 1)
                                      (format (Rgba8-Unorm))
                                      (usage (list (Storage-Binding) (Texture-Binding))))))
             (light-view (view-of gpu light 1))
             (toned-view (view-of gpu toned 1)))
        (new Post-Targets (width width) (height height)
             (light light)
             (light-view light-view)
             (toned toned)
             (toned-view toned-view)
             (tone-group (kernel-group gpu
                                       tone
                                       0
                                       "post/tone"
                                       (list (Texture-Entry 0 light-view)
                                             (Texture-Entry 3 toned-view))))
             (fxaa-group (screen-group gpu "post/fxaa"
                                       fxaa
                                       (list (Texture-Entry 1 toned-view)
                                             (Sampler-Entry 2 sampler)))))))

    ;; The light tone-mapped, then smoothed into `canvas`.
    (define (draw-post (gpu G)
                       (encoder Gpu-Command-Encoder)
                       (canvas Gpu-Texture-View)
                       (post Post))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((pass (begin-compute-pass gpu encoder)))
        (set-compute-pipeline gpu pass (● post tone))
        (set-compute-bind-group gpu pass 0 (● post targets tone-group))
        (dispatch-texels gpu pass (● post targets width) (● post targets height))
        (end-compute-pass gpu pass))
      (screen-pass gpu encoder canvas (● post fxaa) (● post targets fxaa-group)))

    ;; One triangle over `target`, every pixel of which it writes.
    (define (screen-pass (gpu G) (encoder Gpu-Command-Encoder)
                         (target Gpu-Texture-View)
                         (pipeline Gpu-Render-Pipeline)
                         (group Gpu-Bind-Group))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((pass (begin-render-pass gpu encoder
                                     (new Render-Pass-Descriptor
                                       (colors (list (Some (new Color-Attachment (resolve (None))
                                                                (view target)
                                                                (load (Clear (new Color
                                                                               (red 0.0)
                                                                               (green 0.0)
                                                                               (blue 0.0)
                                                                               (alpha 1.0))))
                                                                (store #t)))))
                                       (depth (None))))))
        (set-pipeline gpu pass pipeline)
        (set-bind-group gpu pass 0 group)
        (draw gpu pass 3 1 0 0)
        (end-pass gpu pass)))

    (define (screen-pipeline (gpu G)
                             (module Gpu-Shader-Module)
                             (entry String)
                             (format Texture-Format))
      (→ Gpu-Render-Pipeline) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-render-pipeline gpu
                              (new Render-Pipeline-Descriptor
                                (label (string-append "post/" entry))
                                (module module)
                                (vertex-entry "post_vertex")
                                (buffers (Nil))
                                (fragment (Some (new Fragment-State
                                                  (entry entry)
                                                  (targets
                                                   (list (Some (new Color-Target
                                                                 (format format)
                                                                 (blend (None)))))))))
                                (topology (Triangle-List))
                                (cull (Cull-None))
                                (depth (None)))))

    (define (screen-target (gpu G)
                           (label String)
                           (width I32)
                           (height I32)
                           (format Texture-Format))
      (→ Gpu-Texture) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-texture gpu (new Texture-Descriptor
                            (label label)
                            (width width)
                            (height height)
                            (layers 1)
                            (mips 1)
                            (format format)
                            (usage
                             (list (Render-Attachment) (Texture-Binding) (Texture-Copy-Src))))))

    (define (screen-group (gpu G) (label String)
                          (pipeline Gpu-Render-Pipeline)
                          (entries (List Bind-Group-Entry)))
      (→ Gpu-Bind-Group) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-bind-group gpu (new Bind-Group-Descriptor
                               (label label)
                               (pipeline (Render-Pipeline pipeline))
                               (group 0)
                               (entries entries))))

    ;; ---- Copying between textures ----

    ;; A sampled fullscreen triangle copies between textures of different sizes
    ;; and color formats. Only this pipeline depends on the destination format.

    (record Compositor
      ((pipeline Gpu-Render-Pipeline)
       (sampler Gpu-Sampler)
       (bound (Option (Pair Gpu-Texture-View Gpu-Bind-Group)))))
    (define (make-compositor (gpu G) (format Texture-Format))
      (→ Compositor)
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let* ((module (create-shader-module gpu
                                           (new Shader-Module-Descriptor
                                             (label "compositor")
                                             (code blit-shader))))
             (pipeline (create-render-pipeline gpu
                                               (new Render-Pipeline-Descriptor
                                                 (label "compositor/blit")
                                                 (module module)
                                                 (vertex-entry "blit_vertex") (buffers (Nil))
                                                 (fragment
                                                  (Some (new Fragment-State (entry "blit_fragment")
                                                             (targets (list (Some (new Color-Target
                                                                                    (format format)
                                                                                    (blend
                                                                                     (None)))))))))
                                                 (topology (Triangle-List))
                                                 (cull (Cull-None))
                                                 (depth (None)))))
             (sampler (create-sampler gpu (new Sampler-Descriptor (label "compositor/linear")
                                               (mag-filter (Linear))
                                               (min-filter (Linear))
                                               (mipmap-filter (Nearest))
                                               (address (Clamp-To-Edge))))))
        (destroy gpu (Module-Object module))
        (new Compositor (pipeline pipeline) (sampler sampler) (bound (None)))))
    (define (source-group! (gpu G) (c Compositor) (source Gpu-Texture-View))
      (→ Gpu-Bind-Group) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((bind (lambda ()
                    (let ((g (screen-group gpu "compositor/input" (● c pipeline)
                                           (list (Texture-Entry 0 source)
                                                 (Sampler-Entry 1 (● c sampler))))))
                      (set! (● c bound) (Some (Pair source g))) g))))
        (match (● c bound)
          ((Some (Pair view group)) (if (= (gpu-handle-id source) (gpu-handle-id view)) group
                                        (begin (destroy gpu (Bind-Group-Object group)) (bind))))
          ((None) (bind)))))
    (define (composite! (gpu G) (c Compositor) (encoder Gpu-Command-Encoder)
                        (source Gpu-Texture-View) (target Gpu-Texture-View))
      (→ Unit) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (screen-pass gpu
                   encoder
                   target
                   (● c pipeline)
                   (source-group! gpu c source)))
    ;; The host owns the acquired surface image. Its temporary view is only
    ;; needed until this command buffer is submitted.
    (define (present! (gpu G) (c Compositor) (encoder Gpu-Command-Encoder)
                      (source Gpu-Texture-View) (surface Image)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
                      (let ((view (view-of gpu (● surface texture) 1)))
                        (composite! gpu c encoder source view)
                        (destroy gpu (View-Object view))))
    (define (release-compositor (gpu G) (c Compositor)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (match (● c bound)
        ((Some item) (destroy gpu (Bind-Group-Object (● item second))))
        (_ (unit)))
      (destroy gpu (Sampler-Object (● c sampler)))
      (destroy gpu (Pipeline-Object (● c pipeline))))

    ;; ---- Radiance images ----

    ;; Read Radiance RGBE headers and bound every run before allocating or decoding pixels.

    ;; A file: its size, its bytes, and where each row starts, as
    ;; little-endian words.
    (record Hdr
      ((width I64)
       (height I64)
       (bytes Bytes)
       (rows Bytes)))

    ;; The header is lines up to an empty one, then the size as
    ;; `-Y height +X width`, rows top down; each row is run-length
    ;; encoded, starting 2, 2 and its width.
    (define (read-hdr (bytes Bytes)) (→ (Result Hdr String))
      (match (blank-line bytes 0)
        ((None) (Err "no end to the header"))
        ((Some at)
         (match (size-line bytes at)
           ((None) (Err "the size is not -Y height +X width"))
           ((Some (Pair size data))
            (let ((width (● size second)) (height (● size first)))
              (if (or (< width 8) (> width 32767) (< height 1))
                  (Err "rows this wide are not run-length encoded")
                  (match (row-starts bytes data width height)
                    ((Some rows)
                     (Ok (new Hdr (width width) (height height) (bytes bytes) (rows rows))))
                    ((None) (Err "a row is not run-length encoded"))))))))))

    (define (byte-at (bytes Bytes) (index I64)) (→ I64)
      (if (< index (array-length bytes)) (i32->i64 (u8->i32 (array-ref bytes index))) -1))

    ;; Just past the first "\n\n".
    (define (blank-line (bytes Bytes) (from I64)) (→ (Option I64))
      (cond ((>= (+ from 1) (array-length bytes)) (None))
            ((and (= (byte-at bytes from) 10) (= (byte-at bytes (+ from 1)) 10)) (Some (+ from 2)))
            (else (blank-line bytes (+ from 1)))))

    ;; The height and width, and where the pixels start.
    (define (size-line (bytes Bytes) (at I64)) (→ (Option (Pair (Pair I64 I64) I64)))
      (match (after-text bytes at "-Y ")
        ((Some at)
         (let ((height (digits bytes at 0)))
           (match (after-text bytes (● height second) " +X ")
             ((Some at)
              (let ((width (digits bytes at 0)))
                (if (= (byte-at bytes (● width second)) 10)
                    (Some (Pair (Pair (● height first) (● width first)) (+ 1 (● width second))))
                    (None))))
             ((None) (None)))))
        ((None) (None))))

    (define (after-text (bytes Bytes) (at I64) (text String)) (→ (Option I64))
      (let ((wanted (string->utf8 text)))
        (if (fold-left (lambda (same index)
                         (and same
                              (= (byte-at bytes (+ at index))
                                 (i32->i64 (u8->i32 (array-ref wanted index))))))
                       #t
                       (iota (array-length wanted)))
            (Some (+ at (array-length wanted)))
            (None))))

    ;; The number written at `at`, and where it ends.
    (define (digits (bytes Bytes) (at I64) (value I64)) (→ (Pair I64 I64))
      (let ((byte (byte-at bytes at)))
        (if (and (>= byte 48) (<= byte 57))
            (digits bytes (+ at 1) (+ (* value 10) (- byte 48)))
            (Pair value at))))

    ;; Each row's start, found by stepping over its runs: four channels,
    ;; each `width` pixels of runs.
    (define (row-starts (bytes Bytes) (data I64) (width I64) (height I64)) (→ (Option Bytes))
      (let walk ((row 0) (at data) (starts (Nil)))
        (cond ((= row height) (Some (words (list->array (reverse starts)))))
              ((not (row-begins? bytes at width)) (None))
              (else (let ((end (channels-end bytes (+ at 4) width 4)))
                      (if (< end 0) (None) (walk (+ row 1) end (Cons at starts))))))))

    ;; Little-endian words.
    (define (words (values (Array I64))) (→ Bytes)
      (array-generate (* 4 (array-length values))
                      (lambda ((index I64)) (→ U8)
                        (i32->u8
                         (i64->i32 (remainder (quotient (array-ref values (quotient index 4))
                                                        (expt-256 (remainder index 4)))
                                              256))))))

    (define (row-begins? (bytes Bytes) (at I64) (width I64)) (→ Bool)
      (and (= (byte-at bytes at) 2)
           (= (byte-at bytes (+ at 1)) 2)
           (= (+ (* 256 (byte-at bytes (+ at 2))) (byte-at bytes (+ at 3))) width)))

    (define (channels-end (bytes Bytes) (at I64) (width I64) (left I64)) (→ I64)
      (if (or (= left 0) (< at 0))
          at
          (channels-end bytes (runs-end bytes at width) width (- left 1))))

    ;; Past the runs of one channel: a count over 128 repeats one byte, a
    ;; count up to 128 is that many bytes.
    (define (runs-end (bytes Bytes) (at I64) (left I64)) (→ I64)
      (if (= left 0) at
          (let* ((count (byte-at bytes at)) (repeat (> count 128))
                 (n (if repeat (- count 128) count)) (next (+ at (+ 1 (if repeat 1 n)))))
            (if (or (<= n 0) (> n left) (> next (array-length bytes))) -1
                (runs-end bytes next (- left n))))))

    (define (expt-256 (k I64)) (→ I64) (if (= k 0) 1 (* 256 (expt-256 (- k 1)))))

    ;; ---- Environment lighting ----

    ;; A sky, as baked: its first 144 bytes the nine spherical harmonics of
    ;; its diffuse light, then its specular cube, six levels prefiltered.
    (record Sky
      ((baked Bytes)
       (cube Plane)
       (diffuse Gpu-Buffer)))
    (define (make-sky (gpu G) (bytes Bytes)) (→ Sky) (! IO) (∀ (G)) (⊨ (Gpu G))
      (unless (= (array-length bytes) 65664) (panic "invalid baked environment"))
      (let* ((texture (create-texture gpu (new Texture-Descriptor (label "ibl/specular")
                                               (width 32)
                                               (height 32)
                                               (layers 6)
                                               (mips 6)
                                               (format (Rgba16-Float))
                                               (usage
                                                (list (Texture-Binding) (Texture-Copy-Dst))))))
             (view (create-view gpu texture (new Texture-View-Descriptor (dimension (View-Cube))
                                                 (base-layer 0)
                                                 (layers 6)
                                                 (base-mip 0)
                                                 (mips 6)))))
        (let loop ((level 0) (side 32) (start 144))
          (when (< level 6)
            (let ((stride (* 8 (* side side))))
              (for-each (lambda (face) (let ((at (+ start (* face stride))))
                                         (write-texture gpu
                                                        (new Texture-Copy
                                                          (texture texture)
                                                          (mip (i64->i32 level))
                                                          (x 0) (y 0) (layer (i64->i32 face)))
                                                        (i64->i32 (* 8 side))
                                                        (i64->i32 side)
                                                        (i64->i32 side)
                                                        (subarray bytes at (+ at stride)))))
                        (iota 6))
              (loop (+ level 1) (quotient side 2) (+ start (* 6 stride))))))
        (new Sky (baked bytes) (cube (new Plane (texture texture) (view view)))
             (diffuse (uniform-buffer gpu "ibl/diffuse" (subarray bytes 0 144))))))
    ;; The baked sky of one of the four times of day: morning, high sun,
    ;; golden hour and moonrise.
    (define (daylight-bytes (id I64)) (→ Bytes)
      (case id ((0) morning) ((1) high-sun) ((2) golden-hour) (else moonrise)))
    ;; The key light of a time of day: the direction toward it, its
    ;; irradiance, and the cosine of its disc's radius in the sky.
    (record Daylight
      ((direction V3)
       (color V3)
       (disc F64)))
    (define (daylight (id I64)) (→ Daylight)
      (new Daylight
        (direction (key-direction id))
        (color (key-color id))
        (disc (if (= id 3) 0.997 0.99985))))
    ;; A baked sky of unit radiance everywhere.
    (define furnace-bytes (→ Bytes) white-sky)
    (define (release-sky (gpu G) (sky Sky)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (release-plane gpu (● sky cube)) (destroy gpu (Buffer-Object (● sky diffuse))))
    (define (make-brdf (gpu G)) (→ Plane) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((p (make-plane gpu
                           "ibl/brdf"
                           32
                           32
                           (Rgba16-Float)
                           (list (Texture-Binding) (Texture-Copy-Dst)))))
        (write-texture gpu (whole-texture (● p texture)) 256 32 32 brdf-lut) p))

    ;; A dropped RGBE panorama is decoded once and passed through the bake used by the producer.
    (define (byte (b Bytes) (i I64)) (→ I64) (i32->i64 (u8->i32 (array-ref b i))))
    (define (decode-rows (hdr Hdr)) (→ Bytes)
      (let* ((w (● hdr width)) (h (● hdr height)) (b (● hdr bytes)) (rows (● hdr rows))
             (pixels (make-array (* 4 (* w h)) (i32->u8 0))))
        (for-each (lambda (y)
                    (let ((start
                           (fold-left (lambda (acc k) (+ (* acc 256) (byte rows (+ (* 4 y) k))))
                                      0
                                      (list 3 2 1 0))))
                      (let channel ((c 0) (at (+ start 4)))
                        (when (< c 4)
                          (let run ((x 0) (cursor at))
                            (if (= x w) (channel (+ c 1) cursor)
                                (let* ((code (byte b cursor)) (repeat (> code 128))
                                       (n (if repeat (- code 128) code)))
                                  (for-each
                                   (lambda (k) (array-set! pixels (+ c (* 4 (+ (* w y) (+ x k))))
                                                           (array-ref b
                                                                      (+ cursor
                                                                         (+ 1 (if repeat 0 k))))))
                                   (iota n))
                                  (run (+ x n) (+ cursor (+ 1 (if repeat 1 n))))))))))) (iota h))
        pixels))
    ;; A Radiance panorama baked as a sky.
    (define (hdr-bytes (hdr Hdr)) (→ Bytes)
      (let* ((b (decode-rows hdr)) (w (● hdr width)) (h (● hdr height))
             (sample (lambda ((d V3)) (→ V3)
                       (let* ((u (+ 0.5 (/ (atan2 (● d z) (● d x)) (* 2.0 pi))))
                              (x (modulo (f64->i64 (floor (* u (i64->f64 w)))) w))
                              (y (min (- h 1)
                                      (f64->i64 (* (/ (acos (max -1.0 (min 1.0 (● d y)))) pi)
                                                   (i64->f64 h)))))
                              (i (* 4 (+ x (* y w))))
                              (k (expt 2.0 (- (i64->f64 (byte b (+ i 3))) 136.0))))
                         (scaled (v3 (i64->f64 (byte b i))
                                     (i64->f64 (byte b (+ i 1)))
                                     (i64->f64 (byte b (+ i 2))))
                                 k)))))
        (bake-environment sample)))

    ;; ---- Views ----

    ;; Every forward pass writes to a renderer-owned view. Geometry chooses its
    ;; own pipeline and projection. Only the compositor knows the surface format.

    (define (display-plane (gpu G) (w I32) (h I32)) (→ Plane) (! IO) (∀ (G)) (⊨ (Gpu G))
      (make-plane gpu "forward/output" w h (Rgba8-Unorm)
                  (list (Render-Attachment)
                        (Texture-Binding)
                        (Storage-Binding)
                        (Texture-Copy-Src))))

    (define (rgb-color (rgb I32)) (→ Color)
      (let ((channel (lambda ((shift I32))
                       (→ F64)
                       (/ (i32->f64 (i32-and (i32-shift-right/logical rgb shift) 255)) 255.0))))
        (new Color (red (channel 16)) (green (channel 8)) (blue (channel 0)) (alpha 1.0))))
    ;; A multisampled color attachment resolves into target. Depth can be
    ;; cleared for lit meshes, read after a prepass, or absent for ordered sprites.
    (define (begin-forward-pass (gpu G) (encoder Gpu-Command-Encoder) (target Gpu-Texture-View)
                                (multi (Option Plane))
                                (background Color)
                                (depth (Option Depth-Attachment)))
      (→ Gpu-Render-Pass) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((color (match multi
                     ((None) (new Color-Attachment (view target) (resolve (None))
                                  (load (Clear background)) (store #t)))
                     ((Some plane)
                      (new Color-Attachment (view (● plane view)) (resolve (Some target))
                           (load (Clear background)) (store #f))))))
        (begin-render-pass gpu
                           encoder
                           (new Render-Pass-Descriptor
                             (colors (list (Some color)))
                             (depth depth)))))

    ;; ---- Point and spot lights ----

    ;; Point and spot lights in world space. A fragment visits its ground cell and
    ;; the small moving list. Each fixture occupies three consecutive RGBA texels.

    (record Punctual
      ((position Vec4f)
       (intensity Vec4f)
       (axis Vec4f)) (deriving Serialize Deserialize))
    (define (point-light (p Vec3f) (rgb Vec3f) (reach F32)) (→ Punctual)
      (unless (and (> reach 0.0) (>= (min (● rgb x) (min (● rgb y) (● rgb z))) 0.0))
        (panic "light needs a positive range and nonnegative intensity"))
      (new Punctual (position (v4 (● p x) (● p y) (● p z) reach))
           (intensity (v4 (● rgb x) (● rgb y) (● rgb z) 0.0)) (axis (v4 0.0 0.0 0.0 -1.0))))
    (define (spot-light (p Vec3f) (rgb Vec3f) (reach F32) (aim Vec3f) (cutoff F32)) (→ Punctual)
      (let* ((x (● aim x)) (y (● aim y)) (z (● aim z))
             (n (f64->f32 (sqrt (f32->f64 (+ (* x x) (+ (* y y) (* z z))))))))
        (unless (and (> n 0.0) (>= cutoff 0.0) (< cutoff 1.0)) (panic "invalid spotlight cone"))
        (Punctual-axis-set (point-light p rgb reach) (v4 (/ x n) (/ y n) (/ z n) cutoff))))
    (record Light-Grid
      ((plane Plane)
       (moving-capacity I64)))
    (define texel (→ (Shape Vec4f)) (shape))
    (define (as-float (n I64)) (→ F32) (f64->f32 (i64->f64 n)))
    (define (punctual-words (p Punctual))
      (→ (List Vec4f))
      (list (● p position) (● p intensity) (● p axis)))
    (define (bounds (lights (List Punctual))) (→ Vec4f)
      (fold-left (lambda (b lamp)
                   (let ((p (● lamp position)))
                     (v4 (min (● b x) (- (● p x) (● p w))) (min (● b y) (- (● p z) (● p w)))
                         (max (● b z) (+ (● p x) (● p w))) (max (● b w) (+ (● p z) (● p w))))))
                 (v4 1e30 1e30 -1e30 -1e30) lights))
    (define (bin (p F32) (origin F32) (step F32) (side I64)) (→ I64)
      (max 0 (min (- side 1) (f64->i64 (floor (f32->f64 (/ (- p origin) step)))))))
    (define (cell-lights (lights (List Punctual)) (b Vec4f) (step F32) (side I64))
      (→ (Array (List Punctual)))
      (let ((cells (make-array (* side side) (ann (Nil) (List Punctual)))))
        (for-each (lambda (lamp)
                    (let* ((p (● lamp position)) (r (● p w))
                           (x0 (bin (- (● p x) r) (● b x) step side))
                           (x1 (bin (+ (● p x) r) (● b x) step side))
                           (z0 (bin (- (● p z) r) (● b y) step side))
                           (z1 (bin (+ (● p z) r) (● b y) step side)))
                      (let rows ((z z0))
                        (when (<= z z1)
                          (let cols ((x x0))
                            (when (<= x x1) (let ((i (+ (* z side) x)))
                                              (array-set! cells i (Cons lamp (array-ref cells i))))
                                  (cols (+ x 1))))
                          (rows (+ z 1)))))) lights) cells))
    (define (cell-spans (cells (List (List Punctual))) (start I64)) (→ (List Vec4f))
      (let loop ((rest cells) (at start) (out (ann (Nil) (List Vec4f))))
        (match rest ((Nil) (reverse out))
               ((Cons cell tail) (let ((n (length cell)))
                                   (loop tail
                                         (+ at (* 3 n))
                                         (Cons (v4 (as-float at) (as-float n) 0.0 0.0) out)))))))
    (define (upload-grid (gpu G) (frame Vec4f) (cells (List (List Punctual))) (capacity I64))
      (→ Light-Grid) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let* ((fixtures (concatenate (map punctual-words (concatenate cells))))
             (static (+ 1 (+ (length cells) (length fixtures))))
             (width (max (+ 1 (* 3 capacity)) (f64->i64 (ceiling (sqrt (i64->f64 static))))))
             (height (+ 1 (quotient (+ static (- width 1)) width)))
             (data (concatenate (list (map (lambda (_) (v4 0.0 0.0 0.0 0.0)) (iota width))
                                      (list frame)
                                      (cell-spans cells (+ width (+ 1 (length cells))))
                                      fixtures)))
             (bytes (pack texel data)))
        ;; WebGPU guarantees 8192 texels per axis. All offsets below 2^24
        ;; remain exact in the float texture and in the shader's integer load.
        (when (or (> (max width height) 8192) (>= (+ width static) 16777216))
          (panic "light grid exceeds texture capacity"))
        (let ((plane (make-plane gpu "forward/local-lights" (i64->i32 width) (i64->i32 height)
                                 (Rgba32-Float) (list (Texture-Binding) (Texture-Copy-Dst)))))
          (write-texture gpu (whole-texture (● plane texture)) (i64->i32 (* width 16))
                         (i64->i32 width) (i64->i32 height)
                         (array-append bytes
                                       (make-array (- (* 16 (* width height)) (array-length bytes))
                                                   (i32->u8 0))))
          (new Light-Grid (plane plane) (moving-capacity capacity)))))
    (define (light-grid (gpu G) (lights (List Punctual)) (capacity I64))
      (→ Light-Grid) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (unless (and (>= capacity 0) (<= capacity 2730))
        (panic "moving lights must fit the texture's first row"))
      (let* ((b (if (null? lights) (v4 0.0 0.0 0.0 0.0) (bounds lights)))
             (span (max (- (● b z) (● b x)) (- (● b w) (● b y))))
             (side (max 1 (min 256 (f64->i64 (ceiling (/ (f32->f64 span) 24.0))))))
             (step (max 1.0 (/ span (as-float side)))))
        (upload-grid gpu (v4 (● b x) (● b y) step (as-float side))
                     (array->list (cell-lights lights b step side)) capacity)))
    (define (update-moving-lights! (gpu G) (g Light-Grid) (lights (List Punctual)))
      (→ Unit) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let* ((n (length lights)) (width (i64->i32 (+ 1 (* 3 n)))))
        (when (> n (● g moving-capacity)) (panic "moving lights exceed the scene capacity"))
        (write-texture gpu (whole-texture (● g plane texture)) (* 16 width) width 1
                       (pack texel (Cons (v4 (as-float n) 0.0 0.0 0.0)
                                         (concatenate (map punctual-words lights)))))))

    ;; ---- Transparent shells ----

    ;; A transparent draw is one consistently wound convex shell or planar polygon. Weld UV and
    ;; normal seams by their positions for this construction-time test only.

    (record Edge
      ((a I64)
       (b I64)
       (face I64)
       (opposite V3)
       (used Bool)))
    (record Shell
      ((verts (Table I64))
       (edges (Table Edge))
       (volume F64)
       (folds (List F64))))
    (define (point (v (List F64))) (→ V3) (! Suspend)
      (unless (and (= (length v) 3) (every? (lambda (x) (<= (abs x) 3.4028234663852886e38)) v))
        (unreadable "invalid transparent vertex position"))
      (v3 (list-ref v 0) (list-ref v 1) (list-ref v 2)))
    (define (component-key (v F64)) (→ String)
      (repr (if (= v 0.0) (ann 0 I32) (f32->bits (f64->f32 v)))))
    (define (position-key (p V3)) (→ String)
      (string-join (list (component-key (● p x)) (component-key (● p y)) (component-key (● p z)))
                   "/"))
    (define (root (parents (Array I64)) (i I64)) (→ I64)
      (let ((p (array-ref parents i))) (if (= p i) i (root parents p))))
    (define (convex-shell? (vertices (List (List F64))) (indices (List I64)))
      (→ Bool)
      (! IO Suspend)
      (match (attempt-reading
              (lambda () (validate-shell (list->array (map point vertices)) indices)))
        ((Ok _) #t) ((Err _) #f)))
    (define (validate-shell (p (Array V3)) (indices (List I64))) (→ Unit) (! Suspend)
      (unless (and (> (length indices) 0) (= (remainder (length indices) 3) 0)
                   (every? (lambda (i) (and (>= i 0) (< i (array-length p)))) indices))
        (unreadable "invalid transparent triangle indices"))
      (let* ((ix (list->array indices)) (n (quotient (array-length ix) 3))
             (origin (array-ref p (array-ref ix 0))) (parents (array-generate n (lambda (i) i)))
             (shell
              (new Shell (verts (empty-table)) (edges (empty-table)) (volume 0.0) (folds (Nil)))))
        (let ((vertex (lambda ((i I64)) (→ I64)
                        (let ((k (position-key (array-ref p i))))
                          (match (table-ref (● shell verts) k) ((Some found) found)
                                 ((None)
                                  (set! (● shell verts) (table-set (● shell verts) k i))
                                  i))))))
          (for-each (lambda (face)
                      (let* ((at
                              (lambda ((k I64)) (→ I64) (vertex (array-ref ix (+ (* 3 face) k)))))
                             (ids (list (at 0) (at 1) (at 2)))
                             (a (array-ref p (at 0)))
                             (b (array-ref p (at 1)))
                             (c (array-ref p (at 2))))
                        (when (<= (squared (cross (v- b a) (v- c a))) 0.0)
                          (unreadable "degenerate transparent triangle"))
                        (set! (● shell volume)
                              (+ (● shell volume)
                                 (dot (v- a origin) (cross (v- b origin) (v- c origin)))))
                        (for-each (lambda (k)
                                    (let* ((u (list-ref ids k))
                                           (v (list-ref ids (remainder (+ k 1) 3)))
                                           (third
                                            (array-ref p (list-ref ids (remainder (+ k 2) 3))))
                                           (key
                                            (string-append (repr (min u v)) "/" (repr (max u v)))))
                                      (match (table-ref (● shell edges) key)
                                        ((None) (set! (● shell edges) (table-set (● shell edges) key
                                                                                 (new Edge
                                                                                   (a u)
                                                                                   (b v)
                                                                                   (face face)
                                                                                   (opposite third)
                                                                                   (used #f)))))
                                        ((Some e)
                                         (when (or (● e used) (not (= (● e b) u)))
                                           (unreadable
                                            "nonmanifold or inconsistent transparent edge"))
                                         (set! (● e used) #t)
                                         (array-set! parents
                                                     (root parents face)
                                                     (root parents (● e face)))
                                         (let* ((edge (v- (array-ref p v) (array-ref p u)))
                                                (h (v- third (array-ref p u)))
                                                (other (v- (● e opposite) (array-ref p u)))
                                                (n1 (cross edge h)) (n2 (cross other edge))
                                                (scale (sqrt (* (dot n1 n1) (dot n2 n2)))))
                                           (when (<= (/ (dot n1 n2) scale) -0.999999999)
                                             (unreadable "folded-back transparent edge"))
                                           (set! (● shell folds)
                                                 (Cons (/ (* (dot n1 other) (sqrt (dot edge edge)))
                                                          scale)
                                                       (● shell folds))))))))
                                  (list 0 1 2)))) (iota n)))
        (unless (every? (lambda (i) (= (root parents i) (root parents 0))) (iota n))
          (unreadable "disconnected transparent triangles"))
        (let* ((border (filter (lambda (e) (not (● e used))) (table-values (● shell edges))))
               (euler (- (+ (table-count (● shell verts)) n) (table-count (● shell edges)))))
          (if (null? border)
              (unless (and (= euler 2) (not (= (● shell volume) 0.0))
                           (every?
                            (lambda (d) (<= (* (if (< (● shell volume) 0.0) -1.0 1.0) d) 0.000001))
                            (● shell folds)))
                (unreadable "transparent mesh has a reflex dihedral or invalid shell"))
              (unless (and (= euler 1) (planar-polygon? p ix border (table-values (● shell verts))))
                (unreadable "open transparent mesh must be a convex planar polygon"))))))

    ;; A consistently wound planar disk is convex iff every boundary edge
    ;; supports it: all vertices lie on the interior side of that edge.
    (define (planar-polygon? (p (Array V3)) (ix (Array I64)) (border (List Edge)) (used (List I64)))
      (→ Bool)
      (let* ((at (lambda ((k I64)) (→ V3) (array-ref p (array-ref ix k))))
             (a (at 0)) (normal (unit-vector (cross (v- (at 1) a) (v- (at 2) a))))
             (points (map (lambda (i) (array-ref p i)) used))
             (eps
              (* 0.000001 (sqrt (fold-left (lambda (m v) (max m (squared (v- v a)))) 0.0 points)))))
        (and (every? (lambda (v) (<= (abs (dot normal (v- v a))) eps)) points)
             (every? (lambda (edge)
                       (let* ((a (array-ref p (● edge a))) (b (array-ref p (● edge b)))
                              (inward (unit-vector (cross normal (v- b a)))))
                         (every? (lambda (v) (>= (dot inward (v- v a)) (negate eps))) points)))
                     border))))

    (define (validate-primitive (bytes Bytes) (prim Primitive)) (→ Unit) (! Suspend)
      (let* ((pos (● prim positions))
             (points (array-generate (● pos count)
                                     (lambda (i) (point (position-at bytes 0 pos i)))))
             (indices (match (● prim indices)
                        ((None) (iota (● pos count)))
                        ((Some a)
                         (map (lambda (i) (uint-le bytes (+ (● a offset) (* i (● a stride)))
                                                   (case (● a component)
                                                     ((5121) 1)
                                                     ((5123) 2)
                                                     (else 4))))
                              (iota (● a count)))))))
        (validate-shell points indices)))
    (define (check-transparent-meshes (g Gltf) (buffers (List Bytes)) (materials (List Material)))
      (→ Unit) (! Suspend)
      (when debug-build?
        (let ((blends (filter (lambda (p)
                                (let ((m (● p primitive material)))
                                  (blended-material?
                                   (● (list-ref materials (if (< m 0) (- (length materials) 1) m))
                                      alpha))))
                              (● g placed))))
          (unless (null? blends)
            (let ((bytes (make-array (● g size) (i32->u8 0))))
              (for-each
               (lambda (b) (array-copy! bytes (● b first start) (● b second) 0 (● b first length)))
               (zip (● g buffers) buffers))
              (for-each (lambda (p) (validate-primitive bytes (● p primitive))) blends))))))

    ;; ---- Scenes on the device ----

    ;; The native vertex and index buffers, texture maps and draw ranges of a glTF scene.

    (record Draw-Range
      ((first I32)
       (count I32)
       (material I64)
       (center Vec3f)))
    (record Map-Image
      ((texture Gpu-Texture)
       (view Gpu-Texture-View)))
    (record Scene-Images
      ((maps (Array Map-Image))
       (sampler Gpu-Sampler)))
    (record Unpacker
      ((vertices Gpu-Compute-Pipeline)
       (triangles Gpu-Compute-Pipeline)))
    ;; A model's materials, the images they read, and each material's frames,
    ;; the looks its instances choose among. Models made from one asset share
    ;; one, as a city's street sectors share the city's.
    (record Palette
      ((materials (List Material))
       (images Scene-Images)
       (frames (List (List Material-Frame)))))
    ;; A mesh's geometry in its own space: its vertices, indices and draws,
    ;; one a primitive, the palette its draws' materials index, its skin, and
    ;; its bounds.
    (record Model
      ((vertices Gpu-Buffer)
       (indices Gpu-Buffer)
       (vertex-count I64)
       (palette Palette)
       (draws (List Draw-Range))
       (skin (Option Skin-Layout))
       (low (List F64))
       (high (List F64))))
    (define vertex-stride (→ I64) 48)
    (define (draw-ranges (gltf Gltf) (default-material I64)) (→ (List Draw-Range))
      (let loop ((items (● gltf placed)) (first 0) (draws (ann (Nil) (List Draw-Range))))
        (match items
          ((Nil) (reverse draws))
          ((Cons p more)
           (let* ((prim (● p primitive)) (n (index-count prim)) (c (placed-center p)))
             (loop more (+ first n)
                   (Cons (new Draw-Range (first (i64->i32 first)) (count (i64->i32 n))
                              (material
                               (if (< (● prim material) 0) default-material (● prim material)))
                              (center (new Vec3f (x (f64->f32 (list-ref c 0)))
                                           (y (f64->f32 (list-ref c 1)))
                                           (z (f64->f32 (list-ref c 2))))))
                         draws)))))))
    ;; ---- Instances ----

    ;; How one instance shows its material: a tint, whose alpha is the
    ;; opacity, the region of the material's images it shows, its offset
    ;; then its size, and its glow in `light`'s x, from 0, lit, to 1, the
    ;; surface's own color unlit. A material's frames are a table its
    ;; instances index.
    (record Material-Frame
      ((tint Vec4f)
       (region Vec4f)
       (light Vec4f))
      (deriving Pod Serialize Deserialize))

    (define frame-shape (→ (Shape Material-Frame)) (shape))

    (define default-frame
      (→ Material-Frame)
      (new Material-Frame
        (tint (v4 1.0 1.0 1.0 1.0))
        (region (v4 0.0 0.0 1.0 1.0))
        (light (v4 0.0 0.0 0.0 0.0))))

    ;; An instance's record, read per instance by the vertex stage: the index
    ;; of its first bone, bone 0 its root; of its material frame; of its
    ;; model's first skin influence, or -1 for a rigid model; and how many of
    ;; the model's vertices come before its skinned ones.
    (record Placing
      ((bone I32)
       (frame I32)
       (influence I32)
       (prefix I32))
      (deriving Pod))

    (define placing-shape (→ (Shape Placing)) (shape))

    (define identity-bone
      (→ Mat4x4f)
      (new Mat4x4f
        (x (v4 1.0 0.0 0.0 0.0))
        (y (v4 0.0 1.0 0.0 0.0))
        (z (v4 0.0 0.0 1.0 0.0))
        (w (v4 0.0 0.0 0.0 1.0))))

    (record Surface-Material
      ((base-color Vec4f)
       (emissive Vec4f)
       (factors Vec4f)
       (textures Vec4i)
       (flags Vec4i)
       (optics Vec4f)
       (frames Vec4i))
      (deriving Pod))

    (define material-shape (→ (Shape Surface-Material)) (shape))

    (define (read-model-file (read (Fn (List String) → (List Bytes) ! IO Suspend)) (path String))
      (→ Gltf)
      (! IO Suspend)
      (read-gltf (list-ref (read (list path)) 0) (directory-of path)))
    (define (scene-files (read (Fn (List String) → (List Bytes) ! IO Suspend))
                         (paths (List String)))
      (→ (List (Pair String Bytes))) (! IO Suspend)
      (zip paths (read paths)))
    (define (model-files (g Gltf) (read (Fn (List String) → (List Bytes) ! IO Suspend)))
      (→ (List (Pair String Bytes))) (! IO Suspend)
      (scene-files read (file-paths g)))
    (define (model-buffer-files (g Gltf) (read (Fn (List String) → (List Bytes) ! IO Suspend)))
      (→ (List (Pair String Bytes))) (! IO Suspend)
      (scene-files read (source-paths (map (lambda (b) (● b source)) (● g buffers)))))
    (define (model-buffers (g Gltf) (files (List (Pair String Bytes)))) (→ (List Bytes)) (! Suspend)
      (map (lambda (b) (buffer-bytes b files)) (● g buffers)))
    ;; The bytes of each of a glTF's images.
    (define (gltf-images (g Gltf) (files (List (Pair String Bytes))) (buffers (List Bytes)))
      (→ (List Bytes)) (! Suspend)
      (map (lambda (im) (source-bytes im files buffers)) (● g images)))
    ;; One frame, which changes nothing, for each material.
    (define (default-frames (materials (List Material))) (→ (List (List Material-Frame)))
      (map (lambda (m) (list default-frame)) materials))
    ;; A palette of `materials`, the images they index decoded, and at least
    ;; one frame a material.
    (define (make-palette (gpu G)
                          (materials (List Material))
                          (images (List Bytes))
                          (frames (List (List Material-Frame))))
      (→ Palette) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (unless (and (= (length frames) (length materials))
                   (every? (lambda (t) (not (null? t))) frames))
        (panic "a palette needs at least one frame for each material"))
      (new Palette
        (materials materials)
        (images (new Scene-Images (maps (scene-maps gpu images)) (sampler (repeating-sampler gpu))))
        (frames frames)))

    ;; The glTF's primitives unpacked into one vertex and one index buffer,
    ;; their node matrices applied, so the model's space is the asset's.
    (define (upload-model (gpu G)
                          (kernels Unpacker)
                          (gltf Gltf)
                          (buffers (List Bytes))
                          (palette Palette)
                          (skin (Option Skin-Layout)))
      (→ Model) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (when (null? (● gltf placed)) (unreadable "the scene has no triangles"))
      (let* ((counts (placed-counts gltf))
             (geometry (unpack-geometry gpu kernels gltf counts buffers))
             (bounds (gltf-bounds gltf)))
        (match skin
          ((Some layout)
           (unless (and (> (● layout vertices) 0) (<= (● layout vertices) (● counts first)))
             (panic "a skin covers more vertices than the model has")))
          ((None) (unit)))
        (new Model
          (vertices (● geometry first))
          (indices (● geometry second))
          (vertex-count (● counts first))
          (palette palette)
          (draws (draw-ranges gltf (- (length (● palette materials)) 1)))
          (skin skin)
          (low (● bounds first))
          (high (● bounds second)))))

    (define (release-model (gpu G) (model Model)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (destroy gpu (Buffer-Object (● model vertices)))
      (destroy gpu (Buffer-Object (● model indices))))

    (define (release-palette (gpu G) (palette Palette)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (release-scene-images gpu (● palette images)))
    (define (release-scene-images (gpu G) (images Scene-Images)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (for-each (lambda (map) (destroy gpu (View-Object (● map view)))
                        (destroy gpu (Texture-Object (● map texture))))
                (array->list (● images maps)))
      (destroy gpu (Sampler-Object (● images sampler))))
    ;; ---- Skins and poses ----

    ;; Position and cosine of yaw, then positive scale and sine of yaw.
    (record Object-Pose
      ((place Vec4f)
       (size Vec4f))
      (deriving Pod))

    (define (pose-matrix (pose Object-Pose)) (→ Mat4x4f)
      (let* ((p (● pose place)) (s (● pose size)) (c (● p w)) (a (● s w)))
        (new Mat4x4f
          (x (v4 (* c (● s x)) 0.0 (negate (* a (● s x))) 0.0))
          (y (v4 0.0 (● s y) 0.0 0.0))
          (z (v4 (* a (● s z)) 0.0 (* c (● s z)) 0.0)) (w (v4 (● p x) (● p y) (● p z) 1.0)))))

    (define influence-shape (→ (Shape Influence)) (shape))

    (define (bound-influence? (v Influence) (slots I64)) (→ Bool)
      (let ((j (● v joints)) (w (● v weights)))
        (and (>= (min (min (● j x) (● j y)) (min (● j z) (● j w))) 0)
             (< (i32->i64 (max (max (● j x) (● j y)) (max (● j z) (● j w)))) slots)
             (>= (min (min (● w x) (● w y)) (min (● w z) (● w w))) 0.0)
             (< (abs (- (+ (+ (● w x) (● w y)) (+ (● w z) (● w w))) 1.0)) 0.0001))))

    ;; A model's skin: its last `vertices` vertices each name up to four of
    ;; its `joints` and their weights, and the vertices before them follow
    ;; the root. An instance's joint j is its bone 1 + j, after the root.
    (record Skin-Layout
      ((bytes Bytes)
       (joints I64)
       (vertices I64))
      (deriving Serialize Deserialize))

    ;; The skins of a model's rigs, each rig's joints numbered after the
    ;; last's, its vertices after the last's.
    (define (pack-skin (skins (List Skin-Binding))) (→ Skin-Layout)
      (let loop ((rest skins) (base 0) (ranges (Nil)))
        (match rest
          ((Nil)
           (let ((vertices (concatenate (reverse ranges))))
             (new Skin-Layout
               (bytes (pack influence-shape vertices))
               (joints base)
               (vertices (length vertices)))))
          ((Cons skin next)
           (let ((n (● skin slots)) (vertices (● skin vertices)))
             (unless (and (> n 0)
                          (not (null? vertices))
                          (every? (lambda (v) (bound-influence? v n)) vertices))
               (panic "invalid vertex influence"))
             (loop next
                   (+ base n)
                   (Cons (map (lambda (v) (shift-influence v (i64->i32 base))) vertices)
                         ranges)))))))

    ;; ---- Sources ----

    ;; The files the scene's buffers and images name.
    (define (file-paths (gltf Gltf)) (→ (List String))
      (source-paths
       (append (map (lambda (buffer) (● buffer source)) (● gltf buffers)) (● gltf images))))
    (define (source-paths (sources (List Source))) (→ (List String))
      (fold-right (lambda (source paths)
                    (match source
                      ((File-Source path) (Cons path paths))
                      (_ paths)))
                  (Nil)
                  sources))

    ;; A scene with something to draw, at least a unit across.
    (define (drawable (gltf Gltf)) (→ Gltf) (! Suspend)
      (if (null? (● gltf placed))
          (unreadable "the scene has no triangles")
          (at-least-a-unit gltf)))

    (define (at-least-a-unit (gltf Gltf)) (→ Gltf)
      (let* ((bounds (gltf-bounds gltf))
             (extent (fold-left max
                                0.0
                                (map (lambda (axis)
                                       (- (list-ref (● bounds second) axis)
                                          (list-ref (● bounds first) axis)))
                                     (iota 3)))))
        (if (and (> extent 0.0) (< extent 1.0)) (gltf-scaled gltf (/ 1.0 extent)) gltf)))

    ;; Up to and with its last slash.
    (define (directory-of (url String)) (→ String)
      (match (string-index-right url #\/)
        ((Some index) (substring url 0 (+ index 1)))
        ((None) "")))



    ;; A scene without materials draws with glTF's default, white and
    ;; rough.
    ;; A material's uniform. Its frames begin at `base` in every palette's
    ;; frames, laid end to end, and an instance's frame ID counts from there.
    (define (surface-material (m Material) (base I64)) (→ Surface-Material)
      (let ((color (map f64->f32 (● m base-color))) (glow (map f64->f32 (● m emissive))))
        (new Surface-Material
          (base-color (new Vec4f
                        (x (list-ref color 0))
                        (y (list-ref color 1))
                        (z (list-ref color 2))
                        (w (list-ref color 3))))
          (emissive (new Vec4f (x (list-ref glow 0)) (y (list-ref glow 1)) (z (list-ref glow 2))
                         (w (f64->f32 (● m alpha-cutoff)))))
          (factors (new Vec4f
                     (x (f64->f32 (● m metallic)))
                     (y (f64->f32 (● m roughness)))
                     (z (f64->f32 (● m normal-scale)))
                     (w (i64->f32 (alpha-code (● m alpha))))))
          (textures (new Vec4i
                      (x (i64->i32 (● m base-texture)))
                      (y (i64->i32 (● m metal-rough-texture)))
                      (z (i64->i32 (● m normal-texture)))
                      (w (i64->i32 (● m emissive-texture)))))
          (optics
           (new Vec4f (z (f64->f32 (● m occlusion-strength))) (w (i64->f32 (● m occlusion-texture)))
                (x (f64->f32 (● m diffuse-transmission)))
                (y (f64->f32 (● m fiber-anisotropy)))))
          (flags
           (new Vec4i
             (x (if (● m double-sided) 1 0))
             (y (if (● m water) 1 0))
             (z (i64->i32 (f64->i64 (round (* 255.0 (● m subsurface))))))
             (w 0)))
          (frames (new Vec4i (x (i64->i32 base)) (y 0) (z 0) (w 0))))))

    ;; ---- Geometry ----

    ;; One placed primitive's accessors as unpack.wgsl.scm reads them, and
    ;; the matrices that place its positions and its normals.
    (record Unpack
      ((first-vertex I32)
       (first-index I32)
       (material I32)
       (pad I32)
       (positions Vec4i)
       (normals Vec4i)
       (uvs Vec4i)
       (tangents Vec4i)
       (indices Vec4i)
       (matrix Mat4x4f)
       (normal-matrix Mat4x4f))
      (deriving Pod))

    (define unpack-shape (→ (Shape Unpack)) (shape))

    ;; How many vertices and indices the placed primitives have in all.
    (define (placed-counts (gltf Gltf)) (→ (Pair I64 I64))
      (fold-left (lambda (counts placed)
                   (Pair (+ (● counts first) (● placed primitive positions count))
                         (+ (● counts second) (index-count (● placed primitive)))))
                 (Pair 0 0)
                 (● gltf placed)))

    (define (index-count (primitive Primitive)) (→ I64)
      (match (● primitive indices)
        ((Some indices) (* 3 (quotient (● indices count) 3)))
        ((None) (* 3 (quotient (● primitive positions count) 3)))))

    ;; Each placed primitive's Unpack, from the first vertex and index of
    ;; the ones before it.
    (define (unpacks-of (gltf Gltf)) (→ (List Unpack))
      (reverse (● (fold-left (lambda (state placed)
                               (let ((at (● state first)))
                                 (Pair (Pair (+ (● at first) (● placed primitive positions count))
                                             (+ (● at second) (index-count (● placed primitive))))
                                       (Cons (unpack-of placed (● at first) (● at second))
                                             (● state second)))))
                             (Pair (Pair 0 0) (Nil))
                             (● gltf placed))
                  second)))

    (define (unpack-of (placed Placed) (first-vertex I64) (first-index I64)) (→ Unpack)
      (let ((primitive (● placed primitive)))
        (new Unpack
          (first-vertex (i64->i32 first-vertex))
          (first-index (i64->i32 first-index))
          (material (i64->i32 (max 0 (● primitive material))))
          (pad 0)
          (positions (accessor (Some (● primitive positions))))
          (normals (accessor (● primitive normals)))
          (uvs (accessor (● primitive uvs)))
          (tangents (accessor (● primitive tangents)))
          (indices (accessor (● primitive indices)))
          (matrix (matrix-from (● placed matrix)))
          (normal-matrix (matrix-from (normal-matrix (● placed matrix)))))))

    (define (accessor (attribute (Option Attribute))) (→ Vec4i)
      (match attribute
        ((Some a)
         (new Vec4i
           (x (i64->i32 (● a offset)))
           (y (i64->i32 (● a stride)))
           (z (i64->i32 (● a component)))
           (w (if (● a normalized) 1 0))))
        ((None) (new Vec4i (x -1) (y 0) (z 0) (w 0)))))

    ;; The inverse transpose of the upper 3x3, up to a positive scale: its
    ;; cofactors, negated when the matrix mirrors, so normals stay outward.
    (define (normal-matrix (m (List F64))) (→ (List F64))
      (let* ((at (lambda ((r I64) (c I64))
                   (→ F64)
                   (list-ref m (+ (* 4 (remainder c 3)) (remainder r 3)))))
             (cofactor (lambda ((r I64) (c I64)) (→ F64)
                         (- (* (at (+ r 1) (+ c 1)) (at (+ r 2) (+ c 2)))
                            (* (at (+ r 1) (+ c 2)) (at (+ r 2) (+ c 1))))))
             (det (+ (* (at 0 0) (cofactor 0 0))
                     (+ (* (at 0 1) (cofactor 0 1)) (* (at 0 2) (cofactor 0 2)))))
             (sign (if (< det 0.0) -1.0 1.0)))
        (concatenate (map (lambda (c)
                            (if (= c 3)
                                (list 0.0 0.0 0.0 1.0)
                                (list (* sign (cofactor 0 c))
                                      (* sign (cofactor 1 c))
                                      (* sign (cofactor 2 c))
                                      0.0)))
                          (iota 4)))))

    ;; The scene's buffers laid end to end on the device, unpacked into the
    ;; vertex and index buffers.
    (define (unpacked (gpu G) (gltf Gltf) (counts (Pair I64 I64)) (buffers (List Bytes)))
      (→ (Pair Gpu-Buffer Gpu-Buffer)) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let* ((kernels (make-unpacker gpu))
             (geometry (unpack-geometry gpu kernels gltf counts buffers)))
        (release-unpacker gpu kernels) geometry))
    (define (unpack-geometry (gpu G)
                             (kernels Unpacker)
                             (gltf Gltf)
                             (counts (Pair I64 I64))
                             (buffers (List Bytes)))
      (→ (Pair Gpu-Buffer Gpu-Buffer)) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let* ((data (storage-buffer gpu "scene/data" (● gltf size) (list (Copy-Dst))))
             (unpacks (storage-of gpu "scene/unpacks" (pack unpack-shape (unpacks-of gltf))))
             (vertices
              (storage-buffer gpu
                              "scene/vertices"
                              (* vertex-stride (● counts first))
                              (list (Vertex) (Copy-Src))))
             (indices (storage-buffer gpu "scene/indices" (* 4 (● counts second)) (list (Index)))))
        (for-each (lambda (laid)
                    (write-buffer gpu data
                                  (i64->i32 (● laid first start))
                                  (padded-bytes (● laid second))))
                  (zip (● gltf buffers) buffers))
        (run-unpack gpu kernels
                    data
                    unpacks
                    vertices
                    indices
                    (● counts first)
                    (quotient (● counts second) 3))
        (destroy gpu (Buffer-Object data))
        (destroy gpu (Buffer-Object unpacks))
        (Pair vertices indices)))

    ;; A write's size is a multiple of 4.
    (define (padded-bytes (bytes Bytes)) (→ Bytes)
      (let ((extra (remainder (- 4 (remainder (array-length bytes) 4)) 4)))
        (if (= extra 0) bytes (array-append bytes (make-array extra (i32->u8 0))))))

    (define (make-unpacker (gpu G)) (→ Unpacker) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let* ((module
              (create-shader-module gpu (new Shader-Module-Descriptor (label "scene/unpack")
                                             (code (string-append (declarations unpack-shape)
                                                                  unpack-shader)))))
             (kernels (new Unpacker (vertices (compute-kernel gpu module "scene" "unpack_vertices"))
                           (triangles (compute-kernel gpu module "scene" "unpack_triangles")))))
        (destroy gpu (Module-Object module)) kernels))
    (define (release-unpacker (gpu G) (kernels Unpacker)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (destroy gpu (Compute-Pipeline-Object (● kernels vertices)))
      (destroy gpu (Compute-Pipeline-Object (● kernels triangles))))
    (define (run-unpack (gpu G) (kernels Unpacker) (data Gpu-Buffer)
                        (unpacks Gpu-Buffer)
                        (vertices Gpu-Buffer)
                        (indices Gpu-Buffer)
                        (vertex-count I64)
                        (triangle-count I64))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let* ((encoder (create-command-encoder gpu))
             (pass (begin-compute-pass gpu encoder))
             (read (list (Buffer-Entry 0 data 0 0) (Buffer-Entry 1 unpacks 0 0))))
        (unpack gpu pass
                (● kernels vertices)
                vertex-count
                (append read (list (Buffer-Entry 2 vertices 0 0))))
        (unpack gpu pass
                (● kernels triangles)
                triangle-count
                (append read (list (Buffer-Entry 3 indices 0 0))))
        (end-compute-pass gpu pass)
        (submit gpu (list (finish gpu encoder)))))

    (define (unpack (gpu G) (pass Gpu-Compute-Pass)
                    (kernel Gpu-Compute-Pipeline)
                    (count I64)
                    (entries (List Bind-Group-Entry)))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((group (kernel-group gpu kernel 0 "scene/unpack" entries)))
        (set-compute-pipeline gpu pass kernel)
        (set-compute-bind-group gpu pass 0 group)
        (dispatch-items gpu pass count 256)
        (destroy gpu (Bind-Group-Object group))))

    (define (storage-of (gpu G) (label String) (bytes Bytes))
      (→ Gpu-Buffer)
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((buffer (storage-buffer gpu label (array-length bytes) (list (Copy-Dst)))))
        (write-buffer gpu buffer 0 bytes)
        buffer))

    ;; ---- Texture maps ----
    ;; A real 2D texture per glTF image. The last entry is a white texel
    ;; bound to missing maps. The material controls which inputs it uses.
    (define (scene-maps (gpu G) (images (List Bytes)))
      (→ (Array Map-Image))
      (! IO Suspend)
      (∀ (G))
      (⊨ (Gpu G))
      (let* ((decoded (decode-maps gpu images (Nil))) (blit (make-compositor gpu (Rgba8-Unorm)))
             (maps (map (lambda (im) (upload-map gpu blit im)) decoded))
             (white (make-plane gpu
                                "material/white"
                                1
                                1
                                (Rgba8-Unorm)
                                (list (Texture-Binding) (Texture-Copy-Dst)))))
        (release-compositor gpu blit)
        (write-texture gpu (whole-texture (● white texture)) 4 1 1 (make-array 4 (i32->u8 255)))
        (list->array
         (append maps (list (new Map-Image (texture (● white texture)) (view (● white view))))))))
    (define (decode-maps (gpu G) (bytes (List Bytes)) (ready (List Image)))
      (→ (List Image)) (! IO Suspend)
      (∀ (G))
      (⊨ (Gpu G))
      (match bytes ((Nil) (reverse ready))
             ((Cons data more)
              (match (decode-image gpu data)
                ((Some im) (decode-maps gpu more (Cons im ready)))
                ((None)
                 (for-each (lambda (im) (destroy gpu (Texture-Object (● im texture)))) ready)
                 (unreadable "unsupported material image"))))))
    (define (upload-map (gpu G) (blit Compositor) (im Image))
      (→ Map-Image)
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let* ((w (● im width)) (h (● im height)) (mips (levels (max w h)))
             (texture (create-texture gpu (new Texture-Descriptor (label "material/image")
                                               (width w)
                                               (height h)
                                               (layers 1)
                                               (mips mips)
                                               (format (Rgba8-Unorm))
                                               (usage
                                                (list (Texture-Binding) (Render-Attachment))))))
             (encoder (create-command-encoder gpu)))
        (let loop ((level 0) (source (view-of gpu (● im texture) 1)))
          (if (= level mips) (destroy gpu (View-Object source))
              (let ((target (level-view gpu texture level)))
                (composite! gpu blit encoder source target)
                (destroy gpu (View-Object source))
                (loop (+ level 1) target))))
        (submit gpu (list (finish gpu encoder)))
        (destroy gpu (Texture-Object (● im texture)))
        (new Map-Image (texture texture) (view (view-of gpu texture mips)))))
    ;; Levels down to 1 by 1.
    (define (levels (size I32)) (→ I32) (if (<= size 1) 1 (+ 1 (levels (quotient size 2)))))

    (define (level-view (gpu G) (texture Gpu-Texture) (level I32))
      (→ Gpu-Texture-View) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (create-view gpu texture (new Texture-View-Descriptor (dimension (View-2d))
                                    (base-mip level) (mips 1) (base-layer 0) (layers 1))))
    ;; An image table of no images: its one map is the white texel.
    (define (blank-images (gpu G)) (→ Scene-Images) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (new Scene-Images (maps (scene-maps gpu (Nil))) (sampler (repeating-sampler gpu))))
    (define (repeating-sampler (gpu G)) (→ Gpu-Sampler) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-sampler gpu (new Sampler-Descriptor
                            (label "scene/repeat")
                            (mag-filter (Linear))
                            (min-filter (Linear))
                            (mipmap-filter (Linear))
                            (address (Repeat)))))

    ;; ---- The frame ----

    ;; A forward frame has four passes: directional shadow maps, opaque camera
    ;; depth, direct and environment lighting into HDR, and display conversion.

    (enum Shading (Metallic-Roughness) (Blinn-Phong) (deriving Serialize Deserialize))
    ;; A directional light that casts no shadow: toward it, and its
    ;; irradiance.
    (record Beam
      ((direction V3)
       (irradiance V3)))
    (record Lighting
      ((near-map Mat4x4f)
       (mid-map Mat4x4f)
       (far-map Mat4x4f)
       (sun Vec4f)
       (key Vec4f)
       (splits Vec4f)
       (counts Vec4f)) (deriving Pod))
    (record Depth-Pipelines
      ((solid Gpu-Render-Pipeline)
       (two-sided Gpu-Render-Pipeline)
       (mask Gpu-Render-Pipeline)))
    (record Pipelines
      ((depth Depth-Pipelines)
       (color Gpu-Render-Pipeline)
       (front Gpu-Render-Pipeline)
       (back Gpu-Render-Pipeline)
       (sky Gpu-Render-Pipeline)))
    (record Bound-Material
      ((group Gpu-Bind-Group)
       (uniform Gpu-Buffer)
       (alpha Alpha-Mode)
       (both Bool)))
    (record View
      ((buffer Gpu-Buffer)
       (group Gpu-Bind-Group)))
    ;; What a frame's instances read: their bones, every palette's material
    ;; frames, every skin's influences, and a record each. Each buffer grows
    ;; to the largest write so far; growing one rebinds the views.
    (record Placements
      ((bones Sized)
       (frames Sized)
       (influences Sized)
       (records Sized)))
    (record Sized
      ((buffer Gpu-Buffer)
       (capacity I64)))
    ;; A model drawn this frame: its geometry, its palette's bound materials,
    ;; its `count` instances' records from `first` on, and each instance's
    ;; root bone, from which a blended draw's distance is measured.
    (record Instanced
      ((model Model)
       (bound (Array Bound-Material))
       (first I32)
       (count I32)
       (roots (List Mat4x4f))))
    ;; The lighting group is made again only when what it binds changes: the
    ;; sky, the key light's cascades or the light grid.
    (record Lit
      ((key String)
       (group Gpu-Bind-Group)))
    (record Targets
      ((w I32)
       (h I32)
       (samples I32)
       (depth Plane)
       (multi (Option Plane))
       (post Post)
       (output Plane)))

    ;; ---- The device ----

    ;; What every renderer on a device shares and never changes: the shader
    ;; module, its layouts and pipelines, those for 4x MSAA made the first
    ;; time a frame asks for them, the shadow inspector, the BRDF table,
    ;; the image and material bound where a draw has none, and the texel of
    ;; cascades bound when a frame's key light casts no shadows.
    (record (Forward-Device G)
      ((gpu G)
       (module Gpu-Shader-Module)
       (layouts (List Gpu-Pipeline-Layout))
       (depth-1x Depth-Pipelines)
       (pipes-1x Pipelines)
       (pipes-4x (Option Pipelines))
       (inspector Gpu-Compute-Pipeline)
       (ibl-sampler Gpu-Sampler)
       (lut Plane)
       (blank Bound-Material)
       (blank-images Scene-Images)
       (unshadowed Cascades)))
    (define camera-shape (→ (Shape Camera-3D)) (shape))
    (define light-shape (→ (Shape Lighting)) (shape))
    (define (uniform (gpu G) (name String) (size I64)) (→ Gpu-Buffer) (! IO) (∀ (G)) (⊨ (Gpu G))
      (uniform-buffer gpu name (make-array size (i32->u8 0))))
    (define (group (gpu G)
                   (pipe Gpu-Render-Pipeline)
                   (index I32)
                   (label String)
                   (items (List Bind-Group-Entry)))
      (→ Gpu-Bind-Group) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-bind-group gpu (new Bind-Group-Descriptor (pipeline (Render-Pipeline pipe))
                                  (group index) (label label) (entries items))))
    (define (layouts (gpu G)) (→ (List Gpu-Pipeline-Layout)) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let* ((camera (list (Uniform-Binding) (Read-Storage) (Read-Storage) (Read-Storage)))
             (material (list (Uniform-Binding) (Filter-Sampler) (Float-Texture) (Float-Texture)
                             (Float-Texture) (Float-Texture) (Float-Texture)))
             (light
              (list (Uniform-Binding) (Depth-Array) (Cube-Texture) (Float-Texture) (Filter-Sampler)
                    (Uniform-Binding)
                    (Uniform-Binding)
                    (Unfilterable-Texture))))
        (map (lambda (groups) (create-layout gpu "forward/layout" groups))
             (list (list camera) (list camera material) (list camera material light)))))
    ;; A mesh's vertices, then each instance's record.
    (define (attributes) (→ (List Vertex-Buffer-Layout))
      (list (new Vertex-Buffer-Layout (stride 48) (step (Per-Vertex))
                 (attributes (map (lambda (i) (new Vertex-Attribute (format (Float32x4))
                                                   (location (i64->i32 i))
                                                   (offset (i64->i32 (* 16 i)))))
                                  (iota 3))))
            (new Vertex-Buffer-Layout
              (stride (i64->i32 (stride placing-shape)))
              (step (Per-Instance))
              (attributes
               (list (new Vertex-Attribute (format (Uint32x4)) (location 3) (offset 0)))))))
    ;; Depth pipelines depend only on vertex layout, coverage, culling, and
    ;; sample count. Camera and light views bind the same geometry and uniforms.
    (define (depth-pipelines (gpu G) (module Gpu-Shader-Module) (ls (List Gpu-Pipeline-Layout))
                             (samples I32)) (→ Depth-Pipelines) (! IO) (∀ (G)) (⊨ (Gpu G))
                             (let ((pipe (lambda ((label String) (mask Bool) (cull Cull-Mode))
                                           (→ Gpu-Render-Pipeline) (! IO)
                                           (create-raster-pipeline gpu
                                                                   (list-ref ls (if mask 1 0))
                                                                   samples
                                                                   (new Render-Pipeline-Descriptor
                                                                     (label label)
                                                                     (module module)
                                                                     (vertex-entry
                                                                      (if mask
                                                                          "cutout_vertex"
                                                                          "depth_vertex"))
                                                                     (buffers (attributes))
                                                                     (fragment (if mask
                                                                                   (Some
                                                                                    (new Fragment-State
                                                                                      (entry
                                                                                       "cutout_depth")
                                                                                      (targets
                                                                                       (Nil))))
                                                                                   (None)))
                                                                     (topology (Triangle-List))
                                                                     (cull cull)
                                                                     (depth (Some (new Depth-State
                                                                                    (format
                                                                                     (Depth32-Float))
                                                                                    (write #t)
                                                                                    (compare
                                                                                     (Compare-Less))))))))))
                               (new Depth-Pipelines (solid (pipe "depth/opaque" #f (Cull-Back)))
                                    (two-sided (pipe "depth/two-sided" #f (Cull-None)))
                                    (mask (pipe "depth/cutout" #t (Cull-None))))))
    (define (pipelines (gpu G) (module Gpu-Shader-Module) (ls (List Gpu-Pipeline-Layout))
                       (one Depth-Pipelines) (samples I32)) (→ Pipelines) (! IO) (∀ (G)) (⊨ (Gpu G))
                       (let ((pipe (lambda ((name String)
                                            (vertex String)
                                            (fragment String)
                                            (cull Cull-Mode)
                                            (blend Bool))
                                     (→ Gpu-Render-Pipeline) (! IO)
                                     (create-raster-pipeline gpu (list-ref ls 2) samples
                                                             (new Render-Pipeline-Descriptor
                                                               (label
                                                                (string-append "forward/" name))
                                                               (module module)
                                                               (vertex-entry vertex)
                                                               (buffers
                                                                (if (= vertex "background_vertex")
                                                                    (Nil)
                                                                    (attributes)))
                                                               (fragment (Some (new Fragment-State
                                                                                 (entry fragment)
                                                                                 (targets
                                                                                  (list
                                                                                   (Some
                                                                                    (new Color-Target
                                                                                      (format
                                                                                       (Rgba16-Float))
                                                                                      (blend
                                                                                       (if blend
                                                                                           (Some
                                                                                            over)
                                                                                           (None))))))))))
                                                               (topology (Triangle-List))
                                                               (cull cull)
                                                               (depth (Some (new Depth-State
                                                                              (format
                                                                               (Depth32-Float))
                                                                              (write #f)
                                                                              (compare (if blend
                                                                                           (Compare-Less-Equal)
                                                                                           (Compare-Equal)))))))))))
                         (new Pipelines
                           (depth (if (= samples 1) one (depth-pipelines gpu module ls samples)))
                           (color (pipe "opaque-color" "mesh_vertex" "shade" (Cull-None) #f))
                           (back (pipe "transparent-back" "mesh_vertex" "shade" (Cull-Front) #t))
                           (front (pipe "transparent-front" "mesh_vertex" "shade" (Cull-Back) #t))
                           (sky (pipe "sky" "background_vertex" "background" (Cull-None) #f)))))
    (define (make-forward-device (gpu G)) (→ (Forward-Device G)) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (let* ((module (create-shader-module gpu
                                           (new Shader-Module-Descriptor (label "forward/material")
                                                (code (string-append (declarations camera-shape)
                                                                     (declarations frame-shape)
                                                                     (declarations influence-shape)
                                                                     (declarations material-shape)
                                                                     (declarations light-shape)
                                                                     forward-shader
                                                                     water-shader)))))
             (ls (layouts gpu)) (one (depth-pipelines gpu module ls 1))
             (p (pipelines gpu module ls one 1))
             (blank (blank-images gpu)))
        (new Forward-Device
          (gpu gpu)
          (module module)
          (layouts ls)
          (depth-1x one)
          (pipes-1x p)
          (pipes-4x (None))
          (inspector (compute-kernel gpu module "shadow" "inspect_cascade"))
          (ibl-sampler (create-sampler gpu
                                       (new Sampler-Descriptor
                                         (label "ibl/clamp")
                                         (mag-filter (Linear))
                                         (min-filter (Linear))
                                         (mipmap-filter (Linear))
                                         (address (Clamp-To-Edge)))))
          (lut (make-brdf gpu))
          (blank (bind-material gpu blank (● p color) default-material 0))
          (blank-images blank)
          (unshadowed (make-cascades gpu 1)))))
    ;; The pipelines for `samples`, 1 or 4.
    (define (pipes-for! (d (Forward-Device G)) (samples I32))
      (→ Pipelines)
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (cond
       ((= samples 1) (● d pipes-1x))
       ((= samples 4)
        (match (● d pipes-4x)
          ((Some p) p)
          ((None) (let ((p (pipelines (● d gpu) (● d module) (● d layouts) (● d depth-1x) 4)))
                    (set! (● d pipes-4x) (Some p))
                    p))))
       (else (panic "raster samples must be 1 or 4"))))
    (define (release-depth (gpu G) (p Depth-Pipelines)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (for-each (lambda (pipe) (destroy gpu (Pipeline-Object pipe)))
                (list (● p solid) (● p two-sided) (● p mask))))
    (define (release-pipes (gpu G) (p Pipelines) (samples I32)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      ;; The 1x depth pipelines are the device's, whatever the sample count.
      (unless (= samples 1) (release-depth gpu (● p depth)))
      (for-each (lambda (pipe) (destroy gpu (Pipeline-Object pipe)))
                (list (● p color) (● p back) (● p front) (● p sky))))
    (define (release-forward-device (d (Forward-Device G))) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((gpu (● d gpu)))
        (release-pipes gpu (● d pipes-1x) 1)
        (match (● d pipes-4x) ((Some p) (release-pipes gpu p 4)) ((None) (unit)))
        (release-depth gpu (● d depth-1x))
        (release-materials gpu (list->array (list (● d blank))))
        (release-scene-images gpu (● d blank-images))
        (release-cascades gpu (● d unshadowed))
        (release-plane gpu (● d lut))
        (for-each (lambda (layout) (destroy gpu (Pipeline-Layout-Object layout))) (● d layouts))
        (for-each (lambda (obj) (destroy gpu obj))
                  (list (Compute-Pipeline-Object (● d inspector))
                        (Module-Object (● d module))
                        (Sampler-Object (● d ibl-sampler))))))

    ;; ---- A renderer's context ----

    ;; What one renderer draws with on the device's pipelines: its
    ;; placements, the views of its camera and of the key light's three
    ;; cascades, its targets, its frame's lighting and directional lights,
    ;; and the lighting group it last bound.
    (record (Forward G)
      ((device (Forward-Device G))
       (placements Placements)
       (camera View)
       (shadow-cameras (List View))
       (shading Shading)
       (inspect I32)
       (target Targets)
       (frame Gpu-Buffer)
       (sources Gpu-Buffer)
       (directions I64)
       (lit (Option Lit))))
    (define (make-view (gpu G) (pipe Gpu-Render-Pipeline) (placements Placements))
      (→ View) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((b (uniform gpu "forward/view" (stride camera-shape))))
        (new View (buffer b) (group (view-group gpu pipe b placements)))))
    (define (view-group (gpu G) (pipe Gpu-Render-Pipeline) (camera Gpu-Buffer) (p Placements))
      (→ Gpu-Bind-Group) (! IO) (∀ (G)) (⊨ (Gpu G))
      (group gpu pipe 0 "forward/view"
             (list (Buffer-Entry 0 camera 0 0)
                   (Buffer-Entry 1 (● p bones buffer) 0 0)
                   (Buffer-Entry 2 (● p frames buffer) 0 0)
                   (Buffer-Entry 3 (● p influences buffer) 0 0))))
    ;; A context of 1x1 targets, which its first frame sizes.
    (define (make-forward (d (Forward-Device G)) (curve Tone))
      (→ (Forward G))
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let* ((gpu (● d gpu)) (placements (make-placements gpu)) (solid (● d depth-1x solid)))
        (new Forward
          (device d)
          (placements placements)
          (camera (make-view gpu solid placements))
          (shadow-cameras (map (lambda (_) (make-view gpu solid placements)) (iota 3)))
          (shading (Metallic-Roughness)) (inspect -1)
          (target (targets gpu (make-post gpu (Rgba8-Unorm) 1 1 curve) 1 1 1))
          (frame (uniform gpu "forward/lights" (stride light-shape)))
          (sources (uniform gpu "forward/sources" 96))
          (directions 0)
          (lit (None)))))
    (define (release-forward (r (Forward G))) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((gpu (● r device gpu)))
        (release-placements gpu (● r placements))
        (release-targets gpu (● r target))
        (release-post gpu (● r target post))
        (for-each (lambda (v) (destroy gpu (Buffer-Object (● v buffer)))
                          (destroy gpu (Bind-Group-Object (● v group))))
                  (Cons (● r camera) (● r shadow-cameras)))
        (match (● r lit)
          ((Some kept) (destroy gpu (Bind-Group-Object (● kept group))))
          ((None) (unit)))
        (for-each (lambda (b) (destroy gpu (Buffer-Object b)))
                  (list (● r frame) (● r sources)))))

    ;; ---- Placements ----

    (define (sized (gpu G) (label String) (size I64) (usage Buffer-Usage))
      (→ Sized) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((capacity (max 64 size)))
        (new Sized
          (buffer (create-buffer gpu (new Buffer-Descriptor (label label)
                                          (size (i64->i32 capacity))
                                          (usage (list usage (Copy-Dst))))))
          (capacity capacity))))
    (define (make-placements (gpu G)) (→ Placements) (! IO) (∀ (G)) (⊨ (Gpu G))
      (new Placements
        (bones (sized gpu "forward/bones" 64 (Storage)))
        (frames (sized gpu "forward/frames" 64 (Storage)))
        (influences (sized gpu "forward/influences" 64 (Storage)))
        (records (sized gpu "forward/records" 64 (Vertex)))))
    (define (release-placements (gpu G) (p Placements)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (for-each (lambda (b) (destroy gpu (Buffer-Object (● b buffer))))
                (list (● p bones) (● p frames) (● p influences) (● p records))))
    ;; `bytes` written to `current`, or to a new buffer twice their size when
    ;; they do not fit, which is answered.
    (define (fitted (gpu G) (current Sized) (label String) (usage Buffer-Usage) (bytes Bytes))
      (→ (Option Sized)) (! IO) (∀ (G)) (⊨ (Gpu G))
      (if (<= (array-length bytes) (● current capacity))
          (begin (write-buffer gpu (● current buffer) 0 bytes) (None))
          (let ((b (sized gpu label (* 2 (array-length bytes)) usage)))
            (destroy gpu (Buffer-Object (● current buffer)))
            (write-buffer gpu (● b buffer) 0 bytes)
            (Some b))))
    ;; A buffer grown rebinds the four views; the records are a vertex buffer
    ;; and bound per pass.
    (define (rebind-views! (r (Forward G))) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((gpu (● r device gpu)))
        (for-each (lambda (v)
                    (destroy gpu (Bind-Group-Object (● v group)))
                    (set! (● v group)
                          (view-group gpu
                                      (● r device depth-1x solid)
                                      (● v buffer)
                                      (● r placements))))
                  (Cons (● r camera) (● r shadow-cameras)))))
    (define (write-bones! (r (Forward G)) (bytes Bytes)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (match (fitted (● r device gpu) (● r placements bones) "forward/bones" (Storage) bytes)
        ((Some b) (set! (● r placements bones) b) (rebind-views! r))
        ((None) (unit))))
    (define (write-frames! (r (Forward G)) (bytes Bytes)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (match (fitted (● r device gpu) (● r placements frames) "forward/frames" (Storage) bytes)
        ((Some b) (set! (● r placements frames) b) (rebind-views! r))
        ((None) (unit))))
    (define (write-influences! (r (Forward G)) (bytes Bytes)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (match (fitted (● r device gpu)
                     (● r placements influences)
                     "forward/influences"
                     (Storage)
                     bytes)
        ((Some b) (set! (● r placements influences) b) (rebind-views! r))
        ((None) (unit))))
    (define (write-records! (r (Forward G)) (bytes Bytes)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (match (fitted (● r device gpu) (● r placements records) "forward/records" (Vertex) bytes)
        ((Some b) (set! (● r placements records) b))
        ((None) (unit))))

    ;; ---- Materials ----

    (define (map-entry (images Scene-Images) (slot I32) (index I64)) (→ Bind-Group-Entry)
      (let ((i (if (< index 0) (- (array-length (● images maps)) 1) index)))
        (Texture-Entry slot (● (array-ref (● images maps) i) view))))
    (define (bind-material (gpu G) (images Scene-Images) (pipe Gpu-Render-Pipeline) (m Material)
                           (base I64))
      (→ Bound-Material) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let* ((b (uniform-buffer gpu
                                "forward/material"
                                (pod-bytes material-shape (surface-material m base))))
             (bg (group gpu
                        pipe
                        1
                        "forward/material"
                        (list (Buffer-Entry 0 b 0 0) (Sampler-Entry 1 (● images sampler))
                              (map-entry images 2 (● m base-texture))
                              (map-entry images 3 (● m metal-rough-texture))
                              (map-entry images 4 (● m normal-texture))
                              (map-entry images 5 (● m emissive-texture))
                              (map-entry images 6 (● m occlusion-texture))))))
        (new Bound-Material (group bg) (uniform b) (alpha (● m alpha)) (both (● m double-sided)))))
    ;; A palette's materials, each a bind group, its frames beginning at
    ;; `bases`, one a material, in the renderer's frame table.
    (define (bind-palette (d (Forward-Device G)) (palette Palette) (bases (List I64)))
      (→ (Array Bound-Material)) (! IO) (∀ (G)) (⊨ (Gpu G))
      (list->array (map (lambda (pair)
                          (bind-material (● d gpu)
                                         (● palette images)
                                         (● d pipes-1x color)
                                         (● pair first)
                                         (● pair second)))
                        (zip (● palette materials) bases))))
    ;; The same materials after the frame table moved: their uniforms
    ;; rewritten with where their frames now begin.
    (define (rebase-palette! (gpu G)
                             (bound (Array Bound-Material))
                             (palette Palette)
                             (bases (List I64)))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (for-each (lambda (pair)
                  (write-buffer gpu (● (array-ref bound (● pair first)) uniform) 0
                                (pod-bytes material-shape
                                           (surface-material (● pair second first)
                                                             (● pair second second)))))
                (map-indexed (lambda (i pair) (Pair i pair))
                             (zip (● palette materials) bases))))
    (define (release-materials (gpu G) (mats (Array Bound-Material)))
      (→ Unit)
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (for-each (lambda (m) (destroy gpu (Bind-Group-Object (● m group)))
                        (destroy gpu (Buffer-Object (● m uniform)))) (array->list mats)))

    ;; ---- Targets ----

    (define (multi-plane (gpu G) (name String) (fmt Texture-Format) (samples I32) (w I32) (h I32))
      (→ Plane) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((t (create-multisample-texture gpu
                                           samples
                                           (new Texture-Descriptor (label name) (width w)
                                                (height h) (mips 1) (layers 1) (format fmt)
                                                (usage (if (= samples 1)
                                                           (list (Render-Attachment)
                                                                 (Texture-Copy-Src))
                                                           (list (Render-Attachment))))))))
        (new Plane (texture t) (view (view-of gpu t 1)))))
    (define (targets (gpu G) (post Post) (w I32) (h I32) (samples I32))
      (→ Targets) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (new Targets (w w) (h h) (samples samples) (post post)
           (output (display-plane gpu w h))
           (depth (multi-plane gpu "forward/depth" (Depth32-Float) samples w h))
           (multi (if (= samples 1)
                      (None)
                      (Some (multi-plane gpu "forward/msaa" (Rgba16-Float) samples w h))))))
    (define (release-targets (gpu G) (t Targets)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (release-plane gpu (● t output))
      (release-plane gpu (● t depth))
      (match (● t multi) ((Some p) (release-plane gpu p)) ((None) (unit))))
    (define (resize-forward! (r (Forward G)) (w I32) (h I32) (samples I32))
      (→ (Forward G)) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((t (● r target)) (gpu (● r device gpu)))
        (unless (and (= w (● t w)) (= h (● t h)) (= samples (● t samples)))
          (unless (or (= samples 1) (= samples 4)) (panic "raster samples must be 1 or 4"))
          (release-targets gpu t)
          (set! (● r target) (targets gpu (resize-post gpu (● t post) w h) w h samples)))
        r))
    ;; The same targets under another tone curve.
    (define (retone-forward! (r (Forward G)) (curve Tone)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((t (● r target)) (gpu (● r device gpu)))
        (release-post gpu (● t post))
        (set! (● t post) (make-post gpu (Rgba8-Unorm) (● t w) (● t h) curve))))

    ;; ---- Lights ----

    ;; A key light's three cascades, `side` texels square, and views of them
    ;; together and of each. The light that casts shadows owns them.
    (record Cascades
      ((side I32)
       (texture Gpu-Texture)
       (view Gpu-Texture-View)
       (layers (List Gpu-Texture-View))))
    (define (cascade-side (c Cascades)) (→ I32) (● c side))
    (define (make-cascades (gpu G) (side I32)) (→ Cascades) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((t (create-texture gpu
                               (new Texture-Descriptor
                                 (label (if (= side 1) "forward/unshadowed" "shadow/cascades"))
                                 (width side)
                                 (height side)
                                 (layers 3)
                                 (mips 1)
                                 (format (Depth32-Float))
                                 (usage (list (Texture-Binding)
                                              (Render-Attachment)
                                              (Texture-Copy-Src)))))))
        (new Cascades
          (side side)
          (texture t)
          (view (array-view gpu t))
          (layers (map (lambda (i) (layer-view gpu t (i64->i32 i))) (iota 3))))))
    (define (release-cascades (gpu G) (c Cascades)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (for-each (lambda (v) (destroy gpu (View-Object v))) (Cons (● c view) (● c layers)))
      (destroy gpu (Texture-Object (● c texture))))

    ;; The frame's key light: the direction toward it, its irradiance, the
    ;; cosine of its disc's radius in the sky, and the cascades of its
    ;; shadows, when it casts them.
    (record Key-Light
      ((direction V3)
       (color V3)
       (disc F64)
       (cascades (Option Cascades))))
    (define (f4 (p V3) (w F64)) (→ Vec4f)
      (new Vec4f
        (x (f64->f32 (● p x)))
        (y (f64->f32 (● p y)))
        (z (f64->f32 (● p z)))
        (w (f64->f32 w))))
    ;; The frame's other directional lights, which cast no shadows.
    (define (set-directional-lights! (r (Forward G)) (directions (List Beam)))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (when (> (length directions) 3) (panic "too many directional lights"))
      (unless (null? directions)
        (write-buffer (● r device gpu) (● r sources) 0
                      (pack (ann (shape) (Shape Vec4f))
                            (concatenate
                             (map
                              (lambda (l) (list (f4 (● l direction) 0.0) (f4 (● l irradiance) 0.0)))
                              directions)))))
      (set! (● r directions) (length directions)))
    (define (as-v3 (p Vec4f)) (→ V3) (v3 (f32->f64 (● p x)) (f32->f64 (● p y)) (f32->f64 (● p z))))
    (define (gpu-point (p V3)) (→ Vec3f)
      (new Vec3f (x (f64->f32 (● p x))) (y (f64->f32 (● p y))) (z (f64->f32 (● p z)))))
    ;; A cascade's camera, snapped to its texels so its shadows hold still as
    ;; the camera moves.
    (define (shadow-camera (cam Camera-3D) (sun V3) (side I32) (distance F64) (radius F64))
      (→ Camera-3D)
      (let* ((center (v+ (as-v3 (● cam eye)) (scaled (as-v3 (● cam forward)) distance)))
             (right (unit-vector
                     (cross (if (> (abs (● sun y)) 0.999) (v3 0.0 0.0 -1.0) (v3 0.0 1.0 0.0)) sun)))
             (up (cross sun right)) (texel (/ (* 2.0 radius) (i32->f64 side)))
             (snap (lambda ((axis V3)) (→ V3) (let ((x (dot center axis)))
                                                (scaled axis (- (* texel (round (/ x texel))) x)))))
             (target (v+ center (v+ (snap right) (snap up)))))
        (camera-3d (gpu-point (v+ target (scaled sun (max 80.0 (* radius 2.0))))) (gpu-point target)
                   (Parallel (* radius 2.0)) 1.0)))
    (define (cascade-views (cam Camera-3D) (sun V3) (side I32)) (→ (List Camera-3D))
      (map (lambda (split) (shadow-camera cam sun side (● split first) (● split second)))
           (list (Pair 7.0 19.0) (Pair 28.0 58.0)
                 (Pair 91.0 178.0))))
    ;; What a frame's lighting group binds besides the renderer's own: the
    ;; sky, the key light's cascades and the light grid.
    (define (lighting-group (r (Forward G)) (sky Sky) (cascades Cascades) (grid Plane))
      (→ Gpu-Bind-Group) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((d (● r device)))
        (group (● d gpu) (● d pipes-1x color) 2 "forward/lighting"
               (list (Buffer-Entry 0 (● r frame) 0 0) (Texture-Entry 1 (● cascades view))
                     (Texture-Entry 2 (● sky cube view))
                     (Texture-Entry 3 (● d lut view))
                     (Sampler-Entry 4 (● d ibl-sampler))
                     (Buffer-Entry 5 (● sky diffuse) 0 0)
                     (Buffer-Entry 6 (● r sources) 0 0)
                     (Texture-Entry 7 (● grid view))))))
    ;; The frame's lighting group: the one kept, when it binds the same
    ;; textures, or one made for these.
    (define (lit! (r (Forward G)) (sky Sky) (cascades Cascades) (grid Plane))
      (→ Gpu-Bind-Group) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((key (string-join (map (lambda (t) (repr (gpu-handle-id t)))
                                   (list (● sky cube texture)
                                         (● grid texture)
                                         (● cascades texture)))
                              " ")))
        (match (● r lit)
          ((Some kept)
           (if (= (● kept key) key) (● kept group) (relit! r key sky cascades grid)))
          ((None) (relit! r key sky cascades grid)))))
    (define (relit! (r (Forward G)) (key String) (sky Sky) (cascades Cascades) (grid Plane))
      (→ Gpu-Bind-Group) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((g (lighting-group r sky cascades grid)))
        (match (● r lit)
          ((Some old) (destroy (● r device gpu) (Bind-Group-Object (● old group))))
          ((None) (unit)))
        (set! (● r lit) (Some (new Lit (key key) (group g))))
        g))

    ;; ---- Drawing ----

    (define (bind-model (gpu G) (pass Gpu-Render-Pass) (r (Forward G)) (d Instanced))
      (→ Unit) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (set-vertex-buffer gpu pass 0 (● d model vertices) 0)
      (set-vertex-buffer gpu pass 1 (● r placements records buffer) 0)
      (set-index-buffer gpu pass (● d model indices) (Uint32-Index) 0))
    (define (material-of (d Instanced) (range Draw-Range)) (→ Bound-Material)
      (array-ref (● d bound) (● range material)))
    (define (opaque? (m Bound-Material)) (→ Bool) (not (blended-material? (● m alpha))))
    ;; Every model's opaque and masked primitives, each one draw of all the
    ;; model's instances, after `material!` binds its material.
    (define (draw-opaque (gpu G)
                         (pass Gpu-Render-Pass)
                         (r (Forward G))
                         (draws (List Instanced))
                         (material! (Fn Bound-Material → Unit ! IO)))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (for-each (lambda (d)
                  (when (> (● d count) 0)
                    (bind-model gpu pass r d)
                    (for-each (lambda (range)
                                (let ((m (material-of d range)))
                                  (when (opaque? m)
                                    (material! m)
                                    (draw-indexed gpu
                                                  pass
                                                  (● range count)
                                                  (● d count)
                                                  (● range first)
                                                  0 (● d first)))))
                              (● d model draws))))
                draws))
    ;; A blended primitive of one instance, and how far its center, under the
    ;; instance's root, is from the eye.
    (record Blended
      ((draw Instanced)
       (range Draw-Range)
       (instance I32)
       (distance F32)))
    (define (rooted (m Mat4x4f) (c Vec3f)) (→ Vec3f)
      (new Vec3f
        (x (+ (+ (* (● m x x) (● c x)) (* (● m y x) (● c y))) (+ (* (● m z x) (● c z)) (● m w x))))
        (y (+ (+ (* (● m x y) (● c x)) (* (● m y y) (● c y))) (+ (* (● m z y) (● c z)) (● m w y))))
        (z
         (+ (+ (* (● m x z) (● c x)) (* (● m y z) (● c y))) (+ (* (● m z z) (● c z)) (● m w z))))))
    (define (from-eye (p Vec3f) (eye Vec4f)) (→ F32)
      (let ((x (- (● p x) (● eye x))) (y (- (● p y) (● eye y))) (z (- (● p z) (● eye z))))
        (+ (* x x) (+ (* y y) (* z z)))))
    ;; Every blended primitive of every instance, farthest first.
    (define (back-to-front (draws (List Instanced)) (eye Vec4f)) (→ (List Blended))
      (list-sort
       (lambda (a b) (> (● a distance) (● b distance)))
       (concatenate
        (map (lambda (d)
               (concatenate
                (map (lambda (range)
                       (if (opaque? (material-of d range))
                           (Nil)
                           (map-indexed (lambda (i root)
                                          (new Blended
                                            (draw d)
                                            (range range)
                                            (instance (i64->i32 i))
                                            (distance
                                             (from-eye (rooted root (● range center)) eye))))
                                        (● d roots))))
                     (● d model draws))))
             draws))))
    (define (depth-material! (gpu G)
                             (pass Gpu-Render-Pass)
                             (p Depth-Pipelines)
                             (m Bound-Material))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (match (● m alpha)
        ((Masked-Material)
         (set-pipeline gpu pass (● p mask))
         (set-bind-group gpu pass 1 (● m group)))
        ((Opaque-Material) (set-pipeline gpu pass (if (● m both) (● p two-sided) (● p solid))))
        ((Blended-Material) (panic "blended mesh in opaque depth list"))))
    (define (draw-depth (gpu G)
                        (r (Forward G))
                        (encoder Gpu-Command-Encoder)
                        (target Gpu-Texture-View)
                        (view View)
                        (p Depth-Pipelines)
                        (draws (List Instanced)))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((pass (begin-render-pass gpu encoder (new Render-Pass-Descriptor (colors (Nil))
                                                      (depth (Some (new Depth-Attachment
                                                                     (view target)
                                                                     (load (Clear-Depth 1.0))
                                                                     (store #t))))))))
        (set-bind-group gpu pass 0 (● view group))
        (draw-opaque gpu pass r draws (lambda (m) (depth-material! gpu pass p m)))
        (end-pass gpu pass)))
    (define (draw-color (gpu G)
                        (r (Forward G))
                        (encoder Gpu-Command-Encoder)
                        (cam Camera-3D)
                        (draws (List Instanced))
                        (lighting Gpu-Bind-Group))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let* ((t (● r target)) (hdr (● t post targets light-view))
             (p (pipes-for! (● r device) (● t samples)))
             (pass (begin-forward-pass gpu encoder hdr (● t multi)
                                       (new Color (red 0.0) (green 0.0) (blue 0.0) (alpha 1.0))
                                       (Some (new Depth-Attachment
                                               (view (● t depth view))
                                               (load (Read-Only-Depth))
                                               (store #t))))))
        (set-bind-group gpu pass 0 (● r camera group))
        (set-bind-group gpu pass 2 lighting)
        (set-pipeline gpu pass (● p sky))
        (set-bind-group gpu pass 1 (● r device blank group))
        (draw gpu pass 3 1 0 0)
        (set-pipeline gpu pass (● p color))
        (draw-opaque gpu pass r draws (lambda (m) (set-bind-group gpu pass 1 (● m group))))
        (for-each (lambda (b)
                    (let ((d (● b draw))
                          (m (material-of (● b draw) (● b range)))
                          (range (● b range)))
                      (bind-model gpu pass r d)
                      (set-bind-group gpu pass 1 (● m group))
                      (when (● m both)
                        (set-pipeline gpu pass (● p back))
                        (draw-indexed gpu pass (● range count) 1 (● range first) 0
                                      (+ (● d first) (● b instance))))
                      (set-pipeline gpu pass (● p front))
                      (draw-indexed gpu pass (● range count) 1 (● range first) 0
                                    (+ (● d first) (● b instance)))))
                  (back-to-front draws (● cam eye)))
        (end-pass gpu pass)))
    ;; A diagnostic copies the chosen cascade into the same owned output.
    (define (draw-inspector (gpu G)
                            (encoder Gpu-Command-Encoder)
                            (r (Forward G))
                            (cascades Cascades))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let* ((t (● r target)) (p (● r device inspector))
             (g (kernel-group gpu p 0 "shadow/inspect"
                              (list (Texture-Entry 4 (● cascades view))
                                    (Texture-Entry 5 (● t output view))
                                    (Buffer-Entry 6 (● r frame) 0 0))))
             (pass (begin-compute-pass gpu encoder)))
        (set-compute-pipeline gpu pass p) (set-compute-bind-group gpu pass 0 g)
        (dispatch-texels gpu pass (● t w) (● t h)) (end-compute-pass gpu pass)
        (destroy gpu (Bind-Group-Object g))))
    ;; The cascades of the key light's shadows, the frame's opaque draws
    ;; seen from each, when it casts them.
    (define (draw-cascades (gpu G)
                           (encoder Gpu-Command-Encoder)
                           (r (Forward G))
                           (cams (List Camera-3D))
                           (cascades Cascades) (draws (List Instanced)))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (for-each (lambda (i)
                  (let ((v (list-ref (● r shadow-cameras) i)))
                    (write-buffer gpu (● v buffer) 0 (pod-bytes camera-shape (list-ref cams i)))
                    (draw-depth gpu
                                r
                                encoder
                                (list-ref (● cascades layers) i)
                                v
                                (● r device depth-1x)
                                draws)))
                (iota 3)))
    ;; A frame: the key light's shadow cascades and the camera's depth of
    ;; the frame's opaque draws, then its colors under the sky and the light
    ;; grid, whose local lights shade it when `local` holds.
    (define (draw-forward (encoder Gpu-Command-Encoder)
                          (r (Forward G))
                          (draws (List Instanced))
                          (sky Sky)
                          (key Key-Light)
                          (grid Plane)
                          (local Bool)
                          (cam Camera-3D)
                          (exposure F32))
      (→ Plane) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let* ((gpu (● r device gpu))
             (cascades (match (● key cascades) ((Some c) c) ((None) (● r device unshadowed))))
             (cams (cascade-views cam (● key direction) (● cascades side)))
             (matrix (lambda ((i I64)) (→ Mat4x4f) (● (list-ref cams i) view-projection)))
             (shadows (match (● key cascades) ((Some _) #t) ((None) #f)))
             (frame (new Lighting
                      (near-map (matrix 0))
                      (mid-map (matrix 1))
                      (far-map (matrix 2))
                      (sun (f4 (● key direction) (● key disc)))
                      (key (f4 (● key color) (f32->f64 exposure)))
                      (splits (new Vec4f (x 14.0) (y 46.0) (z 140.0) (w (if shadows 1.0 0.0))))
                      (counts (new Vec4f
                                (x (i64->f32 (● r directions)))
                                (y (if local 1.0 0.0))
                                (z (match (● r shading) ((Blinn-Phong) 1.0) (_ 0.0)))
                                (w (i32->f32 (● r inspect))))))))
        (when (and (>= (● r inspect) 0) (not shadows))
          (panic "a frame inspects a cascade its key light lacks"))
        (write-buffer gpu (● r frame) 0 (pod-bytes light-shape frame))
        (write-buffer gpu (● r camera buffer) 0 (pod-bytes camera-shape cam))
        (when shadows (draw-cascades gpu encoder r cams cascades draws))
        (if (>= (● r inspect) 0)
            (draw-inspector gpu encoder r cascades)
            (begin
              (draw-depth gpu r encoder (● r target depth view) (● r camera)
                          (● (pipes-for! (● r device) (● r target samples)) depth) draws)
              (draw-color gpu r encoder cam draws (lit! r sky cascades grid))
              (draw-post gpu encoder (● r target output view) (● r target post))))
        (● r target output)))

    ;; ---- Reading a frame back ----

    ;; Read the display image or the scene-linear HDR attachment of a forward frame.

    (define (read-rgba (gpu G) (target Plane) (width I32) (height I32))
      (→ Bytes) (! IO Suspend)
      (∀ (G))
      (⊨ (Gpu G))
      (read-plane gpu target width height 4))

    ;; Native texture bytes in top-to-bottom rows, without WebGPU pitch padding.
    (define (read-plane (gpu G) (target Plane) (width I32) (height I32) (texel-size I64))
      (→ Bytes) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (read-region gpu (whole-texture (● target texture)) width height texel-size))
    (define (read-region (gpu G) (source Texture-Copy) (width I32) (height I32) (texel-size I64))
      (→ Bytes) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (let* ((row (* texel-size (i32->i64 width))) (h (i32->i64 height))
             (pitch (* 256 (quotient (+ row 255) 256))) (size (i64->i32 (* pitch h)))
             (buffer
              (create-buffer gpu (new Buffer-Descriptor (label "still/readback") (size size)
                                      (usage (list (Copy-Dst) (Map-Read))))))
             (encoder (create-command-encoder gpu)))
        (copy-texture-to-buffer gpu
                                encoder
                                source
                                buffer
                                0
                                (i64->i32 pitch)
                                width
                                height)
        (submit gpu (list (finish gpu encoder)))
        (let* ((padded (read-buffer gpu buffer 0 size))
               (pixels (make-array (* row h) (i32->u8 0))))
          (destroy gpu (Buffer-Object buffer))
          (for-each (lambda (y) (array-copy! pixels (* y row) padded (* y pitch) row)) (iota h))
          pixels)))

    ;; The on-disk comparison format is little-endian RGBA32F, in linear light.
    (define (read-linear (gpu G) (r (Forward G))) (→ Bytes) (! IO Suspend) (∀ (G)) (⊨ (Gpu G))
      (let* ((t (● r target)) (light (● t post targets))
             (p (new Plane (texture (● light light)) (view (● light light-view))))
             (half (read-plane gpu p (● t w) (● t h) 8))
             (bytes (make-array (* 2 (array-length half)) (i32->u8 0))))
        (let loop ((at 0))
          (when (< at (array-length half))
            (pod-write (f64->f32 (half-value (u16 half at))) bytes (* 2 at))
            (loop (+ at 2))))
        bytes))

    ;; ---- Scenery ----

    ;; Extend an imported model with unit shapes, such as a car's lamp lenses.
    ;; Each shape's vertex and index data is added once. Each piece adds a
    ;; placement and a matte material, retaining the imported texture indices.

    ;; A shape placed, scaled and turned by its yaw, its 0xRRGGBB color,
    ;; and how much it glows.
    (record Piece
      ((mesh Mesh)
       (position Vec3f)
       (scale Vec3f)
       (yaw F32)
       (color I32)
       (glow F32)))
    (define (piece (mesh Mesh) (position Vec3f) (scale Vec3f) (color I32) (glow F32)) (→ Piece)
      (new Piece (mesh mesh) (position position) (scale scale) (yaw 0.0) (color color) (glow glow)))
    ;; A 0xRRGGBB color.
    (define (rgb (red I32) (green I32) (blue I32)) (→ I32)
      (+ (* red 65536) (+ (* green 256) blue)))

    (record Shapes
      ((end I64)
       (buffers (List Buffer))
       (primitives (List Primitive))))

    (define (mesh-data (kit Shapes) (mesh Mesh)) (→ Shapes)
      (let* ((start (● kit end)) (d (shape-data mesh start 0)) (bytes (● d bytes)))
        (new Shapes (end (+ start (array-length bytes)))
             (buffers (Cons (new Buffer
                              (source (Data-Source bytes))
                              (start start)
                              (length (array-length bytes)))
                            (● kit buffers)))
             (primitives (Cons (● d primitive) (● kit primitives))))))

    (define (linear (byte I32)) (→ F64)
      (let ((s (/ (i32->f64 byte) 255.0)))
        (if (<= s 0.04045) (/ s 12.92) (expt (/ (+ s 0.055) 1.055) 2.4))))

    (define (paint (part Piece)) (→ Material)
      (let* ((c (● part color))
             (color (map (lambda (k) (linear (remainder (quotient c k) 256))) (list 65536 256 1))))
        (new Material
          (occlusion-texture -1)
          (occlusion-strength 1.0)
          (base-color (append color (list 1.0)))
          (metallic 0.0)
          (roughness 0.78)
          (base-texture -1) (metal-rough-texture -1) (normal-texture -1) (normal-scale 1.0)
          (emissive (map (lambda (v) (* v (f32->f64 (● part glow)))) color))
          (emissive-texture -1)
          (alpha (Opaque-Material))
          (alpha-cutoff 0.5)
          (double-sided #t)
          (water #f) (subsurface 0.0) (diffuse-transmission 0.0) (fiber-anisotropy 0.0))))

    (define (piece-pose (part Piece)) (→ Object-Pose)
      (let ((p (● part position)) (s (● part scale)) (angle (f32->f64 (● part yaw))))
        (new Object-Pose
          (place (new Vec4f (x (● p x)) (y (● p y)) (z (● p z)) (w (f64->f32 (cos angle)))))
          (size (new Vec4f (x (● s x)) (y (● s y)) (z (● s z)) (w (f64->f32 (sin angle))))))))

    (define (piece-matrix (part Piece)) (→ (List F64))
      (let* ((pose (piece-pose part)) (s (● pose size)) (p (● pose place))
             (c (● p w)) (a (● s w)))
        (map f32->f64 (list (* c (● s x)) 0.0 (negate (* a (● s x))) 0.0
                            0.0 (● s y) 0.0 0.0
                            (* a (● s z)) 0.0 (* c (● s z)) 0.0
                            (● p x) (● p y) (● p z) 1.0))))

    (define (with-shapes (source Gltf) (parts (List Piece))) (→ Gltf)
      (let* ((kit (fold-left mesh-data
                             (new Shapes (end (● source size)) (buffers (Nil)) (primitives (Nil)))
                             all-meshes))
             (shapes (list->array (reverse (● kit primitives))))
             (materials (scene-materials source))
             (first (length materials))
             (placed (map-indexed (lambda (i p)
                                    (new Placed (node -1) (matrix (piece-matrix p))
                                         (primitive (Primitive-material-set
                                                     (array-ref shapes (mesh-index (● p mesh)))
                                                     (+ first i)))))
                                  parts)))
        (new Gltf (buffers (append (● source buffers) (reverse (● kit buffers)))) (size (● kit end))
             (images (● source images)) (materials (append materials (map paint parts)))
             (placed (append (● source placed) placed)))))

    ))
