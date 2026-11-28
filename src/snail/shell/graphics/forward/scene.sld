;; The native vertex and index buffers, texture maps and draw ranges of a glTF scene.
(define-library (snail shell graphics forward scene)
  (export Unpacker
          make-unpacker
          release-unpacker
          Model Palette MapImage DrawRange SurfaceMaterial material-shape surface-material
          make-palette release-palette palette-of
          upload-model release-model
          model-buffers model-files model-buffer-files release-scene-images
          read-model-file
          checked-materials
          model-images
          drawable
          vertex-stride
          SkinLayout
          pack-skin
          influence-shape
          load-scene-images
          blank-images
          SceneImages
          ObjectPose pose-matrix
          MaterialFrame frame-shape default-frame
          Placing placing-shape identity-bone)
  (import
   (snail core base)
   (snail shell gpu)
   (snail shell graphics pod)
   (snail shell graphics gltf)
   (snail shell graphics kernel)
   (only (snail shell graphics animation) Influence SkinBinding shift-influence v4 matrix-from)
   (only (snail shell graphics raster) make-plane)
   (snail shell graphics compositor)
   (snail shell graphics forward convex)
   (snail shell graphics forward shaders))
  (begin
    (record DrawRange
      ((first I32)
       (count I32)
       (material I64)
       (center Vec3f)))
    (record MapImage
      ((texture GpuTexture)
       (view GpuTextureView)))
    (record SceneImages
      ((maps (Array MapImage))
       (sampler GpuSampler)))
    (record Unpacker
      ((vertices GpuComputePipeline)
       (triangles GpuComputePipeline)))
    ;; A model's materials, the images they read, and each material's frames,
    ;; the looks its instances choose among. Models made from one asset share
    ;; one, as a city's street sectors share the city's.
    (record Palette
      ((materials (List Material))
       (images SceneImages)
       (owns-images Bool)
       (frames (List (List MaterialFrame)))))
    ;; A mesh's geometry in its own space: its vertices, indices and draws,
    ;; one a primitive, the palette its draws' materials index, its skin, and
    ;; its bounds.
    (record Model
      ((vertices GpuBuffer)
       (indices GpuBuffer)
       (vertex-count I64)
       (palette Palette)
       (draws (List DrawRange))
       (skin (Option SkinLayout))
       (low (List F64))
       (high (List F64))))
    (define vertex-stride (→ I64) 48)
    (define (draw-ranges (gltf Gltf) (default-material I64)) (→ (List DrawRange))
      (let loop ((items (● gltf placed)) (first 0) (draws (ann (Nil) (List DrawRange))))
        (match items
          ((Nil) (reverse draws))
          ((Cons p more)
           (let* ((prim (● p primitive)) (n (index-count prim)) (c (placed-center p)))
             (loop more (+ first n)
                   (Cons (new DrawRange (first (i64->i32 first)) (count (i64->i32 n))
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
    (record MaterialFrame
      ((tint Vec4f)
       (region Vec4f)
       (light Vec4f))
      (deriving Pod Serialize Deserialize))

    (define frame-shape (→ (Shape MaterialFrame)) (shape))

    (define default-frame
      (→ MaterialFrame)
      (new MaterialFrame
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

    (record SurfaceMaterial
      ((base-color Vec4f)
       (emissive Vec4f)
       (factors Vec4f)
       (textures Vec4i)
       (flags Vec4i)
       (optics Vec4f)
       (frames Vec4i))
      (deriving Pod))

    (define material-shape (→ (Shape SurfaceMaterial)) (shape))

    (define (read-model-file (read (Fn (List String) → (List Bytes))) (path String)) (→ Gltf)
      (read-gltf (list-ref (read (list path)) 0) (directory-of path)))
    (define (scene-files (read (Fn (List String) → (List Bytes))) (paths (List String)))
      (→ (List (Pair String Bytes)))
      (zip paths (read paths)))
    (define (model-files (g Gltf) (read (Fn (List String) → (List Bytes))))
      (→ (List (Pair String Bytes)))
      (scene-files read (file-paths g)))
    (define (model-buffer-files (g Gltf) (read (Fn (List String) → (List Bytes))))
      (→ (List (Pair String Bytes)))
      (scene-files read (source-paths (map (lambda (b) (● b source)) (● g buffers)))))
    (define (model-buffers (g Gltf) (files (List (Pair String Bytes)))) (→ (List Bytes))
      (map (lambda (b) (buffer-bytes b files)) (● g buffers)))
    (define (model-images (gpu Gpu)
                          (g Gltf)
                          (files (List (Pair String Bytes)))
                          (buffers (List Bytes)))
      (→ SceneImages)
      (new SceneImages
        (maps (scene-maps gpu (map (lambda (im) (source-bytes im files buffers)) (● g images))))
        (sampler (repeating-sampler gpu))))
    ;; For windows of the same world, the caller owns one image table for all
    ;; windows. Their geometry retains the same image indices across swaps.
    (define (load-scene-images (gpu Gpu) (read (Fn (List String) → (List Bytes))) (g Gltf))
      (→ SceneImages)
      (let ((files (scene-files read (file-paths g))))
        (model-images gpu g files (model-buffers g files))))
    (define (checked-materials (g Gltf) (buffers (List Bytes))) (→ (List Material))
      (when (null? (● g placed)) (unreadable "the scene has no triangles"))
      (let ((materials (drawable-materials g)))
        (check-transparent-meshes g buffers materials)
        materials))

    ;; A palette for a glTF's materials, with the images they read and one
    ;; frame, which changes nothing, for each material until the caller sets
    ;; its own.
    (define (make-palette (materials (List Material)) (images SceneImages) (owns Bool)) (→ Palette)
      (new Palette
        (materials materials)
        (images images)
        (owns-images owns)
        (frames (map (lambda (m) (list default-frame)) materials))))

    (define (palette-of (gpu Gpu)
                        (g Gltf)
                        (files (List (Pair String Bytes)))
                        (buffers (List Bytes)))
      (→ Palette)
      (make-palette (checked-materials g buffers) (model-images gpu g files buffers) #t))

    ;; The glTF's primitives unpacked into one vertex and one index buffer,
    ;; their node matrices applied, so the model's space is the asset's.
    (define (upload-model (gpu Gpu)
                          (kernels Unpacker)
                          (gltf Gltf)
                          (buffers (List Bytes))
                          (palette Palette)
                          (skin (Option SkinLayout)))
      (→ Model)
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

    (define (release-model (gpu Gpu) (model Model)) (→ Unit)
      ((● gpu destroy) (BufferObject (● model vertices)))
      ((● gpu destroy) (BufferObject (● model indices))))

    (define (release-palette (gpu Gpu) (palette Palette)) (→ Unit)
      (when (● palette owns-images) (release-scene-images gpu (● palette images))))
    (define (release-scene-images (gpu Gpu) (images SceneImages)) (→ Unit)
      (for-each (lambda (map) ((● gpu destroy) (ViewObject (● map view)))
                        ((● gpu destroy) (TextureObject (● map texture))))
                (array->list (● images maps)))
      ((● gpu destroy) (SamplerObject (● images sampler))))
    ;; ---- Skins and poses ----

    ;; Position and cosine of yaw, then positive scale and sine of yaw.
    (record ObjectPose
      ((place Vec4f)
       (size Vec4f))
      (deriving Pod))

    (define (pose-matrix (pose ObjectPose)) (→ Mat4x4f)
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
    (record SkinLayout
      ((bytes Bytes)
       (joints I64)
       (vertices I64)))

    ;; The skins of a model's rigs, each rig's joints numbered after the
    ;; last's, its vertices after the last's.
    (define (pack-skin (skins (List SkinBinding))) (→ SkinLayout)
      (let loop ((rest skins) (base 0) (ranges (Nil)))
        (match rest
          ((Nil)
           (let ((vertices (concatenate (reverse ranges))))
             (new SkinLayout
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
                      ((FileSource path) (Cons path paths))
                      (_ paths)))
                  (Nil)
                  sources))

    ;; A scene with something to draw, at least a unit across.
    (define (drawable (gltf Gltf)) (→ Gltf)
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
      (let ((chars (string->array url)))
        (substring url 0 (fold-left (lambda (end index)
                                      (if (char=? (array-ref chars index) #\/) (+ index 1) end))
                                    0
                                    (iota (array-length chars))))))



    ;; A scene without materials draws with glTF's default, white and
    ;; rough.
    ;; A material's uniform. Its frames begin at `base` in every palette's
    ;; frames, laid end to end, and an instance's frame ID counts from there.
    (define (surface-material (m Material) (base I64)) (→ SurfaceMaterial)
      (let ((color (map f64->f32 (● m base-color))) (glow (map f64->f32 (● m emissive))))
        (new SurfaceMaterial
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
             (w (if (● m ground-layer) 1 0))))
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
                   (new Pair
                     (first (+ (● counts first) (● placed primitive positions count)))
                     (second (+ (● counts second) (index-count (● placed primitive))))))
                 (new Pair (first 0) (second 0))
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
                                 (new Pair
                                   (first (new Pair
                                            (first
                                             (+ (● at first) (● placed primitive positions count)))
                                            (second
                                             (+ (● at second) (index-count (● placed primitive))))))
                                   (second (Cons (unpack-of placed (● at first) (● at second))
                                                 (● state second))))))
                             (new Pair (first (new Pair (first 0) (second 0))) (second (Nil)))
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
    (define (unpacked (gpu Gpu) (gltf Gltf) (counts (Pair I64 I64)) (buffers (List Bytes)))
      (→ (Pair GpuBuffer GpuBuffer))
      (let* ((kernels (make-unpacker gpu))
             (geometry (unpack-geometry gpu kernels gltf counts buffers)))
        (release-unpacker gpu kernels) geometry))
    (define (unpack-geometry (gpu Gpu)
                             (kernels Unpacker)
                             (gltf Gltf)
                             (counts (Pair I64 I64))
                             (buffers (List Bytes)))
      (→ (Pair GpuBuffer GpuBuffer))
      (let* ((data (storage-buffer gpu "scene/data" (● gltf size) (list (CopyDst))))
             (unpacks (storage-of gpu "scene/unpacks" (pack unpack-shape (unpacks-of gltf))))
             (vertices
              (storage-buffer gpu
                              "scene/vertices"
                              (* vertex-stride (● counts first))
                              (list (Vertex) (CopySrc))))
             (indices (storage-buffer gpu "scene/indices" (* 4 (● counts second)) (list (Index)))))
        (for-each (lambda (laid)
                    ((● gpu write-buffer) data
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
        ((● gpu destroy) (BufferObject data))
        ((● gpu destroy) (BufferObject unpacks))
        (new Pair (first vertices) (second indices))))

    ;; A write's size is a multiple of 4.
    (define (padded-bytes (bytes Bytes)) (→ Bytes)
      (let ((extra (remainder (- 4 (remainder (array-length bytes) 4)) 4)))
        (if (= extra 0) bytes (array-append bytes (make-array extra (i32->u8 0))))))

    (define (make-unpacker (gpu Gpu)) (→ Unpacker)
      (let* ((module
              ((● gpu create-shader-module) (new ShaderModuleDescriptor (label "scene/unpack")
                                                 (code (string-append (declarations unpack-shape)
                                                                      unpack-shader)))))
             (kernels (new Unpacker (vertices (compute-kernel gpu module "scene" "unpack_vertices"))
                           (triangles (compute-kernel gpu module "scene" "unpack_triangles")))))
        ((● gpu destroy) (ModuleObject module)) kernels))
    (define (release-unpacker (gpu Gpu) (kernels Unpacker)) (→ Unit)
      ((● gpu destroy) (ComputePipelineObject (● kernels vertices)))
      ((● gpu destroy) (ComputePipelineObject (● kernels triangles))))
    (define (run-unpack (gpu Gpu) (kernels Unpacker) (data GpuBuffer)
                        (unpacks GpuBuffer)
                        (vertices GpuBuffer)
                        (indices GpuBuffer)
                        (vertex-count I64)
                        (triangle-count I64))
      (→ Unit)
      (let* ((encoder ((● gpu create-command-encoder)))
             (pass ((● gpu begin-compute-pass) encoder))
             (read (list (BufferEntry 0 data 0 0) (BufferEntry 1 unpacks 0 0))))
        (unpack gpu pass
                (● kernels vertices)
                vertex-count
                (append read (list (BufferEntry 2 vertices 0 0))))
        (unpack gpu pass
                (● kernels triangles)
                triangle-count
                (append read (list (BufferEntry 3 indices 0 0))))
        ((● gpu end-compute-pass) pass)
        ((● gpu submit) (list ((● gpu finish) encoder)))))

    (define (unpack (gpu Gpu) (pass GpuComputePass)
                    (kernel GpuComputePipeline)
                    (count I64)
                    (entries (List BindGroupEntry)))
      (→ Unit)
      (let ((group (kernel-group gpu kernel 0 "scene/unpack" entries)))
        ((● gpu set-compute-pipeline) pass kernel)
        ((● gpu set-compute-bind-group) pass 0 group)
        (dispatch-items gpu pass count 256)
        ((● gpu destroy) (BindGroupObject group))))

    (define (storage-of (gpu Gpu) (label String) (bytes Bytes)) (→ GpuBuffer)
      (let ((buffer (storage-buffer gpu label (array-length bytes) (list (CopyDst)))))
        ((● gpu write-buffer) buffer 0 bytes)
        buffer))

    ;; ---- Texture maps ----
    ;; A real 2D texture per glTF image. The last entry is a white texel
    ;; bound to missing maps. The material controls which inputs it uses.
    (define (scene-maps (gpu Gpu) (images (List Bytes))) (→ (Array MapImage))
      (let* ((decoded (decode-maps gpu images (Nil))) (blit (make-compositor gpu (Rgba8Unorm)))
             (maps (map (lambda (im) (upload-map gpu blit im)) decoded))
             (white (make-plane gpu
                                "material/white"
                                1
                                1
                                (Rgba8Unorm)
                                (list (TextureBinding) (TextureCopyDst)))))
        (release-compositor gpu blit)
        ((● gpu write-texture) (whole-texture (● white texture)) 4 1 1 (make-array 4 (i32->u8 255)))
        (list->array
         (append maps (list (new MapImage (texture (● white texture)) (view (● white view))))))))
    (define (decode-maps (gpu Gpu) (bytes (List Bytes)) (ready (List Image))) (→ (List Image))
      (match bytes ((Nil) (reverse ready))
             ((Cons data more)
              (match ((● gpu decode-image) data)
                ((Some im) (decode-maps gpu more (Cons im ready)))
                ((None)
                 (for-each (lambda (im) ((● gpu destroy) (TextureObject (● im texture)))) ready)
                 (unreadable "unsupported material image"))))))
    (define (upload-map (gpu Gpu) (blit Compositor) (im Image)) (→ MapImage)
      (let* ((w (● im width)) (h (● im height)) (mips (levels (max w h)))
             (texture ((● gpu create-texture) (new TextureDescriptor (label "material/image")
                                                   (width w)
                                                   (height h)
                                                   (layers 1)
                                                   (mips mips)
                                                   (format (Rgba8Unorm))
                                                   (usage
                                                    (list (TextureBinding) (RenderAttachment))))))
             (encoder ((● gpu create-command-encoder))))
        (let loop ((level 0) (source (view-of gpu (● im texture) 1)))
          (if (= level mips) ((● gpu destroy) (ViewObject source))
              (let ((target (level-view gpu texture level)))
                (composite! gpu blit encoder source target)
                ((● gpu destroy) (ViewObject source))
                (loop (+ level 1) target))))
        ((● gpu submit) (list ((● gpu finish) encoder)))
        ((● gpu destroy) (TextureObject (● im texture)))
        (new MapImage (texture texture) (view (view-of gpu texture mips)))))
    ;; Levels down to 1 by 1.
    (define (levels (size I32)) (→ I32) (if (<= size 1) 1 (+ 1 (levels (quotient size 2)))))

    (define (level-view (gpu Gpu) (texture GpuTexture) (level I32)) (→ GpuTextureView)
      ((● gpu create-view) texture (new TextureViewDescriptor (dimension (View2d))
                                        (base-mip level) (mips 1) (base-layer 0) (layers 1))))
    ;; An image table of no images: its one map is the white texel.
    (define (blank-images (gpu Gpu)) (→ SceneImages)
      (new SceneImages (maps (scene-maps gpu (Nil))) (sampler (repeating-sampler gpu))))
    (define (repeating-sampler (gpu Gpu)) (→ GpuSampler)
      ((● gpu create-sampler) (new SamplerDescriptor
                                (label "scene/repeat")
                                (mag-filter (Linear))
                                (min-filter (Linear))
                                (mipmap-filter (Linear))
                                (address (Repeat)))))

    ))
