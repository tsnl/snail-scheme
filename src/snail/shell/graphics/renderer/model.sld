;; A mesh as a trace records it: the glTF's accessors, materials and
;; placements beside its exact buffer bytes and images, and its skin, so a
;; renderer on another device makes the same mesh from the command alone.
(define-library (snail shell graphics renderer model)
  (export MeshSource mesh-command restore-mesh)
  (import
   (snail core base)
   (snail shell json)
   (snail shell wire)
   (snail shell graphics api-trace)
   (snail shell graphics gltf)
   (snail shell graphics forward scene))
  (begin
    ;; What a mesh is made from: the glTF and its buffers, and its skin.
    (record MeshSource
      ((gltf Gltf)
       (buffers (List Bytes))
       (skin (Option SkinLayout))))
    (record BufferLayout
      ((start I64)
       (length I64)) (deriving Serialize Deserialize))
    (record MeshLayout
      ((buffers (List BufferLayout))
       (size I64)
       (images (List ImageSource))
       (materials (List Material))
       (placements (List Placed))
       (skin-joints I64)
       (skin-vertices I64))
      (deriving Serialize Deserialize))
    (enum ImageSource
      (ImageBlock ((index I64)))
      (BufferImage ((buffer I64) (offset I64) (size I64)))
      (deriving Serialize Deserialize))

    ;; Buffer-view images already live in one of the vertex or index payloads.
    (define (image-sources (images (List Source))
                           (files (List (Pair String Bytes)))
                           (buffers (List Bytes)))
      (→ (Pair (List ImageSource) (List Bytes)))
      (let loop ((left images) (index (+ 1 (length buffers))) (sources (Nil)) (extra (Nil)))
        (match left
          ((Nil) (new Pair (first (reverse sources)) (second (reverse extra))))
          ((Cons im rest)
           (match im
             ((ViewSource n at size) (loop rest index (Cons (BufferImage n at size) sources) extra))
             (_ (loop rest (+ index 1) (Cons (ImageBlock index) sources)
                      (Cons (source-bytes im files buffers) extra))))))))

    ;; `shares` names the mesh whose palette the new one draws with, or -1.
    (define (mesh-command (id I64)
                          (shares I64)
                          (source MeshSource)
                          (files (List (Pair String Bytes))))
      (→ ApiCommand)
      (let* ((g (● source gltf)) (buffers (● source buffers)) (skin (● source skin))
             (images (image-sources (● g images) files buffers))
             (layout (new MeshLayout
                       (size (● g size))
                       (buffers (map (lambda (b)
                                       (new BufferLayout (start (● b start)) (length (● b length))))
                                     (● g buffers)))
                       (images (● images first))
                       (materials (● g materials))
                       (placements (● g placed))
                       (skin-joints (match skin ((Some s) (● s joints)) (_ 0)))
                       (skin-vertices (match skin ((Some s) (● s vertices)) (_ 0))))))
        (new ApiCommand
          (op "createMesh")
          (args (trace-object (list (trace-field "id" (JsonInteger id))
                                    (trace-field "shares" (JsonInteger shares)))))
          (blocks (Cons (serialize layout)
                        (append buffers
                                (append (● images second)
                                        (match skin ((Some s) (list (● s bytes))) (_ (Nil))))))))))

    (define (restore-mesh (cmd ApiCommand)) (→ MeshSource)
      (let ((layout (ann (command-value cmd 0) MeshLayout)))
        (unless (> (length (● cmd blocks)) (length (● layout buffers)))
          (panic "missing renderer mesh buffers"))
        (let* ((raw (take (list-tail (● cmd blocks) 1) (length (● layout buffers))))
               (buffers (map (lambda (pair)
                               (let ((b (● pair first)) (bytes (● pair second)))
                                 (unless (and (>= (● b start) 0)
                                              (= (● b length) (array-length bytes))
                                              (<= (+ (● b start) (● b length)) (● layout size)))
                                   (panic "invalid renderer mesh buffer"))
                                 (new Buffer (source (DataSource bytes)) (start (● b start))
                                      (length (● b length)))))
                             (zip (● layout buffers) raw)))
               (images (map (lambda (im)
                              (match im
                                ((ImageBlock n) (DataSource (command-block cmd n)))
                                ((BufferImage n at size) (ViewSource n at size))))
                            (● layout images))))
          (new MeshSource
            (gltf (new Gltf (buffers buffers) (size (● layout size)) (images images)
                       (materials (● layout materials)) (placed (● layout placements))))
            (buffers raw)
            (skin (if (= (● layout skin-joints) 0)
                      (None)
                      (Some (new SkinLayout
                              (bytes (command-block cmd (- (length (● cmd blocks)) 1)))
                              (joints (● layout skin-joints))
                              (vertices (● layout skin-vertices))))))))))))
