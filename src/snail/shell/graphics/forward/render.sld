;; A forward frame has four passes: directional shadow maps, opaque camera
;; depth, direct and environment lighting into HDR, and display conversion.
(define-library (snail shell graphics forward render)
  (export Forward
          make-forward
          draw-forward
          resize-forward
          retone-forward!
          set-directional-lights!
          BoundMaterial bind-palette rebase-palette! release-materials
          Instanced
          Ground
          write-bones! write-records! write-frames! write-influences!
          release-forward release-forward-context
          DirectionalLight
          cascade-views
          Lighting
          Shading
          MetallicRoughness
          BlinnPhong)
  (import
   (snail core base)
   (snail shell wire)
   (snail shell gpu)
   (only (snail shell game rigid-body) V3 v3 v+ v- scaled dot cross squared unit-vector)
   (snail shell graphics pod)
   (snail shell graphics kernel)
   (snail shell graphics raster)
   (snail shell graphics passes)
   (only (snail shell graphics gltf)
         Material
         default-material
         AlphaMode
         OpaqueMaterial
         MaskedMaterial
         BlendedMaterial
         blended-material?)
   (snail shell graphics forward scene)
   (snail shell graphics forward environment)
   (snail shell graphics forward frame)
   (snail shell graphics forward shaders))
  (begin
    (enum Shading (MetallicRoughness) (BlinnPhong) (deriving Serialize Deserialize))
    (record DirectionalLight
      ((direction V3)
       (irradiance V3))
      (deriving Serialize Deserialize))
    (record Lighting
      ((near-map Mat4x4f)
       (mid-map Mat4x4f)
       (far-map Mat4x4f)
       (sun Vec4f)
       (key Vec4f)
       (splits Vec4f)
       (counts Vec4f)) (deriving Pod))
    (record DepthPipelines
      ((solid GpuRenderPipeline)
       (two-sided GpuRenderPipeline)
       (mask GpuRenderPipeline)))
    (record Pipelines
      ((depth DepthPipelines)
       (color GpuRenderPipeline)
       (front GpuRenderPipeline)
       (back GpuRenderPipeline)
       (sky GpuRenderPipeline)))
    (record BoundMaterial
      ((group GpuBindGroup)
       (uniform GpuBuffer)
       (alpha AlphaMode)
       (both Bool)))
    (record View
      ((buffer GpuBuffer)
       (group GpuBindGroup)))
    ;; What a frame's instances read: their bones, every palette's material
    ;; frames, every skin's influences, and a record each. Each buffer grows
    ;; to the largest write so far; growing one rebinds the views.
    (record Placements
      ((bones Sized)
       (frames Sized)
       (influences Sized)
       (records Sized)))
    (record Sized
      ((buffer GpuBuffer)
       (capacity I64)))
    ;; A model drawn this frame: its geometry, its palette's bound materials,
    ;; its `count` instances' records from `first` on, and each instance's
    ;; root bone, from which a blended draw's distance is measured.
    (record Instanced
      ((model Model)
       (bound (Array BoundMaterial))
       (first I32)
       (count I32)
       (roots (List Mat4x4f))))
    ;; The ground field a frame's ground materials read, and where it lies.
    (record Ground
      ((plane Plane)
       (frame GpuBuffer)))
    ;; The lighting group is made again only when what it binds changes: the
    ;; environment, the light grid or the ground field.
    (record Lit
      ((key String)
       (group GpuBindGroup)))
    (record Targets
      ((w I32)
       (h I32)
       (samples I32)
       (depth Plane)
       (multi (Option Plane))
       (post Post)
       (output Plane)))
    (record Forward
      ((gpu Gpu)
       (module GpuShaderModule)
       (layouts (List GpuPipelineLayout))
       (placements Placements)
       (camera View)
       (shadow-cameras (List View))
       (shadows Shadows)
       (depth-1x DepthPipelines)
       (pipes Pipelines)
       (shading Shading)
       (inspect I32)
       (inspector GpuComputePipeline)
       (target Targets)
       (frame GpuBuffer)
       (sources GpuBuffer)
       (directions I64)
       (ibl-sampler GpuSampler)
       (lut Plane)
       (blank BoundMaterial)
       (blank-images SceneImages)
       (lit (Option Lit))))
    (define camera-shape (→ (Shape Camera3D)) (shape))
    (define light-shape (→ (Shape Lighting)) (shape))
    (define (uniform (gpu Gpu) (name String) (size I64)) (→ GpuBuffer)
      (uniform-buffer gpu name (make-array size (i32->u8 0))))
    (define (group (gpu Gpu)
                   (pipe GpuRenderPipeline)
                   (index I32)
                   (label String)
                   (items (List BindGroupEntry)))
      (→ GpuBindGroup)
      ((● gpu create-bind-group) (new BindGroupDescriptor (pipeline (RenderPipeline pipe))
                                      (group index) (label label) (entries items))))
    (define (layouts (gpu Gpu)) (→ (List GpuPipelineLayout))
      (let* ((camera (list (UniformBinding) (ReadStorage) (ReadStorage) (ReadStorage)))
             (material (list (UniformBinding) (FilterSampler) (FloatTexture) (FloatTexture)
                             (FloatTexture) (FloatTexture) (FloatTexture)))
             (light (list (UniformBinding) (DepthArray) (CubeTexture) (FloatTexture) (FilterSampler)
                          (UniformBinding)
                          (FloatTexture)
                          (UniformBinding)
                          (UniformBinding)
                          (UnfilterableTexture))))
        (map (lambda (groups) ((● gpu create-layout) "forward/layout" groups))
             (list (list camera) (list camera material) (list camera material light)))))
    ;; A mesh's vertices, then each instance's record.
    (define (attributes) (→ (List VertexBufferLayout))
      (list (new VertexBufferLayout (stride 48) (step (PerVertex))
                 (attributes (map (lambda (i) (new VertexAttribute (format (Float32x4))
                                                   (location (i64->i32 i))
                                                   (offset (i64->i32 (* 16 i)))))
                                  (iota 3))))
            (new VertexBufferLayout (stride (i64->i32 (stride placing-shape))) (step (PerInstance))
                 (attributes
                  (list (new VertexAttribute (format (Uint32x4)) (location 3) (offset 0)))))))
    ;; Depth pipelines depend only on vertex layout, coverage, culling, and
    ;; sample count. Camera and light views bind the same geometry and uniforms.
    (define (depth-pipelines (gpu Gpu) (module GpuShaderModule) (ls (List GpuPipelineLayout))
                             (samples I32)) (→ DepthPipelines)
                             (let ((pipe (lambda ((label String) (mask Bool) (cull CullMode))
                                           (→ GpuRenderPipeline)
                                           ((● gpu create-raster-pipeline)
                                            (list-ref ls (if mask 1 0))
                                            samples
                                            (new RenderPipelineDescriptor
                                              (label label)
                                              (module module)
                                              (vertex-entry
                                               (if mask "cutout_vertex" "depth_vertex"))
                                              (buffers (attributes))
                                              (fragment (if mask
                                                            (Some (new FragmentState
                                                                    (entry "cutout_depth")
                                                                    (targets (Nil))))
                                                            (None)))
                                              (topology (TriangleList)) (cull cull)
                                              (depth (Some (new DepthState
                                                             (format (Depth32Float))
                                                             (write #t)
                                                             (compare (CompareLess))))))))))
                               (new DepthPipelines (solid (pipe "depth/opaque" #f (CullBack)))
                                    (two-sided (pipe "depth/two-sided" #f (CullNone)))
                                    (mask (pipe "depth/cutout" #t (CullNone))))))
    (define (pipelines (gpu Gpu) (module GpuShaderModule) (ls (List GpuPipelineLayout))
                       (one DepthPipelines) (samples I32)) (→ Pipelines)
                       (unless (or (= samples 1) (= samples 4))
                         (panic "raster samples must be 1 or 4"))
                       (let ((pipe (lambda ((name String)
                                            (vertex String)
                                            (fragment String)
                                            (cull CullMode)
                                            (blend Bool))
                                     (→ GpuRenderPipeline)
                                     ((● gpu create-raster-pipeline) (list-ref ls 2) samples
                                      (new RenderPipelineDescriptor
                                        (label (string-append "forward/" name))
                                        (module module)
                                        (vertex-entry vertex)
                                        (buffers (if (string=? vertex "background_vertex")
                                                     (Nil)
                                                     (attributes)))
                                        (fragment (Some (new FragmentState
                                                          (entry fragment)
                                                          (targets (list (Some (new ColorTarget
                                                                                 (format
                                                                                  (Rgba16Float))
                                                                                 (blend (if blend
                                                                                            (Some
                                                                                             over)
                                                                                            (None))))))))))
                                        (topology (TriangleList))
                                        (cull cull)
                                        (depth (Some (new DepthState (format (Depth32Float))
                                                          (write #f)
                                                          (compare (if blend
                                                                       (CompareLessEqual)
                                                                       (CompareEqual)))))))))))
                         (new Pipelines
                           (depth (if (= samples 1) one (depth-pipelines gpu module ls samples)))
                           (color (pipe "opaque-color" "mesh_vertex" "shade" (CullNone) #f))
                           (back (pipe "transparent-back" "mesh_vertex" "shade" (CullFront) #t))
                           (front (pipe "transparent-front" "mesh_vertex" "shade" (CullBack) #t))
                           (sky (pipe "sky" "background_vertex" "background" (CullNone) #f)))))
    (define (make-view (gpu Gpu) (pipe GpuRenderPipeline) (placements Placements)) (→ View)
      (let ((b (uniform gpu "forward/view" (stride camera-shape))))
        (new View (buffer b) (group (view-group gpu pipe b placements)))))
    (define (view-group (gpu Gpu) (pipe GpuRenderPipeline) (camera GpuBuffer) (p Placements))
      (→ GpuBindGroup)
      (group gpu pipe 0 "forward/view"
             (list (BufferEntry 0 camera 0 0)
                   (BufferEntry 1 (● p bones buffer) 0 0)
                   (BufferEntry 2 (● p frames buffer) 0 0)
                   (BufferEntry 3 (● p influences buffer) 0 0))))

    ;; ---- Placements ----

    (define (sized (gpu Gpu) (label String) (size I64) (usage BufferUsage)) (→ Sized)
      (let ((capacity (max 64 size)))
        (new Sized
          (buffer ((● gpu create-buffer) (new BufferDescriptor (label label)
                                              (size (i64->i32 capacity))
                                              (usage (list usage (CopyDst))))))
          (capacity capacity))))
    (define (make-placements (gpu Gpu)) (→ Placements)
      (new Placements
        (bones (sized gpu "forward/bones" 64 (Storage)))
        (frames (sized gpu "forward/frames" 64 (Storage)))
        (influences (sized gpu "forward/influences" 64 (Storage)))
        (records (sized gpu "forward/records" 64 (Vertex)))))
    (define (release-placements (gpu Gpu) (p Placements)) (→ Unit)
      (for-each (lambda (b) ((● gpu destroy) (BufferObject (● b buffer))))
                (list (● p bones) (● p frames) (● p influences) (● p records))))
    ;; `bytes` written to `current`, or to a new buffer twice their size when
    ;; they do not fit, which is answered.
    (define (fitted (gpu Gpu) (current Sized) (label String) (usage BufferUsage) (bytes Bytes))
      (→ (Option Sized))
      (if (<= (array-length bytes) (● current capacity))
          (begin ((● gpu write-buffer) (● current buffer) 0 bytes) (None))
          (let ((b (sized gpu label (* 2 (array-length bytes)) usage)))
            ((● gpu destroy) (BufferObject (● current buffer)))
            ((● gpu write-buffer) (● b buffer) 0 bytes)
            (Some b))))
    ;; A buffer grown rebinds the four views; the records are a vertex buffer
    ;; and bound per pass.
    (define (rebind-views! (gpu Gpu) (r Forward)) (→ Unit)
      (for-each (lambda (v)
                  ((● gpu destroy) (BindGroupObject (● v group)))
                  (set! (● v group)
                        (view-group gpu (● r depth-1x solid) (● v buffer) (● r placements))))
                (Cons (● r camera) (● r shadow-cameras))))
    (define (write-bones! (gpu Gpu) (r Forward) (bytes Bytes)) (→ Unit)
      (match (fitted gpu (● r placements bones) "forward/bones" (Storage) bytes)
        ((Some b) (set! (● r placements bones) b) (rebind-views! gpu r))
        ((None) (unit))))
    (define (write-frames! (gpu Gpu) (r Forward) (bytes Bytes)) (→ Unit)
      (match (fitted gpu (● r placements frames) "forward/frames" (Storage) bytes)
        ((Some b) (set! (● r placements frames) b) (rebind-views! gpu r))
        ((None) (unit))))
    (define (write-influences! (gpu Gpu) (r Forward) (bytes Bytes)) (→ Unit)
      (match (fitted gpu (● r placements influences) "forward/influences" (Storage) bytes)
        ((Some b) (set! (● r placements influences) b) (rebind-views! gpu r))
        ((None) (unit))))
    (define (write-records! (gpu Gpu) (r Forward) (bytes Bytes)) (→ Unit)
      (match (fitted gpu (● r placements records) "forward/records" (Vertex) bytes)
        ((Some b) (set! (● r placements records) b))
        ((None) (unit))))

    ;; ---- Materials ----

    (define (map-entry (images SceneImages) (slot I32) (index I64)) (→ BindGroupEntry)
      (let ((i (if (< index 0) (- (array-length (● images maps)) 1) index)))
        (TextureEntry slot (● (array-ref (● images maps) i) view))))
    (define (bind-material (gpu Gpu) (images SceneImages) (pipe GpuRenderPipeline) (m Material)
                           (base I64))
      (→ BoundMaterial)
      (let* ((b (uniform-buffer gpu
                                "forward/material"
                                (pod-bytes material-shape (surface-material m base))))
             (bg (group gpu
                        pipe
                        1
                        "forward/material"
                        (list (BufferEntry 0 b 0 0) (SamplerEntry 1 (● images sampler))
                              (map-entry images 2 (● m base-texture))
                              (map-entry images 3 (● m metal-rough-texture))
                              (map-entry images 4 (● m normal-texture))
                              (map-entry images 5 (● m emissive-texture))
                              (map-entry images 6 (● m occlusion-texture))))))
        (new BoundMaterial (group bg) (uniform b) (alpha (● m alpha)) (both (● m double-sided)))))
    ;; A palette's materials, each a bind group, made once when the palette
    ;; is, its frames beginning at `bases`, one a material.
    (define (bind-palette (gpu Gpu) (r Forward) (palette Palette) (bases (List I64)))
      (→ (Array BoundMaterial))
      (list->array (map (lambda (pair)
                          (bind-material gpu (● palette images) (● r pipes color) (● pair first)
                                         (● pair second)))
                        (zip (● palette materials) bases))))
    ;; The same materials after the frames moved: their uniforms rewritten.
    (define (rebase-palette! (gpu Gpu)
                             (bound (Array BoundMaterial))
                             (palette Palette)
                             (bases (List I64)))
      (→ Unit)
      (for-each (lambda (i)
                  ((● gpu write-buffer) (● (array-ref bound i) uniform) 0
                   (pod-bytes material-shape (surface-material (list-ref (● palette materials) i)
                                                               (list-ref bases i)))))
                (iota (array-length bound))))
    (define (multi-plane (gpu Gpu) (name String) (fmt TextureFormat) (samples I32) (w I32) (h I32))
      (→ Plane)
      (let ((t ((● gpu create-multisample-texture)
                samples
                (new TextureDescriptor (label name) (width w)
                     (height h) (mips 1) (layers 1) (format fmt)
                     (usage (if (= samples 1)
                                (list (RenderAttachment) (TextureCopySrc))
                                (list (RenderAttachment))))))))
        (new Plane (texture t) (view (view-of gpu t 1)))))
    (define (targets (gpu Gpu) (post Post) (w I32) (h I32) (samples I32)) (→ Targets)
      (new Targets (w w) (h h) (samples samples) (post post)
           (output (display-plane gpu w h))
           (depth (multi-plane gpu "forward/depth" (Depth32Float) samples w h))
           (multi (if (= samples 1)
                      (None)
                      (Some (multi-plane gpu "forward/msaa" (Rgba16Float) samples w h))))))
    ;; What a frame's lighting group binds besides the renderer's own: the
    ;; environment, the light grid and the ground field.
    (define (lighting-group (gpu Gpu) (r Forward) (env Environment) (grid Plane) (ground Ground))
      (→ GpuBindGroup)
      (group gpu (● r pipes color) 2 "forward/lighting"
             (list (BufferEntry 0 (● r frame) 0 0) (TextureEntry 1 (● r shadows view))
                   (TextureEntry 2 (● env cube view))
                   (TextureEntry 3 (● r lut view))
                   (SamplerEntry 4 (● r ibl-sampler))
                   (BufferEntry 5 (● env diffuse) 0 0)
                   (TextureEntry 6 (● ground plane view))
                   (BufferEntry 7 (● ground frame) 0 0)
                   (BufferEntry 8 (● r sources) 0 0)
                   (TextureEntry 9 (● grid view)))))
    ;; The frame's lighting group: the one kept, when it binds the same
    ;; textures, or one made for these.
    (define (lit! (gpu Gpu) (r Forward) (env Environment) (grid Plane) (ground Ground))
      (→ GpuBindGroup)
      (let ((key (string-join (map (lambda (t) (show (● t id)))
                                   (list (● env cube texture)
                                         (● grid texture)
                                         (● ground plane texture)
                                         (● r shadows texture)))
                              " ")))
        (match (● r lit)
          ((Some kept)
           (if (string=? (● kept key) key) (● kept group) (relit! gpu r key env grid ground)))
          ((None) (relit! gpu r key env grid ground)))))
    (define (relit! (gpu Gpu)
                    (r Forward)
                    (key String)
                    (env Environment)
                    (grid Plane)
                    (ground Ground))
      (→ GpuBindGroup)
      (let ((g (lighting-group gpu r env grid ground)))
        (match (● r lit)
          ((Some old) ((● gpu destroy) (BindGroupObject (● old group))))
          ((None) (unit)))
        (set! (● r lit) (Some (new Lit (key key) (group g))))
        g))
    ;; A renderer's forward context: pipelines, views, placements, shadow
    ;; maps and targets, which every model it draws shares.
    (define (make-forward (gpu Gpu) (w I32) (h I32) (samples I32) (curve Tone)) (→ Forward)
      (let* ((module ((● gpu create-shader-module)
                      (new ShaderModuleDescriptor (label "forward/material")
                           (code (string-append (declarations camera-shape)
                                                (declarations frame-shape)
                                                (declarations influence-shape)
                                                (declarations material-shape)
                                                (declarations light-shape)
                                                forward-shader
                                                ground-layer-shader
                                                water-shader)))))
             (ls (layouts gpu)) (one (depth-pipelines gpu module ls 1))
             (placements (make-placements gpu))
             (p (pipelines gpu module ls one samples))
             (blank (blank-images gpu))
             (samp ((● gpu create-sampler)
                    (new SamplerDescriptor
                      (label "ibl/clamp")
                      (mag-filter (Linear))
                      (min-filter (Linear))
                      (mipmap-filter (Linear))
                      (address (ClampToEdge))))))
        (new Forward
          (gpu gpu)
          (module module)
          (layouts ls)
          (placements placements)
          (camera (make-view gpu (● one solid) placements))
          (shadow-cameras (map (lambda (_) (make-view gpu (● one solid) placements)) (iota 3)))
          (shadows (shadow-maps gpu 1))
          (depth-1x one) (pipes p) (shading (MetallicRoughness)) (inspect -1)
          (inspector (compute-kernel gpu module "shadow" "inspect_cascade"))
          (target (targets gpu (make-post gpu (Rgba8Unorm) w h curve) w h samples))
          (frame (uniform gpu "forward/lights" (stride light-shape)))
          (sources (uniform gpu "forward/sources" 96))
          (directions 0)
          (ibl-sampler samp)
          (lut (make-brdf gpu))
          (blank (bind-material gpu blank (● p color) default-material 0))
          (blank-images blank)
          (lit (None)))))
    (define (release-materials (gpu Gpu) (mats (Array BoundMaterial))) (→ Unit)
      (for-each (lambda (m) ((● gpu destroy) (BindGroupObject (● m group)))
                        ((● gpu destroy) (BufferObject (● m uniform)))) (array->list mats)))
    (define (f4 (p V3) (w F64)) (→ Vec4f)
      (new Vec4f
        (x (f64->f32 (● p x)))
        (y (f64->f32 (● p y)))
        (z (f64->f32 (● p z)))
        (w (f64->f32 w))))
    (define (set-directional-lights! (gpu Gpu) (r Forward) (directions (List DirectionalLight)))
      (→ Unit)
      (when (> (length directions) 3) (panic "too many directional lights"))
      (unless (null? directions)
        ((● gpu write-buffer) (● r sources) 0 (pack (ann (shape) (Shape Vec4f))
                                                    (concatenate (map (lambda (l)
                                                                        (list
                                                                         (f4 (● l direction) 0.0)
                                                                         (f4 (● l irradiance) 0.0)))
                                                                      directions)))))
      (set! (● r directions) (length directions)))
    (define (release-depth (gpu Gpu) (p DepthPipelines)) (→ Unit)
      (for-each (lambda (pipe) ((● gpu destroy) (PipelineObject pipe)))
                (list (● p solid) (● p two-sided) (● p mask))))
    (define (release-pipes (gpu Gpu) (p Pipelines) (samples I32)) (→ Unit)
      ;; The renderer owns its 1× set for its entire lifetime, including when the camera uses 4×.
      (unless (= samples 1) (release-depth gpu (● p depth)))
      (for-each (lambda (pipe) ((● gpu destroy) (PipelineObject pipe)))
                (list (● p color) (● p back) (● p front) (● p sky))))
    (define (release-targets (gpu Gpu) (t Targets)) (→ Unit)
      (release-plane gpu (● t output))
      (release-depth-targets gpu t))
    (define (release-depth-targets (gpu Gpu) (t Targets)) (→ Unit)
      (release-plane gpu (● t depth))
      (match (● t multi) ((Some p) (release-plane gpu p)) ((None) (unit))))
    (define (resize-forward (gpu Gpu) (r Forward) (w I32) (h I32) (samples I32)) (→ Forward)
      (let ((t (● r target)))
        (unless (and (= w (● t w)) (= h (● t h)) (= samples (● t samples)))
          (unless (or (= samples 1) (= samples 4)) (panic "raster samples must be 1 or 4"))
          (release-targets gpu t)
          (unless (= samples (● t samples))
            (release-pipes gpu (● r pipes) (● t samples))
            (set! (● r pipes) (pipelines gpu (● r module) (● r layouts) (● r depth-1x) samples)))
          (set! (● r target) (targets gpu (resize-post gpu (● t post) w h) w h samples))) r))
    ;; The same targets under another tone curve.
    (define (retone-forward! (gpu Gpu) (r Forward) (curve Tone)) (→ Unit)
      (let ((t (● r target)))
        (release-post gpu (● t post))
        (set! (● t post) (make-post gpu (Rgba8Unorm) (● t w) (● t h) curve))))
    (define (as-v3 (p Vec4f)) (→ V3) (v3 (f32->f64 (● p x)) (f32->f64 (● p y)) (f32->f64 (● p z))))
    (define (gpu-point (p V3)) (→ Vec3f)
      (new Vec3f (x (f64->f32 (● p x))) (y (f64->f32 (● p y))) (z (f64->f32 (● p z)))))
    (define (shadow-camera (cam Camera3D) (sun V3) (distance F64) (radius F64)) (→ Camera3D)
      (let* ((center (v+ (as-v3 (● cam eye)) (scaled (as-v3 (● cam forward)) distance)))
             (right (unit-vector
                     (cross (if (> (abs (● sun y)) 0.999) (v3 0.0 0.0 -1.0) (v3 0.0 1.0 0.0)) sun)))
             (up (cross sun right)) (texel (/ (* 2.0 radius) 1024.0))
             (snap (lambda ((axis V3)) (→ V3) (let ((x (dot center axis)))
                                                (scaled axis (- (* texel (round (/ x texel))) x)))))
             (target (v+ center (v+ (snap right) (snap up)))))
        (camera-3d (gpu-point (v+ target (scaled sun (max 80.0 (* radius 2.0))))) (gpu-point target)
                   (Parallel (* radius 2.0)) 1.0)))
    (define (cascade-views (cam Camera3D) (sun V3)) (→ (List Camera3D))
      (map (lambda (split) (shadow-camera cam sun (● split first) (● split second)))
           (list (new Pair (first 7.0) (second 19.0)) (new Pair (first 28.0) (second 58.0))
                 (new Pair (first 91.0) (second 178.0)))))
    ;; ---- Shadow maps ----

    ;; The sun's three cascades, `side` texels square, and views of them
    ;; together and of each. A frame that casts no shadows binds a single
    ;; texel of each, so a renderer whose frames cast none never makes them
    ;; full size.
    (record Shadows
      ((side I32)
       (texture GpuTexture)
       (view GpuTextureView)
       (layers (List GpuTextureView))))
    (define (shadow-maps (gpu Gpu) (side I32)) (→ Shadows)
      (let ((t ((● gpu create-texture)
                (new TextureDescriptor
                  (label (if (= side 1) "forward/unshadowed" "shadow/cascades"))
                  (width side)
                  (height side)
                  (layers 3)
                  (mips 1)
                  (format (Depth32Float))
                  (usage (list (TextureBinding) (RenderAttachment) (TextureCopySrc)))))))
        (new Shadows
          (side side)
          (texture t)
          (view (array-view gpu t))
          (layers (map (lambda (i) (layer-view gpu t (i64->i32 i))) (iota 3))))))
    (define (release-shadows (gpu Gpu) (s Shadows)) (→ Unit)
      (for-each (lambda (v) ((● gpu destroy) (ViewObject v))) (Cons (● s view) (● s layers)))
      ((● gpu destroy) (TextureObject (● s texture))))
    ;; The full cascades, made the first time a frame casts shadows; the
    ;; lighting group then binds them in place of the texel.
    (define (cascades! (gpu Gpu) (r Forward)) (→ Unit)
      (when (= (● r shadows side) 1)
        (release-shadows gpu (● r shadows))
        (set! (● r shadows) (shadow-maps gpu 1024))))

    ;; ---- Drawing ----

    (define (bind-model (gpu Gpu) (pass GpuRenderPass) (r Forward) (d Instanced)) (→ Unit)
      ((● gpu set-vertex-buffer) pass 0 (● d model vertices) 0)
      ((● gpu set-vertex-buffer) pass 1 (● r placements records buffer) 0)
      ((● gpu set-index-buffer) pass (● d model indices) (Uint32Index) 0))
    (define (material-of (d Instanced) (range DrawRange)) (→ BoundMaterial)
      (array-ref (● d bound) (● range material)))
    (define (opaque? (m BoundMaterial)) (→ Bool) (not (blended-material? (● m alpha))))
    ;; Every model's opaque and masked primitives, each one draw of all the
    ;; model's instances, after `material!` binds its material.
    (define (draw-opaque (gpu Gpu)
                         (pass GpuRenderPass)
                         (r Forward)
                         (draws (List Instanced))
                         (material! (Fn BoundMaterial → Unit)))
      (→ Unit)
      (for-each (lambda (d)
                  (when (> (● d count) 0)
                    (bind-model gpu pass r d)
                    (for-each (lambda (range)
                                (let ((m (material-of d range)))
                                  (when (opaque? m)
                                    (material! m)
                                    ((● gpu draw-indexed)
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
       (range DrawRange)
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
    (define (depth-material! (gpu Gpu) (pass GpuRenderPass) (p DepthPipelines) (m BoundMaterial))
      (→ Unit)
      (match (● m alpha)
        ((MaskedMaterial)
         ((● gpu set-pipeline) pass (● p mask))
         ((● gpu set-bind-group) pass 1 (● m group)))
        ((OpaqueMaterial) ((● gpu set-pipeline) pass (if (● m both) (● p two-sided) (● p solid))))
        ((BlendedMaterial) (panic "blended mesh in opaque depth list"))))
    (define (draw-depth (gpu Gpu)
                        (r Forward)
                        (encoder GpuCommandEncoder)
                        (target GpuTextureView)
                        (view View)
                        (p DepthPipelines)
                        (draws (List Instanced)))
      (→ Unit)
      (let ((pass ((● gpu begin-render-pass) encoder (new RenderPassDescriptor (colors (Nil))
                                                          (depth (Some (new DepthAttachment
                                                                         (view target)
                                                                         (load (ClearDepth 1.0))
                                                                         (store #t))))))))
        ((● gpu set-bind-group) pass 0 (● view group))
        (draw-opaque gpu pass r draws (lambda (m) (depth-material! gpu pass p m)))
        ((● gpu end-pass) pass)))
    (define (draw-color (gpu Gpu)
                        (r Forward)
                        (encoder GpuCommandEncoder)
                        (cam Camera3D)
                        (draws (List Instanced))
                        (lighting GpuBindGroup))
      (→ Unit)
      (let* ((t (● r target)) (hdr (● t post targets light-view)) (p (● r pipes))
             (pass (begin-forward-pass gpu encoder hdr (● t multi)
                                       (new Color (red 0.0) (green 0.0) (blue 0.0) (alpha 1.0))
                                       (Some (new DepthAttachment
                                               (view (● t depth view))
                                               (load (ReadOnlyDepth))
                                               (store #t))))))
        ((● gpu set-bind-group) pass 0 (● r camera group))
        ((● gpu set-bind-group) pass 2 lighting)
        ((● gpu set-pipeline) pass (● p sky))
        ((● gpu set-bind-group) pass 1 (● r blank group))
        ((● gpu draw) pass 3 1 0 0)
        ((● gpu set-pipeline) pass (● p color))
        (draw-opaque gpu pass r draws (lambda (m) ((● gpu set-bind-group) pass 1 (● m group))))
        (for-each (lambda (b)
                    (let ((d (● b draw))
                          (m (material-of (● b draw) (● b range)))
                          (range (● b range)))
                      (bind-model gpu pass r d)
                      ((● gpu set-bind-group) pass 1 (● m group))
                      (when (● m both)
                        ((● gpu set-pipeline) pass (● p back))
                        ((● gpu draw-indexed) pass (● range count) 1 (● range first) 0
                         (+ (● d first) (● b instance))))
                      ((● gpu set-pipeline) pass (● p front))
                      ((● gpu draw-indexed) pass (● range count) 1 (● range first) 0
                       (+ (● d first) (● b instance)))))
                  (back-to-front draws (● cam eye)))
        ((● gpu end-pass) pass)))
    ;; A diagnostic copies the chosen cascade into the same owned output.
    (define (draw-inspector (gpu Gpu) (encoder GpuCommandEncoder) (r Forward)) (→ Unit)
      (let* ((t (● r target)) (p (● r inspector))
             (g (kernel-group gpu p 0 "shadow/inspect"
                              (list (TextureEntry 4 (● r shadows view))
                                    (TextureEntry 5 (● t output view))
                                    (BufferEntry 6 (● r frame) 0 0))))
             (pass ((● gpu begin-compute-pass) encoder)))
        ((● gpu set-compute-pipeline) pass p) ((● gpu set-compute-bind-group) pass 0 g)
        (dispatch-texels gpu pass (● t w) (● t h)) ((● gpu end-compute-pass) pass)
        ((● gpu destroy) (BindGroupObject g))))
    ;; A frame: the shadow cascades and the camera's depth of the frame's
    ;; opaque draws, then its colors under the environment, the light grid,
    ;; whose local lights shade it when `local` holds, and the ground field.
    (define (draw-forward (gpu Gpu)
                          (encoder GpuCommandEncoder)
                          (r Forward)
                          (draws (List Instanced))
                          (env Environment)
                          (grid Plane)
                          (local Bool)
                          (ground Ground)
                          (cam Camera3D)
                          (exposure F32)
                          (shadows Bool))
      (→ Plane)
      (let* ((sun (● env sun))
             (cams (cascade-views cam sun))
             (matrix (lambda ((i I64)) (→ Mat4x4f) (● (list-ref cams i) view-projection)))
             (frame (new Lighting
                      (near-map (matrix 0))
                      (mid-map (matrix 1))
                      (far-map (matrix 2))
                      (sun (f4 sun (● env disc)))
                      (key (f4 (● env color) (f32->f64 exposure)))
                      (splits (new Vec4f (x 14.0) (y 46.0) (z 140.0) (w (if shadows 1.0 0.0))))
                      (counts (new Vec4f
                                (x (i64->f32 (● r directions)))
                                (y (if local 1.0 0.0))
                                (z (match (● r shading) ((BlinnPhong) 1.0) (_ 0.0)))
                                (w (i32->f32 (● r inspect))))))))
        ((● gpu write-buffer) (● r frame) 0 (pod-bytes light-shape frame))
        ((● gpu write-buffer) (● r camera buffer) 0 (pod-bytes camera-shape cam))
        (when (or shadows (>= (● r inspect) 0))
          (cascades! gpu r)
          (for-each (lambda (i)
                      (let ((v (list-ref (● r shadow-cameras) i)))
                        ((● gpu write-buffer)
                         (● v buffer)
                         0
                         (pod-bytes camera-shape (list-ref cams i)))
                        (draw-depth gpu
                                    r
                                    encoder
                                    (list-ref (● r shadows layers) i)
                                    v
                                    (● r depth-1x)
                                    draws)))
                    (iota 3)))
        (if (>= (● r inspect) 0)
            (draw-inspector gpu encoder r)
            (begin
              (draw-depth gpu
                          r
                          encoder
                          (● r target depth view)
                          (● r camera)
                          (● r pipes depth)
                          draws)
              (draw-color gpu r encoder cam draws (lit! gpu r env grid ground))
              (draw-post gpu encoder (● r target output view) (● r target post))))
        (● r target output)))
    (define (release-forward (gpu Gpu) (r Forward)) (→ Unit)
      (release-plane gpu (● r target output)) (release-forward-context gpu r))
    ;; A renderer may keep the last completed color image after deleting the model.
    (define (release-forward-context (gpu Gpu) (r Forward)) (→ Unit)
      (release-pipes gpu (● r pipes) (● r target samples)) (release-depth gpu (● r depth-1x))
      (release-placements gpu (● r placements))
      (release-depth-targets gpu (● r target)) (release-post gpu (● r target post))
      (release-plane gpu (● r lut))
      (release-shadows gpu (● r shadows))
      (for-each (lambda (v) ((● gpu destroy) (BufferObject (● v buffer)))
                        ((● gpu destroy) (BindGroupObject (● v group))))
                (Cons (● r camera) (● r shadow-cameras)))
      (release-materials gpu (list->array (list (● r blank))))
      (release-scene-images gpu (● r blank-images))
      (match (● r lit)
        ((Some kept) ((● gpu destroy) (BindGroupObject (● kept group))))
        ((None) (unit)))
      (for-each (lambda (layout) ((● gpu destroy) (PipelineLayoutObject layout))) (● r layouts))
      (for-each (lambda (obj) ((● gpu destroy) obj))
                (list (ComputePipelineObject (● r inspector))
                      (ModuleObject (● r module))
                      (BufferObject (● r frame))
                      (BufferObject (● r sources))
                      (SamplerObject (● r ibl-sampler)))))))
