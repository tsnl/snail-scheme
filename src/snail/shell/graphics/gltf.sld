;; glTF 2.0 scenes: a .gltf file's JSON or a .glb file read into what
;; drawing it needs, its skins and animation clips, the poses a clip gives
;; a rig, the unit shapes low-poly scenes are built from, each as a glTF
;; primitive, and scene graphs of models flattened into one.
(define-library (snail shell graphics gltf)
  (export
   Gltf
   default-material
   Buffer
   Source
   File-Source
   Data-Source
   View-Source
   Invalid-Gltf
   unreadable
   attempt-reading
   Attribute
   Primitive
   Primitive-material-set
   Gltf-buffers-set
   Gltf-materials-set
   Material-metallic-set
   Material-roughness-set
   Buffer-source-set
   Placed-matrix-set
   Gltf-placed-set
   Material
   Alpha-Mode
   Opaque-Material
   Masked-Material
   Blended-Material
   alpha-code
   blended-material?
   Placed
   read-gltf
   append-gltf
   Document
   read-document
   gltf-ref
   gltf-items
   gltf-text
   gltf-integer
   gltf-numbers
   source-bytes
   buffer-bytes
   assemble-buffers
   scene-materials
   drawable-materials
   placed-center
   position-at
   gltf-bounds
   gltf-transformed
   gltf-scaled
   uri-path
   Transform
   Rig
   Rig-Node
   Joint
   Track
   Clip
   Property
   Translation
   Rotation
   Scale
   Interpolation
   Stepped
   Interpolated
   Skin-Binding
   rigid-binding
   Influence
   v4
   unit-matrix
   matrix-from
   sample-pose
   blend-poses
   blend-branch
   named-branch
   named-node
   posed-nodes
   skin-palette
   matrix-product
   product-column
   plus
   times
   joint-palette
   clip-time
   rigid-influence
   shift-influence
   Rigged
   read-rigged-gltf
   named-clip
   Mesh
   Box
   Pyramid
   Prism
   Sphere
   Tile
   Tetrahedron
   Octahedron
   Geometry
   geometry
   all-meshes
   mesh-index
   Mesh-Vertex
   Shape-Data
   shape-data
   shape-gltf
   Scene-Node
   Model-Node
   Group-Node
   scene-geometry
   Sky-Source
   Baked-Sky
   Panorama)
  (import
   (snail core base)
   (only (snail core table) empty-int-table int-table-ref int-table-set)
   (only (snail shell little-endian) uint-le u32)
   (snail shell wire)
   (snail shell json)
   (snail shell graphics pod)
   (snail shell math))
  (begin

    ;; ---- Reading a scene ----

    ;; A glTF 2.0 scene, a .gltf file's JSON or a .glb file, read into what
    ;; drawing it needs: the buffers and images it names, each
    ;; primitive's accessors as byte offsets into its buffers laid end to end,
    ;; its materials, and each primitive placed by the node hierarchy of the
    ;; default scene. The buffers' bytes are not read here: they go to the
    ;; device whole, and a compute pass unpacks each accessor ((snail shell
    ;; graphics forward scene)). A scene that cannot be read stops the reading
    ;; with why: one that is not JSON, names an item it does not have, or
    ;; stores its geometry compressed.
    ;;
    ;; Read: triangle primitives, POSITION, NORMAL, TEXCOORD_0 and TANGENT,
    ;; indices of any width, metallic-roughness materials with their base
    ;; color, metal-roughness, normal and emissive textures, alpha modes, and
    ;; KHR_materials_emissive_strength. Buffers and images are files named by
    ;; URIs relative to the scene's, base64 data: URIs, a GLB file's binary
    ;; chunk, or for an image a buffer view; sparse accessors, other texture
    ;; coordinate sets and cameras are not read, nor
    ;; geometry compressed by Draco or meshopt.

    ;; ---- The scene ----

    ;; The buffers and the size of them laid end to end; the images'
    ;; sources; the materials; and each primitive of the default scene
    ;; with the matrix that places it.
    (record Gltf
      ((buffers (List Buffer))
       (size I64)
       (images (List Source))
       (materials (List Material))
       (placed (List Placed))))

    ;; A buffer: where its bytes are, where it starts once the buffers are
    ;; laid end to end, each from a multiple of 4, and how many bytes the
    ;; scene reads of it.
    (record Buffer
      ((source Source)
       (start I64)
       (length I64)))

    ;; Where a buffer's or an image's bytes are: a file beside the scene,
    ;; its path the URI relative to the scene's directory; bytes the scene
    ;; holds, a data: URI's or a .glb file's binary chunk; or bytes of a
    ;; buffer, from an offset.
    (enum Source
      (File-Source ((path String)))
      (Data-Source ((bytes Bytes)))
      (View-Source ((buffer I64) (offset I64) (length I64))))

    ;; An accessor: where its first element starts in the laid-out buffers,
    ;; the bytes from one element to the next, its component type (5120 to
    ;; 5126, glTF's GL constants), whether integers are normalized, and how
    ;; many elements it has.
    (record Attribute
      ((offset I64)
       (stride I64)
       (width I64)
       (component I64)
       (normalized Bool)
       (count I64))
      (deriving Serialize Deserialize))

    ;; Its corners, from POSITION's min and max, are in the mesh's space.
    (record Primitive
      ((positions Attribute)
       (normals (Option Attribute))
       (uvs (Option Attribute))
       (tangents (Option Attribute))
       (joints (Option Attribute))
       (weights (Option Attribute))
       (indices (Option Attribute))
       (material I64)
       (low (List F64))
       (high (List F64)))
      (deriving Serialize Deserialize))

    ;; A texture is the index of its image, -1 when there is none. Alpha
    ;; is 0 for OPAQUE, 1 for MASK and 2 for BLEND.
    (enum Alpha-Mode
      (Opaque-Material)
      (Masked-Material)
      (Blended-Material)
      (deriving Serialize Deserialize))
    (define (alpha-code (mode Alpha-Mode)) (→ I64)
      (match mode ((Opaque-Material) 0) ((Masked-Material) 1) ((Blended-Material) 2)))
    (define (blended-material? (mode Alpha-Mode)) (→ Bool)
      (match mode ((Blended-Material) #t) (_ #f)))
    (record Material
      ((base-color (List F64))
       (base-texture I64)
       (metallic F64)
       (roughness F64)
       (metal-rough-texture I64)
       (occlusion-texture I64)
       (occlusion-strength F64)
       (normal-texture I64)
       (normal-scale F64)
       (emissive (List F64))
       (emissive-texture I64)
       (alpha Alpha-Mode)
       (alpha-cutoff F64)
       (double-sided Bool)
       (water Bool)
       (subsurface F64)
       (diffuse-transmission F64)
       (fiber-anisotropy F64))
      (deriving Serialize Deserialize))

    ;; A primitive, and the column-major matrix from its mesh to the world.
    (record Placed
      ((node I64)
       (primitive Primitive)
       (matrix (List F64)))
      (deriving Serialize Deserialize))

    ;; ---- Reading ----

    (effect Invalid-Gltf ((invalid-gltf (Fn String → Never))))

    (define (unreadable (why String)) (→ A) (! Invalid-Gltf) (∀ (A))
      (absurd (invalid-gltf why)))

    (define (attempt-reading (work (Fn → T ! IO Suspend Invalid-Gltf)))
      (→ (Result T String)) (! IO Suspend) (∀ (T))
      (call/cc (lambda (exit)
                 (resume exit (handle Invalid-Gltf
                                      ((invalid-gltf (lambda (why) (resume exit (Err why)))))
                                      (Ok (work)))))))

    ;; The scene in `file`, a .gltf or a .glb file, whose URIs are relative
    ;; to `base`, the URL of the directory holding it, ending in a slash.
    (define (read-gltf (file Bytes) (base String)) (→ Gltf) (! Invalid-Gltf)
      (● (read-document file base) scene))

    (record Document
      ((scene Gltf)
       (json Json)
       (accessors (Array Attribute))))
    (define (read-document (file Bytes) (base String)) (→ Document) (! Invalid-Gltf)
      (let ((chunks (file-chunks file)))
        (match (utf8->string (● chunks first))
          ((Ok text)
           (match (string->json text)
             ((Some json) (gltf-of json base (● chunks second)))
             ((None) (unreadable "the scene is not JSON"))))
          ((Err _) (unreadable "the scene is not UTF-8")))))

    (define (gltf-of (json Json) (base String) (chunk Bytes)) (→ Document) (! Invalid-Gltf)
      (refuse-compressed json)
      (let* ((buffers (list->array (buffers-of json base chunk)))
             (views (list->array (gltf-items json "bufferViews")))
             (accessors (list->array (map (lambda (accessor) (accessor-of accessor views buffers))
                                          (gltf-items json "accessors"))))
             (bounds (list->array (map accessor-bounds (gltf-items json "accessors"))))
             (meshes (list->array (map (lambda (mesh) (primitives-of mesh accessors bounds))
                                       (gltf-items json "meshes"))))
             (images (list->array (map (lambda (texture) (gltf-integer texture "source" -1))
                                       (gltf-items json "textures")))))
        (new Document (json json) (accessors accessors) (scene (new Gltf
                                                                 (buffers (array->list buffers))
                                                                 (size
                                                                  (fold-left (lambda (size buffer)
                                                                               (aligned
                                                                                (+ (● buffer start)
                                                                                   (● buffer
                                                                                      length))))
                                                                             0
                                                                             (array->list buffers)))
                                                                 (images (map (lambda (image)
                                                                                (image-source image
                                                                                              views
                                                                                              buffers
                                                                                              base))
                                                                              (gltf-items json
                                                                                          "images")))
                                                                 (materials
                                                                  (map (lambda (material)
                                                                         (material-of material
                                                                                      images))
                                                                       (gltf-items json
                                                                                   "materials")))
                                                                 (placed
                                                                  (scene-placed json meshes)))))))

    ;; Compressed geometry is in no accessor's bytes, so a scene that needs
    ;; it has nothing to draw.
    (define (refuse-compressed (json Json)) (→ Unit) (! Invalid-Gltf)
      (for-each (lambda (extension)
                  (match extension
                    ((Json-String name)
                     (when (member? name
                                    (list "KHR_draco_mesh_compression" "EXT_meshopt_compression"))
                       (unreadable (string-append "the scene needs " name ", which is not read"))))
                    (_ (unit))))
                (gltf-items json "extensionsRequired")))

    ;; The item a scene names by `index`.
    (define (gltf-ref (items (Array T)) (index I64) (kind String))
      (→ T)
      (! Invalid-Gltf)
      (∀ (T))
      (if (and (>= index 0) (< index (array-length items)))
          (array-ref items index)
          (unreadable (string-append "the scene has no " kind " " (repr index)))))

    ;; ---- Buffers and images ----

    ;; Each buffer after the one before it. A buffer without a URI is the
    ;; .glb file's binary chunk.
    (define (buffers-of (json Json) (base String) (chunk Bytes)) (→ (List Buffer))
      (reverse
       (fold-left (lambda (laid buffer)
                    (Cons (new Buffer
                            (source (match (uri-source buffer base)
                                      ((Some source) source)
                                      ((None) (Data-Source chunk))))
                            (start (match laid
                                     ((Cons last _) (aligned (+ (● last start) (● last length))))
                                     ((Nil) 0)))
                            (length (gltf-integer buffer "byteLength" 0)))
                          laid))
                  (Nil)
                  (gltf-items json "buffers"))))

    (define (aligned (size I64)) (→ I64) (* 4 (quotient (+ size 3) 4)))

    (define (uri-source (holder Json) (base String)) (→ (Option Source))
      (match (json-member holder "uri")
        ((Some (Json-String uri))
         (Some (if (string-prefix? "data:" uri)
                   (Data-Source (base64-bytes uri))
                   (File-Source (string-append base (uri-path uri))))))
        (_ (None))))

    (define (image-source (image Json) (views (Array Json)) (buffers (Array Buffer)) (base String))
      (→ Source) (! Invalid-Gltf)
      (match (json-member image "bufferView")
        ((Some (Json-Integer index))
         (let* ((view (gltf-ref views index "buffer view")) (buffer (gltf-integer view "buffer" 0)))
           (gltf-ref buffers buffer "buffer")
           (View-Source buffer
                        (gltf-integer view "byteOffset" 0)
                        (gltf-integer view "byteLength" 0))))
        (_ (match (uri-source image base)
             ((Some source) source)
             ((None) (unreadable "an image of the scene names no file"))))))

    ;; A source's bytes, from the files read and, for an image in a buffer
    ;; view, the buffers.
    (define (source-bytes (source Source)
                          (files (List (Pair String Bytes)))
                          (buffers (List Bytes)))
      (→ Bytes) (! Invalid-Gltf)
      (match source
        ((File-Source path)
         (match (assoc-ref files path)
           ((Some bytes) bytes)
           ((None) (unreadable (string-append path " was not read")))))
        ((Data-Source bytes) bytes)
        ((View-Source buffer offset length)
         (let ((bytes (list-ref buffers buffer)))
           (if (<= (+ offset length) (array-length bytes))
               (subarray bytes offset (+ offset length))
               (unreadable "an image of the scene lies outside its buffer"))))))

    ;; The bytes the scene reads of a buffer, which may be the start of a
    ;; longer file.
    (define (buffer-bytes (buffer Buffer) (files (List (Pair String Bytes))))
      (→ Bytes)
      (! Invalid-Gltf)
      (let ((bytes (source-bytes (● buffer source) files (Nil))))
        (if (< (array-length bytes) (● buffer length))
            (unreadable (string-append (match (● buffer source)
                                         ((File-Source path) path)
                                         (_ "a buffer of the scene"))
                                       " is shorter than the scene says"))
            (subarray bytes 0 (● buffer length)))))

    ;; ---- Scene accessors ----

    ;; An accessor starts where its buffer does, then its view, then
    ;; itself; a view without a stride packs its elements. One with a
    ;; view lies within its buffer; one without is read as the first
    ;; view's bytes, though glTF means zeros.
    (define (accessor-of (accessor Json) (views (Array Json)) (buffers (Array Buffer)))
      (→ Attribute) (! Invalid-Gltf)
      (let* ((view (gltf-ref views (gltf-integer accessor "bufferView" 0) "buffer view"))
             (buffer (gltf-ref buffers (gltf-integer view "buffer" 0) "buffer"))
             (component (gltf-integer accessor "componentType" 5126))
             (packed
              (* (component-size component) (element-count (gltf-text accessor "type" "SCALAR"))))
             (stride (match (gltf-integer view "byteStride" 0)
                       (0 packed)
                       (stride stride)))
             (count (gltf-integer accessor "count" 0))
             (offset (+ (gltf-integer view "byteOffset" 0) (gltf-integer accessor "byteOffset" 0))))
        (match (json-member accessor "bufferView")
          ((Some _)
           (let ((v (gltf-integer view "byteOffset" 0)) (n (gltf-integer view "byteLength" 0)))
             (unless (and (>= v 0) (>= n 0) (<= (+ v n) (● buffer length))
                          (>= offset v) (>= count 1) (>= stride packed)
                          (>= (- (+ v n) offset) packed)
                          (<= (- count 1) (quotient (- (- (+ v n) offset) packed) stride)))
               (unreadable "an accessor of the scene lies outside its buffer"))))
          ((None) (unit)))
        (new Attribute
          (offset (+ (● buffer start) offset))
          (stride stride)
          (width (element-count (gltf-text accessor "type" "SCALAR")))
          (component component)
          (normalized (bool-or accessor "normalized" #f))
          (count count))))

    (define (component-size (component I64)) (→ I64)
      (match component
        (5120 1)
        (5121 1)
        (5122 2)
        (5123 2)
        (_ 4)))

    (define (element-count (type String)) (→ I64)
      (cond ((= type "VEC2") 2)
            ((= type "VEC3") 3)
            ((= type "VEC4") 4)
            ((= type "MAT4") 16)
            (else 1)))

    ;; ---- Meshes ----

    ;; A mesh's triangle primitives; points and lines are left out.
    (define (primitives-of (mesh Json)
                           (accessors (Array Attribute))
                           (bounds (Array (Pair (List F64) (List F64)))))
      (→ (List Primitive)) (! Invalid-Gltf)
      (fold-right (lambda (primitive rest)
                    (if (= (gltf-integer primitive "mode" 4) 4)
                        (match (primitive-of primitive accessors bounds)
                          ((Some read) (Cons read rest))
                          ((None) rest))
                        rest))
                  (Nil)
                  (gltf-items mesh "primitives")))

    (define (primitive-of (primitive Json)
                          (accessors (Array Attribute))
                          (bounds (Array (Pair (List F64) (List F64)))))
      (→ (Option Primitive)) (! Invalid-Gltf)
      (let* ((attributes (member-or primitive "attributes"))
             (accessor
              (lambda ((holder Json) (name String)) (→ (Option Attribute)) (! Invalid-Gltf)
                (match (json-member holder name)
                  ((Some (Json-Integer index))
                   (Some (gltf-ref accessors index "accessor")))
                  (_ (None))))))
        (match (json-member attributes "POSITION")
          ((Some (Json-Integer position))
           (Some (new Primitive
                   (positions (gltf-ref accessors position "accessor"))
                   (normals (accessor attributes "NORMAL"))
                   (uvs (accessor attributes "TEXCOORD_0"))
                   (tangents (accessor attributes "TANGENT"))
                   (joints (accessor attributes "JOINTS_0"))
                   (weights (accessor attributes "WEIGHTS_0"))
                   (indices (accessor primitive "indices"))
                   (material (gltf-integer primitive "material" -1))
                   (low (● (array-ref bounds position) first))
                   (high (● (array-ref bounds position) second)))))
          (_ (None)))))

    ;; ---- Materials ----

    ;; A texture reference's image, -1 when it has none.
    (define (surface-weight (m Json) (key String)) (→ F64)
      (max 0.0 (min 1.0 (number-or (member-or m "extras") key 0.0))))
    (define (material-of (material Json) (images (Array I64))) (→ Material) (! Invalid-Gltf)
      (let* ((pbr (member-or material "pbrMetallicRoughness"))
             (image (lambda ((holder Json) (name String)) (→ I64) (! Invalid-Gltf)
                      (let ((texture (gltf-integer (member-or holder name) "index" -1)))
                        (if (< texture 0) -1 (gltf-ref images texture "texture")))))
             (strength (number-or (member-or (member-or material "extensions")
                                             "KHR_materials_emissive_strength")
                                  "emissiveStrength"
                                  1.0)))
        (new Material
          (base-color (gltf-numbers pbr "baseColorFactor" (list 1.0 1.0 1.0 1.0)))
          (base-texture (image pbr "baseColorTexture"))
          (metallic (number-or pbr "metallicFactor" 1.0))
          (roughness (number-or pbr "roughnessFactor" 1.0))
          (metal-rough-texture (image pbr "metallicRoughnessTexture"))
          (occlusion-texture (image material "occlusionTexture"))
          (occlusion-strength (number-or (member-or material "occlusionTexture") "strength" 1.0))
          (normal-texture (image material "normalTexture"))
          (normal-scale (number-or (member-or material "normalTexture") "scale" 1.0))
          (emissive (map (lambda (channel) (* channel strength))
                         (gltf-numbers material "emissiveFactor" (list 0.0 0.0 0.0))))
          (emissive-texture (image material "emissiveTexture"))
          (alpha (let ((mode (gltf-text material "alphaMode" "OPAQUE")))
                   (cond ((= mode "MASK") (Masked-Material))
                         ((= mode "BLEND") (Blended-Material))
                         ((= mode "OPAQUE") (Opaque-Material))
                         (else (unreadable (string-append "unknown alphaMode: " mode))))))
          (alpha-cutoff (number-or material "alphaCutoff" 0.5))
          (double-sided (bool-or material "doubleSided" #f))
          (water (bool-or (member-or material "extras") "snailWater" #f))
          (diffuse-transmission (surface-weight material "snailDiffuseTransmission"))
          (fiber-anisotropy (surface-weight material "snailFiberAnisotropy"))
          (subsurface (surface-weight material "snailSubsurface")))))

    (define default-material (→ Material) (new Material
                                            (base-color (list 1.0 1.0 1.0 1.0))
                                            (base-texture -1)
                                            (metallic 0.0)
                                            (roughness 1.0)
                                            (metal-rough-texture -1)
                                            (occlusion-texture -1)
                                            (occlusion-strength 1.0)
                                            (normal-texture -1)
                                            (normal-scale 1.0)
                                            (emissive (list 0.0 0.0 0.0))
                                            (emissive-texture -1)
                                            (alpha (Opaque-Material))
                                            (alpha-cutoff 0.5)
                                            (double-sided #f)
                                            (water #f)
                                            (subsurface 0.0)
                                            (diffuse-transmission 0.0)
                                            (fiber-anisotropy 0.0)))
    (define (scene-materials (gltf Gltf)) (→ (List Material))
      (if (null? (● gltf materials)) (list default-material) (● gltf materials)))

    ;; ---- Combining models ----

    ;; The second model's accessors, image views and material references move
    ;; into the first model's address space. Both models keep their placements.
    (define (append-gltf (a Gltf) (b Gltf)) (→ Gltf)
      (let* ((offset (● a size)) (first (length (● a buffers))) (images (length (● a images)))
             (mats-a (model-materials a)) (mats-b (model-materials b))
             (rebase (lambda ((p Placed)) (→ Placed)
                       (Placed-primitive-set p
                                             (shift-primitive (● p primitive)
                                                              offset
                                                              (length mats-a)
                                                              (length mats-b))))))
        (new Gltf (size (+ offset (● b size)))
             (buffers (append (● a buffers)
                              (map (lambda (buf) (Buffer-start-set buf (+ offset (● buf start))))
                                   (● b buffers))))
             (images (append (● a images)
                             (map (lambda (s)
                                    (match s
                                      ((View-Source i at n) (View-Source (+ first i) at n))
                                      (_ s)))
                                  (● b images))))
             (materials (append mats-a (map (lambda (m) (shift-material m images)) mats-b)))
             (placed (append (map (lambda (p)
                                    (Placed-primitive-set p
                                                          (shift-primitive (● p primitive)
                                                                           0
                                                                           0
                                                                           (length mats-a))))
                                  (● a placed))
                             (map rebase (● b placed)))))))

    ;; glTF's omitted material is a separate default, even when materials exist.
    (define (model-materials (g Gltf)) (→ (List Material))
      (if (and (not (null? (● g materials)))
               (any? (lambda (p) (< (● p primitive material) 0)) (● g placed)))
          (append (● g materials) (list default-material))
          (scene-materials g)))
    (define (drawable-materials (g Gltf)) (→ (List Material)) (model-materials g))
    (define (position-component (bytes Bytes) (a Attribute) (at I64) (axis I64))
      (→ F64)
      (! Invalid-Gltf)
      (let* ((format (● a component))
             (size (case format
                     ((5120 5121) 1)
                     ((5122 5123) 2)
                     ((5126) 4)
                     (else (unreadable "unsupported position component"))))
             (raw (uint-le bytes (+ at (* axis size)) size))
             (range (if (= size 1) 256 65536)) (signed (or (= format 5120) (= format 5122))))
        (if (= format 5126) (f32->f64 (bits->f32 (i64->i32 raw)))
            (let ((v (i64->f64 (if (and signed (>= raw (quotient range 2))) (- raw range) raw))))
              (if (● a normalized)
                  (max -1.0 (/ v (i64->f64 (- (if signed (quotient range 2) range) 1))))
                  v)))))

    ;; Read a position relative to its own buffer, or the packed buffer table.
    (define (position-at (bytes Bytes) (base I64) (a Attribute) (i I64))
      (→ (List F64))
      (! Invalid-Gltf)
      (let ((at (+ (- (● a offset) base) (* i (● a stride)))))
        (map (lambda (axis) (position-component bytes a at axis)) (list 0 1 2))))
    (define (placed-center (p Placed)) (→ (List F64))
      (transform (● p matrix) (map (lambda (pair) (* 0.5 (+ (● pair first) (● pair second))))
                                   (zip (● p primitive low) (● p primitive high)))))
    (define (shift-material (m Material) (n I64)) (→ Material)
      (let ((shift (lambda ((i I64)) (→ I64) (if (< i 0) i (+ i n)))))
        (Material-occlusion-texture-set
         (Material-emissive-texture-set
          (Material-normal-texture-set
           (Material-metal-rough-texture-set
            (Material-base-texture-set m (shift (● m base-texture)))
            (shift (● m metal-rough-texture)))
           (shift (● m normal-texture))) (shift (● m emissive-texture)))
         (shift (● m occlusion-texture)))))
    (define (shift-primitive (p Primitive) (n I64) (first I64) (count I64)) (→ Primitive)
      (let* ((at (lambda ((a Attribute)) (→ Attribute) (Attribute-offset-set a (+ n (● a offset)))))
             (maybe (lambda ((a (Option Attribute)))
                      (→ (Option Attribute))
                      (match a ((Some v) (Some (at v))) ((None) (None))))))
        (new Primitive (positions (at (● p positions))) (normals (maybe (● p normals)))
             (uvs (maybe (● p uvs)))
             (tangents (maybe (● p tangents)))
             (indices (maybe (● p indices)))
             (weights (maybe (● p weights))) (joints (maybe (● p joints)))
             (material (+ first (if (< (● p material) 0) (- count 1) (● p material))))
             (low (● p low)) (high (● p high)))))

    ;; ---- Nodes ----

    ;; Each primitive under the default scene's roots, placed by the
    ;; matrices of the nodes above it.
    (define (scene-placed (json Json) (meshes (Array (List Primitive))))
      (→ (List Placed)) (! Invalid-Gltf)
      (let* ((scenes (list->array (gltf-items json "scenes")))
             (roots (if (= (array-length scenes) 0)
                        (Nil)
                        (gltf-items (gltf-ref scenes (gltf-integer json "scene" 0) "scene")
                                    "nodes")))
             (nodes (list->array (gltf-items json "nodes"))))
        (concatenate
         (map (lambda (root) (node-placed nodes meshes (json-index root) identity 0)) roots))))

    ;; A node deeper than there are nodes is under itself.
    (define (node-placed (nodes (Array Json))
                         (meshes (Array (List Primitive)))
                         (index I64)
                         (parent (List F64))
                         (depth I64))
      (→ (List Placed)) (! Invalid-Gltf)
      (when (> depth (array-length nodes))
        (unreadable "the scene's nodes form a loop"))
      (let* ((node (gltf-ref nodes index "node"))
             (matrix (multiply parent (local-matrix node)))
             (own (match (json-member node "mesh")
                    ((Some (Json-Integer mesh))
                     (map (lambda (primitive)
                            (new Placed (node index) (primitive primitive) (matrix matrix)))
                          (gltf-ref meshes mesh "mesh")))
                    (_ (Nil)))))
        (append own
                (concatenate
                 (map (lambda (child)
                        (node-placed nodes meshes (json-index child) matrix (+ depth 1)))
                      (gltf-items node "children"))))))

    (define (accessor-bounds (accessor Json)) (→ (Pair (List F64) (List F64)))
      (Pair (gltf-numbers accessor "min" (list 0.0 0.0 0.0))
            (gltf-numbers accessor "max" (list 0.0 0.0 0.0))))

    (define (json-index (value Json)) (→ I64)
      (match value
        ((Json-Integer index) index)
        (_ 0)))

    ;; A node's `matrix`, or its translation, rotation and scale composed.
    (define (local-matrix (node Json)) (→ (List F64))
      (match (json-member node "matrix")
        ((Some _) (gltf-numbers node "matrix" identity))
        ((None)
         (trs (gltf-numbers node "translation" (list 0.0 0.0 0.0))
              (gltf-numbers node "rotation" (list 0.0 0.0 0.0 1.0))
              (gltf-numbers node "scale" (list 1.0 1.0 1.0))))))

    ;; Columns of the rotation of quaternion x, y, z, w, scaled, then the
    ;; translation.
    (define (trs (t (List F64)) (q (List F64)) (s (List F64))) (→ (List F64))
      (let ((x (list-ref q 0)) (y (list-ref q 1)) (z (list-ref q 2)) (w (list-ref q 3)))
        (concatenate (list (column (- 1.0 (* 2.0 (+ (* y y) (* z z))))
                                   (* 2.0 (+ (* x y) (* z w)))
                                   (* 2.0 (- (* x z) (* y w)))
                                   (list-ref s 0))
                           (column (* 2.0 (- (* x y) (* z w)))
                                   (- 1.0 (* 2.0 (+ (* x x) (* z z))))
                                   (* 2.0 (+ (* y z) (* x w)))
                                   (list-ref s 1))
                           (column (* 2.0 (+ (* x z) (* y w)))
                                   (* 2.0 (- (* y z) (* x w)))
                                   (- 1.0 (* 2.0 (+ (* x x) (* y y))))
                                   (list-ref s 2))
                           (list (list-ref t 0) (list-ref t 1) (list-ref t 2) 1.0)))))

    (define (column (a F64) (b F64) (c F64) (scale F64)) (→ (List F64))
      (list (* a scale) (* b scale) (* c scale) 0.0))

    (define identity
      (→ (List F64))
      (list 1.0 0.0 0.0 0.0 0.0 1.0 0.0 0.0 0.0 0.0 1.0 0.0 0.0 0.0 0.0 1.0))

    ;; Column-major: element row r of column c is at 4c + r.
    (define (multiply (a (List F64)) (b (List F64))) (→ (List F64))
      (let ((a (list->array a)) (b (list->array b)))
        (map (lambda (index)
               (let ((c (quotient index 4)) (r (remainder index 4)))
                 (fold-left (lambda (sum k)
                              (+ sum (* (array-ref a (+ (* k 4) r)) (array-ref b (+ (* c 4) k)))))
                            0.0
                            (iota 4))))
             (iota 16))))

    ;; ---- URIs ----

    ;; A relative URI as the name of the file it refers to: each %XX
    ;; escape replaced by its byte, the bytes read as UTF-8, and `./`
    ;; segments dropped. A query string's value is decoded the same way.
    (define (uri-path (uri String)) (→ String)
      (match (utf8->string (list->array (unescaped-bytes (array->list (string->utf8 uri)))))
        ((Ok text) (without-dot-segments text))
        ((Err _) uri)))

    (define (unescaped-bytes (bytes (List U8))) (→ (List U8))
      (match bytes
        ((Cons percent (Cons high (Cons low rest)))
         (match (escape (u8->i32 percent) (u8->i32 high) (u8->i32 low))
           ((Some byte) (Cons byte (unescaped-bytes rest)))
           ((None) (Cons percent (unescaped-bytes (Cons high (Cons low rest)))))))
        ((Cons byte rest) (Cons byte (unescaped-bytes rest)))
        ((Nil) (Nil))))

    (define (escape (percent I32) (high I32) (low I32)) (→ (Option U8))
      (if (= percent 37)
          (match (hex-digit high)
            ((Some h) (match (hex-digit low)
                        ((Some l) (Some (i32->u8 (+ (* 16 h) l))))
                        ((None) (None))))
            ((None) (None)))
          (None)))

    (define (hex-digit (code I32)) (→ (Option I32))
      (cond ((and (>= code 48) (<= code 57)) (Some (- code 48)))
            ((and (>= code 65) (<= code 70)) (Some (- code 55)))
            ((and (>= code 97) (<= code 102)) (Some (- code 87)))
            (else (None))))

    (define (without-dot-segments (path String)) (→ String)
      (if (string-prefix? "./" path)
          (without-dot-segments (substring path 2 (string-length path)))
          path))

    ;; A data: URI's bytes, base64 after its comma: four letters for three
    ;; bytes, the last group short by the `=` that pad it.
    (define (base64-bytes (uri String)) (→ Bytes)
      (let* ((from (match (string-index uri #\,)
                     ((Some at) (+ at 1))
                     ((None) (string-length uri))))
             (letters (list->array (filter (lambda (char) (not (= char #\=)))
                                           (string->list
                                            (substring uri from (string-length uri))))))
             (sextet (lambda ((index I64)) (→ I64) (letter-value (array-ref letters index)))))
        (array-generate (quotient (* 3 (array-length letters)) 4)
                        (lambda (index)
                          (let* ((at (* 4 (quotient index 3)))
                                 (k (remainder index 3)))
                            (i32->u8
                             (i64->i32 (remainder (+ (* (sextet (+ at k)) (expt-2 (+ 2 (* 2 k))))
                                                     (quotient (sextet (+ at (+ k 1)))
                                                               (expt-2 (- 4 (* 2 k)))))
                                                  256))))))))

    (define (letter-value (char Char)) (→ I64)
      (let ((code (char->integer char)))
        (cond ((and (>= code 65) (<= code 90)) (- code 65))
              ((and (>= code 97) (<= code 122)) (- code 71))
              ((and (>= code 48) (<= code 57)) (+ code 4))
              ((= code 43) 62)
              (else 63))))

    ;; ---- GLB ----

    ;; A scene file's JSON and its binary chunk. A .glb file is a 12-byte
    ;; header starting "glTF", then chunks of a length, a type and that
    ;; many bytes: the JSON, then the binary chunk if it has one. Any other
    ;; file is the JSON, with an empty chunk.
    (define (file-chunks (file Bytes)) (→ (Pair Bytes Bytes)) (! Invalid-Gltf)
      (if (and (>= (array-length file) 20) (= (u32 file 0) 1179937895))
          (let* ((json-end (+ 20 (u32 file 12))) (bin (+ 8 json-end)))
            (Pair (chunk file 20 json-end) (if (<= bin (array-length file))
                                               (chunk file bin (+ bin (u32 file json-end)))
                                               (make-array 0 (i32->u8 0)))))
          (Pair file (make-array 0 (i32->u8 0)))))

    (define (chunk (file Bytes) (from I64) (to I64)) (→ Bytes) (! Invalid-Gltf)
      (if (<= to (array-length file))
          (subarray file from to)
          (unreadable "the .glb file is cut short")))

    ;; ---- Bounds ----

    ;; The corners of the box around every placed primitive, from its
    ;; positions' bounds.
    (define (gltf-bounds (gltf Gltf)) (→ (Pair (List F64) (List F64)))
      (fold-left (lambda (box placed)
                   (fold-left (lambda (box corner)
                                (Pair (pairwise min (● box first) corner)
                                      (pairwise max (● box second) corner)))
                              box
                              (placed-corners placed)))
                 (Pair (list 1e30 1e30 1e30) (list -1e30 -1e30 -1e30))
                 (● gltf placed)))

    ;; An instance transform precedes each placed primitive's node transform.
    (define (gltf-transformed (g Gltf) (matrix (List F64))) (→ Gltf)
      (Gltf-placed-set g
                       (map (lambda (p) (Placed-matrix-set p (multiply matrix (● p matrix))))
                            (● g placed))))

    ;; Scale about the origin by multiplying the first three rows.
    (define (gltf-scaled (gltf Gltf) (factor F64)) (→ Gltf)
      (Gltf-placed-set gltf
                       (map (lambda (placed)
                              (Placed-matrix-set placed
                                                 (map (lambda (index)
                                                        (let ((x
                                                               (list-ref (● placed matrix) index)))
                                                          (if (< (remainder index 4) 3)
                                                              (* factor x)
                                                              x)))
                                                      (iota 16))))
                            (● gltf placed))))

    (define (pairwise (f (Fn F64 F64 → F64)) (a (List F64)) (b (List F64))) (→ (List F64))
      (map (lambda (index) (f (list-ref a index) (list-ref b index))) (iota (length a))))

    (define (placed-corners (placed Placed)) (→ (List (List F64)))
      (let ((low (● placed primitive low)) (high (● placed primitive high)))
        (map (lambda (corner)
               (transform (● placed matrix)
                          (map (lambda (axis)
                                 (if (= (remainder (quotient corner (expt-2 axis)) 2) 0)
                                     (list-ref low axis)
                                     (list-ref high axis)))
                               (iota 3))))
             (iota 8))))

    (define (expt-2 (n I64)) (→ I64) (if (= n 0) 1 (* 2 (expt-2 (- n 1)))))

    (define (transform (m (List F64)) (p (List F64))) (→ (List F64))
      (map (lambda (r)
             (+ (list-ref m (+ 12 r))
                (fold-left (lambda (sum c) (+ sum (* (list-ref m (+ (* c 4) r)) (list-ref p c))))
                           0.0
                           (iota 3))))
           (iota 3)))

    ;; ---- JSON ----

    (define (member-or (json Json) (name String)) (→ Json)
      (match (json-member json name)
        ((Some value) value)
        ((None) (Json-Object (Nil)))))

    (define (gltf-items (json Json) (name String)) (→ (List Json))
      (match (json-member json name)
        ((Some (Json-Array values)) values)
        (_ (Nil))))

    (define (gltf-integer (json Json) (name String) (default I64)) (→ I64)
      (match (json-member json name)
        ((Some (Json-Integer value)) value)
        (_ default)))

    (define (number-or (json Json) (name String) (default F64)) (→ F64)
      (match (json-member json name)
        ((Some value) (number-of value default))
        ((None) default)))

    (define (number-of (value Json) (default F64)) (→ F64)
      (match value
        ((Json-Integer value) (i64->f64 value))
        ((Json-Number value) value)
        (_ default)))

    ;; As many numbers as the default has, or the default.
    (define (gltf-numbers (json Json) (name String) (default (List F64))) (→ (List F64))
      (match (json-member json name)
        ((Some (Json-Array values))
         (if (= (length values) (length default))
             (map (lambda (value) (number-of value 0.0)) values)
             default))
        (_ default)))

    (define (gltf-text (json Json) (name String) (default String)) (→ String)
      (match (json-member json name)
        ((Some (Json-String value)) value)
        (_ default)))

    (define (bool-or (json Json) (name String) (default Bool)) (→ Bool)
      (match (json-member json name)
        ((Some (Json-Bool value)) value)
        (_ default)))

    ;; ---- Poses and skinning ----

    ;; A clip edits local transforms. The hierarchy places those transforms in
    ;; the instance, then inverse binds carry rest vertices to their posed joints.

    (define (v4 (x F32) (y F32) (z F32) (w F32)) (→ Vec4f)
      (new Vec4f (x x) (y y) (z z) (w w)))
    (define unit-matrix (→ Mat4x4f)
      (new Mat4x4f (x (v4 1.0 0.0 0.0 0.0)) (y (v4 0.0 1.0 0.0 0.0))
           (z (v4 0.0 0.0 1.0 0.0)) (w (v4 0.0 0.0 0.0 1.0))))
    (define (matrix-from (values (List F64))) (→ Mat4x4f)
      (let ((a (list->array (map f64->f32 values))))
        (let ((col (lambda ((i I64)) (→ Vec4f)
                     (v4 (array-ref a i)
                         (array-ref a (+ i 1))
                         (array-ref a (+ i 2))
                         (array-ref a (+ i 3))))))
          (new Mat4x4f (x (col 0)) (y (col 4)) (z (col 8)) (w (col 12))))))

    (define (times (a Vec4f) (k F32)) (→ Vec4f)
      (v4 (* k (● a x)) (* k (● a y)) (* k (● a z)) (* k (● a w))))
    (define (plus (a Vec4f) (b Vec4f)) (→ Vec4f)
      (v4 (+ (● a x) (● b x)) (+ (● a y) (● b y)) (+ (● a z) (● b z)) (+ (● a w) (● b w))))
    (define (dot4 (a Vec4f) (b Vec4f)) (→ F32)
      (+ (+ (* (● a x) (● b x)) (* (● a y) (● b y)))
         (+ (* (● a z) (● b z)) (* (● a w) (● b w)))))
    (define (product-column (a Mat4x4f) (v Vec4f)) (→ Vec4f)
      (plus (plus (times (● a x) (● v x)) (times (● a y) (● v y)))
            (plus (times (● a z) (● v z)) (times (● a w) (● v w)))))
    (define (matrix-product (a Mat4x4f) (b Mat4x4f)) (→ Mat4x4f)
      (new Mat4x4f (x (product-column a (● b x))) (y (product-column a (● b y)))
           (z (product-column a (● b z))) (w (product-column a (● b w)))))

    ;; ---- Local poses ----

    (record Transform
      ((translation Vec4f)
       (rotation Vec4f)
       (scale Vec4f)))
    (define (matrix-of (t Transform)) (→ Mat4x4f)
      (let* ((q (● t rotation)) (x (● q x)) (y (● q y)) (z (● q z)) (w (● q w)) (s (● t scale))
             (p (● t translation)))
        (new Mat4x4f
          (x (times (v4 (- 1.0 (* 2.0 (+ (* y y) (* z z)))) (* 2.0 (+ (* x y) (* z w)))
                        (* 2.0 (- (* x z) (* y w))) 0.0) (● s x)))
          (y (times (v4 (* 2.0 (- (* x y) (* z w))) (- 1.0 (* 2.0 (+ (* x x) (* z z))))
                        (* 2.0 (+ (* y z) (* x w))) 0.0) (● s y)))
          (z (times (v4 (* 2.0 (+ (* x z) (* y w))) (* 2.0 (- (* y z) (* x w)))
                        (- 1.0 (* 2.0 (+ (* x x) (* y y)))) 0.0) (● s z)))
          (w (v4 (● p x) (● p y) (● p z) 1.0)))))

    (record Rig-Node
      ((name String)
       (node I64)
       (parent I64)
       (fixed (Option Mat4x4f))))
    (record Joint
      ((node I64)
       (inverse-bind Mat4x4f)))
    (record Rig
      ((rest (Array Transform))
       (hierarchy (List Rig-Node))
       (joints (List Joint))))
    (enum Property (Translation) (Rotation) (Scale))
    (enum Interpolation (Stepped) (Interpolated))
    (record Track
      ((node I64)
       (property Property)
       (rule Interpolation)
       (times (Array F64))
       (values (Array Vec4f))))
    (record Clip
      ((name String)
       (duration F64)
       (tracks (List Track))))

    (define (lerp (a Vec4f) (b Vec4f) (t F32)) (→ Vec4f)
      (plus (times a (- 1.0 t)) (times b t)))
    ;; q and -q encode the same rotation. Take the short arc, with normalized
    ;; lerp near coincident keys to avoid dividing by the sine of zero.
    (define (slerp (a Vec4f) (b Vec4f) (t F32)) (→ Vec4f)
      (let* ((dot (dot4 a b)) (end (if (< dot 0.0) (times b -1.0) b)) (c (min 1.0 (abs dot))))
        (if (> c 0.9995)
            (let ((q (lerp a end t))) (times q (/ 1.0 (sqrt (dot4 q q)))))
            (let* ((angle (acos (f32->f64 c))) (part (* angle (f32->f64 t))) (size (sin angle)))
              (plus (times a (f64->f32 (/ (sin (- angle part)) size)))
                    (times end (f64->f32 (/ (sin part) size))))))))

    (define (clip-time (clip Clip) (seconds F64) (looping Bool)) (→ F64)
      (let ((d (● clip duration)))
        (if (and looping (> d 0.0))
            (- seconds (* d (floor (/ seconds d))))
            (max 0.0 (min seconds d)))))

    ;; With at least two keys, find the last one at or before t.
    (define (left-key (keys (Array F64)) (t F64) (lo I64) (hi I64)) (→ I64)
      (let ((mid (quotient (+ lo hi) 2)))
        (cond ((<= (- hi lo) 1) lo)
              ((<= (array-ref keys mid) t) (left-key keys t mid hi))
              (else (left-key keys t lo mid)))))
    (define (sample-track (track Track) (t F64)) (→ Vec4f)
      (let* ((keys (● track times)) (vs (● track values)) (end (- (array-length keys) 1)))
        (cond ((<= t (array-ref keys 0)) (array-ref vs 0))
              ((>= t (array-ref keys end)) (array-ref vs end))
              (else (let* ((i (left-key keys t 0 end)) (a (array-ref vs i)))
                      (match (● track rule)
                        ((Stepped) a)
                        ((Interpolated)
                         (let* ((start (array-ref keys i))
                                (f (f64->f32 (/ (- t start) (- (array-ref keys (+ i 1)) start)))))
                           ((match (● track property) ((Rotation) slerp) (_ lerp))
                            a (array-ref vs (+ i 1)) f)))))))))

    ;; Each track replaces one property in the current pose. A later track
    ;; for that node sees its other properties, including earlier replacements.
    (define (sample-pose (rig Rig) (clip Clip) (t F64)) (→ (Array Transform))
      (let apply-tracks ((tracks (● clip tracks)) (pose (array-copy (● rig rest))))
        (match tracks
          ((Nil) pose)
          ((Cons track rest)
           (let* ((i (● track node)) (local (array-ref pose i)) (v (sample-track track t))
                  (next (match (● track property)
                          ((Translation) (Transform-translation-set local v))
                          ((Rotation) (Transform-rotation-set local v))
                          ((Scale) (Transform-scale-set local v)))))
             (apply-tracks rest (array-set pose i next)))))))
    (define (blend-local (u Transform) (v Transform) (t F32)) (→ Transform)
      (cond ((<= t 0.0) u) ((>= t 1.0) v)
            (else (new Transform (translation (lerp (● u translation) (● v translation) t))
                       (scale (lerp (● u scale) (● v scale) t))
                       (rotation (slerp (● u rotation) (● v rotation) t))))))
    (define (blend-poses (a (Array Transform)) (b (Array Transform)) (t F32)) (→ (Array Transform))
      (cond ((<= t 0.0) a) ((>= t 1.0) b)
            (else (array-generate (array-length a)
                                  (lambda (i) (blend-local (array-ref a i) (array-ref b i) t))))))
    (define (named-node (rig Rig) (name String)) (→ (Option I64))
      (match (find (lambda (link) (= (● link name) name)) (● rig hierarchy))
        ((Some link) (Some (● link node))) (_ (None))))
    (define (named-branch (rig Rig) (name String)) (→ (List I64))
      (let walk ((links (● rig hierarchy)) (found (Nil))
                 (selected (make-array (array-length (● rig rest)) #f)))
        (match links
          ((Nil) (reverse found))
          ((Cons link rest)
           (let ((p (● link parent)) (i (● link node)))
             (if (or (= (● link name) name) (and (>= p 0) (array-ref selected p)))
                 (walk rest (Cons i found) (array-set selected i #t))
                 (walk rest found selected)))))))
    (define (blend-branch (a (Array Transform)) (b (Array Transform)) (t F32) (branch (List I64)))
      (→ (Array Transform))
      (let blend ((indices branch) (pose (array-copy a)))
        (match indices
          ((Nil) pose)
          ((Cons i rest)
           (blend rest (array-set pose i (blend-local (array-ref a i) (array-ref b i) t)))))))

    ;; ---- Skinning ----

    ;; Parents precede children, including ancestors which are not joints.
    ;; Applying the instance at each root keeps inverse binds in model space.
    (define (posed-nodes (rig Rig) (pose (Array Transform)) (instance Mat4x4f)) (→ (Array Mat4x4f))
      (let place ((links (● rig hierarchy)) (world (make-array (array-length pose) unit-matrix)))
        (match links
          ((Nil) world)
          ((Cons link rest)
           (let* ((parent (● link parent)) (i (● link node))
                  (base (if (< parent 0) instance (array-ref world parent)))
                  (local
                   (match (● link fixed) ((Some m) m) ((None) (matrix-of (array-ref pose i))))))
             (place rest (array-set world i (matrix-product base local))))))))
    (define (skin-palette (rig Rig) (world (Array Mat4x4f))) (→ (List Mat4x4f))
      (map
       (lambda (joint) (matrix-product (array-ref world (● joint node)) (● joint inverse-bind)))
       (● rig joints)))
    (define (joint-palette (rig Rig) (pose (Array Transform)) (instance Mat4x4f)) (→ (List Mat4x4f))
      (skin-palette rig (posed-nodes rig pose instance)))

    (record Influence
      ((joints Vec4i)
       (weights Vec4f))
      (deriving Pod))
    ;; A mesh instance consumes consecutive palette slots. Indices in the
    ;; mesh stay local, so the same binding can be used for several actors.
    (record Skin-Binding
      ((slots I64)
       (vertices (List Influence))))
    (define (rigid-binding (count I64)) (→ Skin-Binding)
      (unless (> count 0) (panic "invalid moving vertex range"))
      (let ((v (rigid-influence 0)))
        (new Skin-Binding (slots 1) (vertices (map (lambda (_) v) (iota count))))))
    (define (rigid-influence (slot I32)) (→ Influence)
      (new Influence (joints (new Vec4i (x slot) (y slot) (z slot) (w slot)))
           (weights (v4 1.0 0.0 0.0 0.0))))
    (define (shift-influence (influence Influence) (base I32)) (→ Influence)
      (let ((j (● influence joints)))
        (Influence-joints-set influence
                              (new Vec4i (x (+ base (● j x))) (y (+ base (● j y)))
                                   (z (+ base (● j z))) (w (+ base (● j w)))))))

    ;; ---- Skins and clips ----

    ;; Decode a glTF skin and its animation once. All mesh placements in the
    ;; returned model use raw mesh coordinates. Each skin owns a contiguous part
    ;; of the palette, and an unskinned mesh node gets one rigid palette entry.

    (record Rigged
      ((model Gltf)
       (rig Rig)
       (clips (List Clip))
       (binding Skin-Binding)))
    (define (named-clip (model Rigged) (name String)) (→ Clip) (! Invalid-Gltf)
      (match (find (lambda (c) (= (● c name) name)) (● model clips))
        ((Some c) c) ((None) (unreadable (string-append "no animation named " name)))))

    ;; ---- Animation accessors ----

    (record Data
      ((document Document)
       (bytes Bytes)
       (nodes (Array Json))))
    (define (int (json Json)) (→ I64) (! Invalid-Gltf)
      (match json ((Json-Integer i) i) (_ (unreadable "expected a node index"))))
    (define (accessor (data Data) (index I64)) (→ Attribute) (! Invalid-Gltf)
      (gltf-ref (● data document accessors) index "accessor"))
    (define (expect-floats (a Attribute) (width I64)) (→ Attribute) (! Invalid-Gltf)
      (unless (and (= (● a component) 5126) (= (● a width) width) (not (● a normalized)))
        (unreadable "wrong shape or component type for animation accessor"))
      a)
    (define (component (bytes Bytes) (a Attribute) (i I64) (k I64)) (→ F32) (! Invalid-Gltf)
      (let* ((type (● a component)) (size (match type (5121 1) (5123 2) (_ 4)))
             (at (+ (● a offset) (+ (* i (● a stride)) (* k size))))
             (byte (lambda ((n I64) (shift I32)) (→ I32)
                     (i32-shift-left (u8->i32 (array-ref bytes (+ at n))) shift)))
             (lo (byte 0 0)))
        (match type
          (5121 (i32->f32 lo))
          (5123 (i32->f32 (i32-or lo (byte 1 8))))
          (_ (let ((v (bits->f32 (i32-or (i32-or lo (byte 1 8)) (i32-or (byte 2 16) (byte 3 24))))))
               (unless (<= (abs v) 3.4028234e38) (unreadable "nonfinite animation value"))
               v)))))
    (define (value-at (bytes Bytes) (a Attribute) (i I64)) (→ Vec4f) (! Invalid-Gltf)
      (let ((v (lambda ((k I64)) (→ F32) (! Invalid-Gltf) (component bytes a i k))))
        (v4 (v 0) (v 1) (v 2) (if (= (● a width) 4) (v 3) 0.0))))
    (define (local-vector (node Json) (name String) (defaults (List F64))) (→ Vec4f)
      (let ((v (map f64->f32 (gltf-numbers node name defaults))))
        (v4 (list-ref v 0) (list-ref v 1) (list-ref v 2) (if (= (length v) 4) (list-ref v 3) 0.0))))
    (define (rotation-key (v Vec4f)) (→ Vec4f) (! Invalid-Gltf)
      (let ((n (sqrt (+ (+ (* (● v x) (● v x)) (* (● v y) (● v y)))
                        (+ (* (● v z) (● v z)) (* (● v w) (● v w)))))))
        (unless (< (abs (- n 1.0)) 0.01) (unreadable "invalid rotation quaternion"))
        (v4 (/ (● v x) n) (/ (● v y) n) (/ (● v z) n) (/ (● v w) n))))
    (define (rest-local (node Json)) (→ Transform) (! Invalid-Gltf)
      (new Transform (translation (local-vector node "translation" (list 0.0 0.0 0.0)))
           (rotation (rotation-key (local-vector node "rotation" (list 0.0 0.0 0.0 1.0))))
           (scale (local-vector node "scale" (list 1.0 1.0 1.0)))))

    (define identity-values (→ (List F64))
      (list 1.0 0.0 0.0 0.0 0.0 1.0 0.0 0.0 0.0 0.0 1.0 0.0 0.0 0.0 0.0 1.0))
    (define (fixed-matrix (node Json)) (→ (Option Mat4x4f))
      (match (json-member node "matrix")
        ((None) (None)) (_ (Some (matrix-from (gltf-numbers node "matrix" identity-values))))))

    ;; ---- Hierarchy and bind pose ----

    (define (descendants (nodes (Array Json)) (i I64) (parent I64))
      (→ (List Rig-Node))
      (! Invalid-Gltf)
      (let ((n (array-ref nodes i)))
        (Cons (new Rig-Node
                (name (gltf-text n "name" ""))
                (node i)
                (parent parent)
                (fixed (fixed-matrix n)))
              (concatenate (map (lambda (child) (descendants nodes (int child) i))
                                (gltf-items n "children"))))))
    (define (hierarchy (nodes (Array Json))) (→ (List Rig-Node)) (! Invalid-Gltf)
      (let* ((n (array-length nodes)) (ids (iota n))
             (parents (fold-left
                       (lambda (parents i)
                         (fold-left (lambda (parents child)
                                      (let ((j (int child)))
                                        (when (or (< j 0) (>= j n))
                                          (unreadable
                                           (string-append "the scene has no node " (repr j))))
                                        (match (int-table-ref parents j)
                                          ((Some _) (unreadable "a node has multiple parents"))
                                          ((None) (int-table-set parents j i)))))
                                    parents (gltf-items (array-ref nodes i) "children")))
                       (empty-int-table) ids))
             (roots (filter (lambda (i) (match (int-table-ref parents i) ((None) #t) (_ #f))) ids)))
        (let ((links (concatenate (map (lambda (i) (descendants nodes i -1)) roots))))
          (unless (= (length links) n) (unreadable "the rig's nodes form a loop"))
          links)))
    (define (skin-joints (data Data) (skin Json)) (→ (List Joint)) (! Invalid-Gltf)
      (let* ((nodes (map int (gltf-items skin "joints"))) (count (length nodes))
             (binds (match (json-member skin "inverseBindMatrices")
                      ((Some a) (Some (expect-floats (accessor data (int a)) 16)))
                      ((None) (None)))))
        (when (or (= count 0) (not (= count (length (delete-duplicates = nodes)))))
          (unreadable "invalid skin joints"))
        (map-indexed (lambda (i node)
                       (gltf-ref (● data nodes) node "joint node")
                       (new Joint (node node) (inverse-bind
                                               (match binds ((None) unit-matrix)
                                                      ((Some a)
                                                       (when (< (● a count) count)
                                                         (unreadable
                                                          "missing inverse bind matrices"))
                                                       (matrix-from (map (lambda (k)
                                                                           (f32->f64 (component
                                                                                      (● data bytes)
                                                                                      a
                                                                                      i
                                                                                      k)))
                                                                         (iota 16))))))))
                     nodes)))
    ;; Each skin's first palette slot and its exclusive limit.
    (define (skin-ranges (skins (List (List Joint)))) (→ (Array (Pair I64 I64)))
      (let loop ((todo skins) (at 0) (ranges (Nil)))
        (match todo ((Nil) (list->array (reverse ranges)))
               ((Cons joints rest) (let ((end (+ at (length joints))))
                                     (loop rest
                                           end
                                           (Cons (Pair at end) ranges)))))))
    (define (skin-id (data Data) (p Placed)) (→ I64)
      (gltf-integer (array-ref (● data nodes) (● p node)) "skin" -1))
    (define (require-attr (a (Option Attribute)) (count I64)) (→ Attribute) (! Invalid-Gltf)
      (match a
        ((Some a)
         (unless (and (= (● a width) 4) (= (● a count) count))
           (unreadable "skin attributes must be VEC4 per vertex"))
         a)
        ((None) (unreadable "a skinned primitive needs JOINTS_0 and WEIGHTS_0"))))
    (define (vertex-influence (bytes Bytes)
                              (j Attribute)
                              (w Attribute)
                              (range (Pair I64 I64))
                              (i I64))
      (→ Influence) (! Invalid-Gltf)
      (let* ((slot (lambda ((k I64)) (→ I32) (! Invalid-Gltf)
                     (let ((s (+ (● range first) (f32->i64 (component bytes j i k)))))
                       (unless (< s (● range second)) (unreadable "vertex joint outside its skin"))
                       (i64->i32 s))))
             (v (value-at bytes w i)) (total (+ (+ (● v x) (● v y)) (+ (● v z) (● v w)))))
        (unless (and (> total 0.0) (>= (min (min (● v x) (● v y)) (min (● v z) (● v w))) 0.0))
          (unreadable "invalid skin weights"))
        (new Influence (joints (new Vec4i (x (slot 0)) (y (slot 1)) (z (slot 2)) (w (slot 3))))
             (weights
              (v4 (/ (● v x) total) (/ (● v y) total) (/ (● v z) total) (/ (● v w) total))))))
    (define (skin-vertices (p Primitive) (bytes Bytes) (range (Pair I64 I64)))
      (→ (List Influence))
      (! Invalid-Gltf)
      (let* ((n (● p positions count))
             (j (require-attr (● p joints) n))
             (w (require-attr (● p weights) n)))
        (unless (and (member? (● j component) (list 5121 5123)) (not (● j normalized))
                     (or (and (= (● w component) 5126) (not (● w normalized)))
                         (and (member? (● w component) (list 5121 5123)) (● w normalized))))
          (unreadable "unsupported skin joint or weight encoding"))
        (map (lambda (i) (vertex-influence bytes j w range i)) (iota n))))

    ;; ---- Clips ----

    (define (key-times (data Data) (input I64)) (→ (Array F64)) (! Invalid-Gltf)
      (let* ((a (expect-floats (accessor data input) 1))
             (keys (array-generate (● a count)
                                   (lambda (i) (f32->f64 (component (● data bytes) a i 0))))))
        (when (< (array-ref keys 0) 0.0) (unreadable "animation starts before zero"))
        (for-each (lambda (i) (unless (< (array-ref keys i) (array-ref keys (+ i 1)))
                                (unreadable "animation key times must increase")))
                  (iota (- (● a count) 1)))
        keys))
    (define (interpolation (s Json)) (→ Interpolation) (! Invalid-Gltf)
      (let ((mode (gltf-text s "interpolation" "LINEAR")))
        (cond ((= mode "STEP") (Stepped)) ((= mode "LINEAR") (Interpolated))
              (else (unreadable (string-append "unsupported animation interpolation: " mode))))))
    (define (target-property (target Json)) (→ Property) (! Invalid-Gltf)
      (let ((path (gltf-text target "path" "")))
        (cond ((= path "translation") (Translation)) ((= path "rotation") (Rotation))
              ((= path "scale") (Scale))
              (else (unreadable "unsupported animation target")))))
    (define (key-values (data Data) (s Json) (property Property) (count I64))
      (→ (Array Vec4f))
      (! Invalid-Gltf)
      (let ((a (expect-floats (accessor data (gltf-integer s "output" -1))
                              (match property ((Rotation) 4) (_ 3)))))
        (unless (= count (● a count)) (unreadable "animation key and value counts differ"))
        (array-generate count (lambda (i) (let ((v (value-at (● data bytes) a i)))
                                            (match property
                                              ((Rotation) (rotation-key v))
                                              (_ v)))))))
    (define (track-of (data Data) (samplers (Array Json)) (channel Json))
      (→ Track)
      (! Invalid-Gltf)
      (let* ((target (match (json-member channel "target")
                       ((Some v) v)
                       ((None) (unreadable "missing animation target"))))
             (node (gltf-integer target "node" -1))
             (n (gltf-ref (● data nodes) node "animation node"))
             (s (gltf-ref samplers (gltf-integer channel "sampler" -1) "animation sampler"))
             (property (target-property target))
             (rule (interpolation s))
             (times (key-times data (gltf-integer s "input" -1))))
        (match (json-member n "matrix")
          ((Some _) (unreadable "an animated node cannot specify a matrix"))
          (_ (unit)))
        (new Track (node node) (property property) (times times) (rule rule)
             (values (key-values data s property (array-length times))))))
    (define (distinct-targets? (tracks (List Track)) (nodes I64)) (→ Bool)
      (let check ((tracks tracks) (seen (make-array (* 3 nodes) #f)))
        (match tracks
          ((Nil) #t)
          ((Cons track rest)
           (let* ((property (match (● track property) ((Translation) 0) ((Rotation) 1) ((Scale) 2)))
                  (k (+ (* 3 (● track node)) property)))
             (if (array-ref seen k) #f (check rest (array-set seen k #t))))))))
    (define (clip-of (data Data) (animation Json)) (→ Clip) (! Invalid-Gltf)
      (let* ((samplers (list->array (gltf-items animation "samplers")))
             (tracks (map (lambda (channel) (track-of data samplers channel))
                          (gltf-items animation "channels"))))
        (unless (distinct-targets? tracks (array-length (● data nodes)))
          (unreadable "repeated animation target"))
        (new Clip (name (gltf-text animation "name" ""))
             (duration (fold-left (lambda (d track) (let ((keys (● track times)))
                                                      (max d
                                                           (array-ref keys
                                                                      (- (array-length keys) 1)))))
                                  0.0
                                  tracks))
             (tracks tracks))))

    ;; ---- Assembly ----

    (define (supported-layout! (json Json)) (→ Unit) (! Invalid-Gltf)
      (for-each (lambda (a)
                  (match (json-member a "sparse")
                    ((Some _) (unreadable "sparse animation accessors are unsupported"))
                    (_ (unit)))
                  (when (< (gltf-integer a "bufferView" -1) 0)
                    (unreadable "animation accessors need a buffer view")))
                (gltf-items json "accessors"))
      (for-each (lambda (mesh)
                  (for-each (lambda (p) (match (json-member p "attributes")
                                          ((Some attrs)
                                           (when (or (>= (gltf-integer attrs "JOINTS_1" -1) 0)
                                                     (>= (gltf-integer attrs "WEIGHTS_1" -1) 0))
                                             (unreadable
                                              "more than four vertex influences are unsupported")))
                                          (_ (unit))))
                            (gltf-items mesh "primitives"))) (gltf-items json "meshes")))
    (define (load-buffers (buffers (List Buffer))
                          (read (Fn (List String) → (List Bytes) ! IO Suspend Invalid-Gltf)))
      (→ (List Bytes)) (! IO Suspend Invalid-Gltf)
      (let* ((paths (concatenate
                     (map (lambda (b) (match (● b source) ((File-Source p) (list p)) (_ (Nil))))
                          buffers)))
             (files (zip paths (read paths))))
        (map (lambda (b) (buffer-bytes b files)) buffers)))

    ;; Align each buffer at its declared offset. The gaps in the fresh
    ;; array remain zero, as they do in the GPU upload.
    (define (assemble-buffers (size I64) (loaded (List (Pair Buffer Bytes)))) (→ Bytes)
      (let fill ((parts loaded) (bytes (make-array size (i32->u8 0))))
        (match parts
          ((Nil) bytes)
          ((Cons (Pair buffer source) rest)
           (fill rest (array-replace-range bytes (● buffer start) source 0 (● buffer length)))))))

    ;; Keep resolved sources for geometry upload. The CPU reads the same byte
    ;; offsets as the GPU, including the alignment gaps between buffers.
    (define (read-rigged-gltf (file Bytes)
                              (base String)
                              (read (Fn (List String) → (List Bytes) ! IO Suspend Invalid-Gltf)))
      (→ Rigged) (! IO Suspend Invalid-Gltf)
      (let* ((doc (read-document file base)) (g (● doc scene)) (json (● doc json)))
        (supported-layout! json)
        (let* ((loaded (zip (● g buffers) (load-buffers (● g buffers) read)))
               (bytes (assemble-buffers (● g size) loaded))
               (buffers (map (lambda (pair) (Buffer-source-set (● pair first)
                                                               (Data-Source (● pair second))))
                             loaded))
               (data (new Data
                       (document doc)
                       (bytes bytes)
                       (nodes (list->array (gltf-items json "nodes"))))))
          (rigged-model data (Gltf-buffers-set g buffers)))))

    (define (placement-influences (d Data) (p Placed) (ranges (Array (Pair I64 I64)))
                                  (rigid (List I64)) (first I64))
      (→ (List Influence))
      (! Invalid-Gltf)
      (let ((s (skin-id d p)) (prim (● p primitive)))
        (if (>= s 0)
            (skin-vertices prim (● d bytes) (gltf-ref ranges s "skin"))
            (match (list-index (lambda (n) (= n (● p node))) rigid)
              ((Some k)
               (let ((v (rigid-influence (i64->i32 (+ first k)))))
                 (map (lambda (_) v) (iota (● prim positions count)))))
              ((None) (panic "missing rigid mesh node"))))))
    (define (rigged-model (d Data) (g Gltf)) (→ Rigged) (! Invalid-Gltf)
      (let* ((json (● d document json)) (nodes (● d nodes)) (placed (● g placed))
             (skins (map (lambda (s) (skin-joints d s)) (gltf-items json "skins")))
             (ranges (skin-ranges skins)) (joints (concatenate skins)) (first (length joints))
             (rigid (delete-duplicates =
                                       (map (lambda (p) (● p node))
                                            (filter (lambda (p) (< (skin-id d p) 0)) placed))))
             (attachments (map (lambda (n) (new Joint (node n) (inverse-bind unit-matrix))) rigid)))
        (new Rigged
          (rig (new Rig
                 (rest (array-map rest-local nodes))
                 (hierarchy (hierarchy nodes))
                 (joints (append joints attachments))))
          (clips (map (lambda (a) (clip-of d a)) (gltf-items json "animations")))
          (model
           (Gltf-placed-set g (map (lambda (p) (Placed-matrix-set p identity-values)) placed)))
          (binding (new Skin-Binding (slots (+ first (length attachments)))
                        (vertices (concatenate
                                   (map (lambda (p) (placement-influences d p ranges rigid first))
                                        placed))))))))

    ;; ---- Unit shapes ----

    ;; The unit shapes low-poly scenes are built from, and each as a glTF
    ;; primitive the forward renderer draws: a shape's own vertices, so its
    ;; faces shade flat, then its triangles' indices.
    ;;
    ;;   (create-mesh! r (shape-gltf (Box) materials 0) (lambda (_) (Nil)) (None) (None))

    ;; ---- Shapes ----

    ;; Each stands on y = 0 within the unit cell around the origin: a box,
    ;; a square pyramid, a hexagonal prism, a sphere, a flat tile, a
    ;; tetrahedron and an octahedron.
    (enum Mesh
      (Box)
      (Pyramid)
      (Prism)
      (Sphere)
      (Tile)
      (Tetrahedron)
      (Octahedron)
      (deriving Serialize Deserialize))

    (define all-meshes (→ (List Mesh))
      (list (Box) (Pyramid) (Prism) (Sphere) (Tile) (Tetrahedron) (Octahedron)))

    (define (mesh-index (mesh Mesh)) (→ I64)
      (match mesh
        ((Box) 0)
        ((Pyramid) 1)
        ((Prism) 2)
        ((Sphere) 3)
        ((Tile) 4)
        ((Tetrahedron) 5)
        ((Octahedron) 6)))

    ;; ---- Geometry ----

    ;; Faces have their own vertices, so shading stays flat; texture
    ;; coordinates project the unit cell onto a face's main plane, top up on
    ;; upright faces.
    (record Mesh-Vertex
      ((position Vec3f)
       (normal Vec3f)
       (uv Vec2f))
      (deriving Pod))

    ;; A shape's vertices and the triangles over them.
    (record Geometry
      ((vertices (List Mesh-Vertex))
       (indices (List I32))))

    (define (point (x F64) (y F64) (z F64)) (→ Vec3f)
      (new Vec3f (x (f64->f32 x)) (y (f64->f32 y)) (z (f64->f32 z))))

    (define (minus (a Vec3f) (b Vec3f)) (→ Vec3f)
      (new Vec3f (x (- (● a x) (● b x))) (y (- (● a y) (● b y))) (z (- (● a z) (● b z)))))

    (define (cross (a Vec3f) (b Vec3f)) (→ Vec3f)
      (new Vec3f
        (x (- (* (● a y) (● b z)) (* (● a z) (● b y))))
        (y (- (* (● a z) (● b x)) (* (● a x) (● b z))))
        (z (- (* (● a x) (● b y)) (* (● a y) (● b x))))))

    ;; A convex face as a fan of triangles, its normal from its first three
    ;; corners.
    (define (face (corners (List Vec3f))) (→ Geometry)
      (let* ((a (list-ref corners 0))
             (normal (cross (minus (list-ref corners 1) a) (minus (list-ref corners 2) a))))
        (new Geometry
          (vertices (map (lambda (corner)
                           (new Mesh-Vertex
                             (position corner)
                             (normal normal)
                             (uv (projected normal corner))))
                         corners))
          (indices (concatenate (map (lambda (i) (list 0 (i64->i32 i) (i64->i32 (+ i 1))))
                                     (list-drop (iota (- (length corners) 1)) 1)))))))

    (define (projected (normal Vec3f) (corner Vec3f)) (→ Vec2f)
      (let ((nx (abs (● normal x))) (ny (abs (● normal y))) (nz (abs (● normal z))))
        (cond
         ((and (>= ny nx) (>= ny nz)) (new Vec2f (x (+ (● corner x) 0.5)) (y (+ (● corner z) 0.5))))
         ((>= nx nz) (new Vec2f (x (+ (● corner z) 0.5)) (y (- 1.0 (● corner y)))))
         (else (new Vec2f (x (+ (● corner x) 0.5)) (y (- 1.0 (● corner y))))))))

    ;; Faces joined into one shape, each face's indices moved past those
    ;; before it.
    (define (joined (faces (List Geometry))) (→ Geometry)
      (fold-left (lambda (shape next)
                   (let ((base (i64->i32 (length (● shape vertices)))))
                     (new Geometry
                       (vertices (append (● shape vertices) (● next vertices)))
                       (indices (append (● shape indices)
                                        (map (lambda (i) (+ i base)) (● next indices)))))))
                 (new Geometry (vertices (Nil)) (indices (Nil)))
                 faces))

    ;; A prism or pyramid of `sides` around y. A square's corners lie on a
    ;; larger circle, so a box spans the unit cell.
    (define (prism (sides I64) (top? Bool)) (→ Geometry)
      (let* ((radius (if (= sides 4) 0.70710678 0.5))
             (ring (lambda (y)
                     (map (lambda (i)
                            (let ((angle (/ (* (* 2.0 pi) (+ (i64->f64 i) 0.5)) (i64->f64 sides))))
                              (point (* radius (cos angle)) y (* radius (sin angle)))))
                          (iota sides))))
             (bottom (ring 0.0))
             (upper (ring 1.0))
             (around (map (lambda (i)
                            (let ((j (modulo (+ i 1) sides)))
                              (face (if top?
                                        (list (list-ref bottom i)
                                              (list-ref upper i)
                                              (list-ref upper j)
                                              (list-ref bottom j))
                                        (list (list-ref bottom i)
                                              (point 0.0 1.0 0.0)
                                              (list-ref bottom j))))))
                          (iota sides))))
        (joined (append around
                        (Cons (face bottom) (if top? (list (face (reverse upper))) (Nil)))))))

    (define (sphere) (→ Geometry)
      (let ((at (lambda (row column)
                  (let ((phi (/ (* pi (i64->f64 row)) 6.0))
                        (theta (/ (* (* 2.0 pi) (i64->f64 column)) 10.0)))
                    (point (* (* 0.5 (sin phi)) (cos theta))
                           (+ 0.5 (* 0.5 (cos phi)))
                           (* (* 0.5 (sin phi)) (sin theta)))))))
        (joined (concatenate
                 (map (lambda (row)
                        (map (lambda (column)
                               (face (distinct (list (at row column)
                                                     (at row (+ column 1))
                                                     (at (+ row 1) (+ column 1))
                                                     (at (+ row 1) column)))))
                             (iota 10)))
                      (iota 6))))))

    ;; A pole's quad has two corners at the pole: its face is a triangle.
    (define (distinct (corners (List Vec3f))) (→ (List Vec3f))
      (fold-left (lambda (kept corner)
                   (if (any? (lambda (other) (near? other corner)) kept)
                       kept
                       (append kept (list corner))))
                 (Nil)
                 corners))

    (define (near? (a Vec3f) (b Vec3f)) (→ Bool)
      (let ((d (minus a b)))
        (< (+ (+ (abs (● d x)) (abs (● d y))) (abs (● d z))) 0.000001)))

    ;; Triangular faces over corners, wound so their normals face outward.
    (define (solid (corners (List Vec3f)) (faces (List (List I64)))) (→ Geometry)
      (joined
       (map (lambda (corner-indices) (face (map (lambda (i) (list-ref corners i)) corner-indices)))
            faces)))

    (define (geometry (mesh Mesh)) (→ Geometry)
      (match mesh
        ((Box) (prism 4 #t))
        ((Pyramid) (prism 4 #f))
        ((Prism) (prism 6 #t))
        ((Sphere) (sphere))
        ((Tile)
         (face (list (point -0.5 0.0 -0.5)
                     (point -0.5 0.0 0.5)
                     (point 0.5 0.0 0.5)
                     (point 0.5 0.0 -0.5))))
        ((Tetrahedron)
         (solid (list (point 0.0 1.0 0.0)
                      (point 0.5 0.0 0.0)
                      (point -0.25 0.0 0.433)
                      (point -0.25 0.0 -0.433))
                (list (list 0 2 1) (list 0 3 2) (list 0 1 3) (list 1 2 3))))
        ((Octahedron)
         (solid (list (point 0.0 1.0 0.0)
                      (point 0.5 0.5 0.0)
                      (point 0.0 0.5 0.5)
                      (point -0.5 0.5 0.0)
                      (point 0.0 0.5 -0.5)
                      (point 0.0 0.0 0.0))
                (list (list 0 2 1)
                      (list 0 3 2)
                      (list 0 4 3)
                      (list 0 1 4)
                      (list 5 1 2)
                      (list 5 2 3)
                      (list 5 3 4)
                      (list 5 4 1))))))


    ;; ---- As glTF ----

    (define vertex-shape (→ (Shape Mesh-Vertex)) (shape))
    (define index-shape (→ (Shape I32)) (shape))

    (define (attribute (at I64) (step I64) (width I64) (component I64) (count I64)) (→ Attribute)
      (new Attribute
        (offset at)
        (stride step)
        (width width)
        (component component)
        (normalized #f)
        (count count)))

    ;; A shape's vertices then its indices, placed from `start` in a glTF's
    ;; buffer, and the primitive that draws them with material `material`.
    (record Shape-Data
      ((bytes Bytes)
       (primitive Primitive)))

    (define (shape-data (mesh Mesh) (start I64) (material I64)) (→ Shape-Data)
      (let* ((g (geometry mesh))
             (v (pack vertex-shape (● g vertices)))
             (n (length (● g vertices)))
             (normals (● (list-ref (● vertex-shape layout fields) 1) offset)))
        (new Shape-Data
          (bytes (array-append v (pack index-shape (● g indices))))
          (primitive (new Primitive
                       (positions (attribute start (stride vertex-shape) 3 5126 n))
                       (normals (Some (attribute (+ start normals) (stride vertex-shape) 3 5126 n)))
                       (uvs (None))
                       (tangents (None))
                       (joints (None))
                       (weights (None))
                       (indices (Some (attribute (+ start (array-length v))
                                                 4
                                                 1
                                                 5125
                                                 (length (● g indices)))))
                       (material material)
                       (low (list -0.5 0.0 -0.5))
                       (high (list 0.5 1.0 0.5)))))))

    ;; A glTF of the shape alone, drawn with `materials`' `material`.
    (define (shape-gltf (mesh Mesh) (materials (List Material)) (material I64)) (→ Gltf)
      (let ((d (shape-data mesh 0 material)))
        (new Gltf
          (buffers (list (new Buffer (source (Data-Source (● d bytes))) (start 0)
                              (length (array-length (● d bytes))))))
          (size (array-length (● d bytes)))
          (images (Nil))
          (materials materials)
          (placed (list (new Placed
                          (node -1)
                          (matrix
                           (list 1.0 0.0 0.0 0.0 0.0 1.0 0.0 0.0 0.0 0.0 1.0 0.0 0.0 0.0 0.0 1.0))
                          (primitive (● d primitive))))))))

    ;; ---- Scene graphs ----

    ;; A scene graph of glTF models, each placed by its groups' transforms,
    ;; which `scene-geometry` flattens into one glTF in world coordinates; and
    ;; where a tool's sky comes from.

    ;; glTF supplies geometry and materials. A group's local transform places its children.
    (enum Scene-Node
      (Model-Node ((asset String)))
      (Group-Node ((transform Mat4x4f) (children (List Scene-Node))))
      (deriving Serialize Deserialize))

    (define (placements (node Scene-Node) (world Mat4x4f)) (→ (List (Pair String Mat4x4f)))
      (match node
        ((Model-Node asset) (list (Pair asset world)))
        ((Group-Node local children)
         (let ((parent (matrix-product world local)))
           (concatenate (map (lambda (child) (placements child parent)) children))))))
    (define (columns (m Mat4x4f)) (→ (List F64))
      (concatenate (map (lambda ((v Vec4f)) (→ (List F64))
                          (map f32->f64 (list (● v x) (● v y) (● v z) (● v w))))
                        (list (● m x) (● m y) (● m z) (● m w)))))
    ;; Read each referenced asset once. Repeated placements share its buffers and materials.
    (define (scene-geometry (node Scene-Node) (load (Fn String → Gltf ! IO Suspend Invalid-Gltf)))
      (→ Gltf)
      (! IO Suspend Invalid-Gltf)
      (match node
        ((Model-Node path) (load path))
        (_
         (let* ((items (placements node unit-matrix))
                (assets (delete-duplicates = (map (lambda (p) (● p first)) items)))
                (models (map (lambda (asset)
                               (let* ((g (load asset))
                                      (copies
                                       (filter (lambda (p) (= asset (● p first))) items)))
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
      (deriving Serialize Deserialize))

    ))
