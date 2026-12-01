;; Lowering a tensor graph to plain WebGPU objects, explicitly and once:
;; a buffer for each port the program needs, a compute pipeline and bind
;; group for each dispatch, and the order to run them in. Everything it
;; makes is the caller's: a `Program` lists its steps, each with its WGSL
;; text, pipeline, bind group and workgroups, and every buffer it made, by
;; use and size. The caller encodes the steps into a compute pass of its
;; own, or lets `run-program` do that in a pass by itself, as often as it
;; likes, with nothing built again; and releases the program when done.
;;
;;   (let ((program (lower gpu "fit" (list loss) (list (Pair w w'))))) ...)
;;   (write-param gpu program "x" bytes)   ; a param's elements, 32-bit words
;;   (run-program gpu program)             ; every sink computed, then w := w'
;;   (read-sink gpu program 0)             ; the loss's bytes
;;
;; A program has sinks, views it computes for reading back, and updates,
;; pairs of a param and the value it takes once everything else ran, so a
;; step of training reads the params it started with and leaves the next.
;;
;; Each node is a kernel generated for it, whose shapes, pitches and
;; offsets are literals, so two nodes computing alike share a pipeline. A
;; `Fill` argument of a generated kernel is a literal too and has no
;; buffer. A port's buffer returns to a pool once the last node reading it
;; ran, for a later port it holds, bound at that port's size; params,
;; constants, sinks and updates keep theirs. Sorts and scans run on
;; (snail shell graphics kernel), and a custom node's kernels run as
;; written, on zeroed ports.
;;
;; A caller may give buffers of its own (`lower-with`): a param's, which
;; the program reads and writes in place of making one, and scratch to
;; start the pool with. Programs that take turns on one set of params, as
;; a training step and densification do, are lowered with what the first
;; one has (`given-by`). A host grows a program through a stash of its
;; params, and `profile-program` times each step alone.
;;
;; Before lowering, `fuse-program` rewrites a program's graph so that a
;; map takes in the maps that feed it and one kernel computes them all
;; ("Fusing maps").
(define-library (snail shell tensor lower)
  (export
   Program
   Step
   Dispatch
   Sorting
   Scanning
   Binding
   Sink
   Made
   Given
   lower
   lower-with
   nothing-given
   default-sweep
   Given-sweep-set
   Given-candidate-set
   given-by
   bound
   encode-steps
   run-program
   write-param
   read-param
   read-sink
   param-buffer
   sink-buffer
   Stash
   stash-params
   unstash-params
   profile-program
   program-memory
   release-program
   fuse
   fuse-program)
  (import
   (snail core base)
   (snail core table)
   (only (snail shell gpu)
         Gpu
         submit-timed
         elapsed-seconds
         Gpu-Buffer
         Gpu-Shader-Module
         Gpu-Compute-Pipeline
         Gpu-Bind-Group
         Gpu-Compute-Pass
         Gpu-Command-Encoder
         Gpu-Query-Set
         Gpu-Object
         Buffer-Object
         Module-Object
         Compute-Pipeline-Object
         Bind-Group-Object
         Query-Set-Object
         Compute-Pipeline
         Buffer-Descriptor
         Query-Set-Descriptor
         Timestamp-Writes
         Map-Read
         Copy-Src
         Copy-Dst
         Storage
         Shader-Module-Descriptor
         Compute-Pipeline-Descriptor
         Buffer-Entry
         gpu-handle-id
         Bind-Group-Descriptor
         begin-compute-pass
         begin-timed-compute-pass
         copy-buffer-to-buffer
         create-bind-group
         create-buffer
         create-command-encoder
         create-compute-pipeline
         create-query-set
         create-shader-module
         destroy
         device-features
         dispatch-workgroups
         end-compute-pass
         finish
         read-buffer
         set-compute-bind-group
         set-compute-pipeline
         storage-binding-size
         submit
         write-buffer)
   (snail shell graphics kernel)
   (snail shell tensor))
  (begin

    ;; ---- Lowering ----

    ;; Lowering a tensor graph to plain WebGPU objects, explicitly and once:
    ;; a buffer for each port the program needs, a compute pipeline and bind
    ;; group for each dispatch, and the order to run them in. Everything it
    ;; makes is the caller's: a `Program` lists its steps, each with its WGSL
    ;; text, pipeline, bind group and workgroups, and every buffer it made, by
    ;; use and size. The caller encodes the steps into a compute pass of its
    ;; own, or lets `run-program` do that in a pass by itself, as often as it
    ;; likes, with nothing built again; and releases the program when done.
    ;;
    ;;   (let ((program (lower gpu "fit" (list loss) (list (Pair w w'))))) ...)
    ;;   (write-param gpu program "x" bytes)   ; a param's elements, 32-bit words
    ;;   (run-program gpu program)             ; every sink computed, then w := w'
    ;;   (read-sink gpu program 0)             ; the loss's bytes
    ;;
    ;; A program has sinks, views it computes for reading back, and updates,
    ;; pairs of a param and the value it takes once everything else ran, so a
    ;; step of training reads the params it started with and leaves the next.
    ;;
    ;; Each node is a kernel generated for it, whose shapes, pitches and
    ;; offsets are literals, so two nodes computing alike share a pipeline. A
    ;; `Fill` argument of a generated kernel is a literal too and has no
    ;; buffer. A port's buffer returns to a pool once the last node reading it
    ;; ran, for a later port it holds, bound at that port's size; params,
    ;; constants, sinks and updates keep theirs. Sorts and scans run on
    ;; (snail shell graphics kernel), and a custom node's kernels run as
    ;; written, on zeroed ports.
    ;;
    ;; A caller may give buffers of its own (`lower-with`): a param's, which
    ;; the program reads and writes in place of making one, and scratch to
    ;; start the pool with. Programs that take turns on one set of params, as
    ;; a training step and densification do, are lowered with what the first
    ;; one has (`given-by`). A host grows a program through a stash of its
    ;; params, and `profile-program` times each step alone.

    ;; ---- Programs ----

    ;; One thing a program does in its pass: a dispatch of a pipeline over
    ;; a bind group, in rows of workgroups, or a sort or a scan in place. A
    ;; dispatch keeps its kernel's code and entry, which name it in a
    ;; profile.
    (enum Step
      (Dispatch ((pipeline Gpu-Compute-Pipeline)
                 (group Gpu-Bind-Group)
                 (x I64)
                 (y I64)
                 (code String)
                 (entry String)))
      (Sorting ((sorter Sorter)))
      (Scanning ((scan Scan))))

    ;; A param: its buffer and what it holds.
    (record Binding
      ((buffer Gpu-Buffer)
       (port Port)))

    ;; A sink: its dense buffer, and one the host can map to read it.
    (record Sink
      ((buffer Gpu-Buffer)
       (readback Gpu-Buffer)
       (size I64)))

    ;; A buffer the program made, and so releases: what it is for, "param",
    ;; "constant", "scratch", "sink" or "readback", and its size in bytes.
    (record Made
      ((use String)
       (size I64)
       (buffer Gpu-Buffer)))

    ;; What a caller gives a program: buffers for params by name, which the
    ;; caller keeps; free scratch buffers by size in bytes, which hold
    ;; nothing between runs; how many times a sweep runs each kernel it
    ;; times when it chooses among a node's candidate kernels, 0 for no
    ;; sweep; and, in place of a sweep, the candidate every such node
    ;; takes, by its place among them, as a test of each takes it (Sweeps).
    (record Given
      ((params (Table Binding))
       (scratch (Table (List Gpu-Buffer)))
       (sweep I64)
       (candidate (Option I64))))

    ;; A program's steps, params and sinks; its scratch, the pool's free
    ;; buffers by size once it is lowered; every buffer it made; and every
    ;; object it made, to release.
    (record Program
      ((steps (List Step))
       (params (Table Binding))
       (sinks (List Sink))
       (scratch (Table (List Gpu-Buffer)))
       (made (List Made))
       (objects (List Gpu-Object))
       (sweep I64)
       (candidate (Option I64))))

    ;; What lowering has made so far: every port's buffer by node key and
    ;; port, the pool of free buffers by size in bytes, each pooled
    ;; buffer's size and the bytes it holds now, by its id (Buffers),
    ;; pipelines by their
    ;; code and entry, the steps in reverse, the params, those given, and
    ;; everything to release; whether the pool began with given scratch;
    ;; the ports that write an update into its param's buffer, with the
    ;; param (In place); the sweep's runs, and the candidate a sweep chose
    ;; for each kind of node it has timed (Sweeps).
    (record Build
      ((label String)
       (buffers (Table Gpu-Buffer))
       (pool (Table (List Gpu-Buffer)))
       (capacities (Table I64))
       (holding (Table I64))
       (pipelines (Table Gpu-Compute-Pipeline))
       (steps (List Step))
       (params (Table Binding))
       (given (Table Binding))
       (objects (List Gpu-Object))
       (made (List Made))
       (borrowing Bool)
       (in-place (Table View))
       (sweep I64)
       (candidate (Option I64))
       (swept (Table Blocking))))

    ;; ---- Lowering ----

    (define (lower (gpu G) (label String) (sinks (List View)) (updates (List (Pair View View))))
      (→ Program) (∀ (G)) (⊨ (Gpu G))
      (lower-with gpu label sinks updates nothing-given))

    ;; Three timed runs of each candidate, after one untimed: enough to
    ;; tell candidates apart that differ by a tenth or more, which is what
    ;; choosing among them is for (Sweeps).
    (define default-sweep (→ I64) 3)

    (define nothing-given
      (→ Given)
      (new Given
        (params (empty-table))
        (scratch (empty-table))
        (sweep default-sweep)
        (candidate (None))))

    ;; What `program` has for another program that takes turns with it: its
    ;; params, and its scratch, which holds nothing between runs. `program`
    ;; keeps them, so the other releases none of them and is released no
    ;; later than `program`; the other's sinks are copied out of the scratch,
    ;; since `program`'s runs reuse it.
    (define (given-by (program Program)) (→ Given)
      (new Given
        (params (● program params))
        (scratch (● program scratch))
        (sweep (● program sweep))
        (candidate (● program candidate))))

    ;; `given` with the caller's `buffer` for the param that `view` sees
    ;; whole: a program lowered with it reads and writes that buffer.
    (define (bound (given Given) (view View) (buffer Gpu-Buffer)) (→ Given)
      (match (● view node kind)
        ((Param name)
         (unless (identity? view)
           (panic (string-append "tensor lower: bound must see the whole param " name)))
         (Given-params-set given
                           (table-set (● given params)
                                      name
                                      (new Binding
                                        (buffer buffer)
                                        (port (port-of (● view node) (● view port)))))))
        (_ (panic "tensor lower: only a param can be bound to a buffer"))))

    ;; Every node the sinks and updates need, in order, each one's ports
    ;; given buffers and its kernels dispatched; then each sink made dense
    ;; and each update not written in place copied to its param. An
    ;; update's param is a root too, so one only written, never read, still
    ;; has its buffer. A param `given` has is read and written in the
    ;; caller's buffer, which must be its size, and the pool starts with the
    ;; scratch it has.
    (define (lower-with (gpu G) (label String)
                        (sinks (List View))
                        (updates (List (Pair View View)))
                        (given Given))
      (→ Program) (∀ (G)) (⊨ (Gpu G))
      (let* ((targets (map (lambda (u) (● u first)) updates))
             (written (pinned-keys targets))
             (_ (unless (= (length
                            (delete-duplicates (lambda (a b) (= a b)) (map param-label targets)))
                           (length targets))
                  (panic "tensor lower: two updates of one param")))
             (assignments (map (lambda (u) (prepare-update u written)) updates))
             (roots (append targets (append sinks (map (lambda (u) (● u second)) assignments))))
             (order (deferred-updates (halves-held gpu label (one-param-a-name (toposort roots)))
                      assignments))
             (last (last-uses order))
             (pinned (pinned-keys roots))
             (in-place (in-place-ports assignments sinks order last))
             (built
              (fold-left
               (lambda (b pair) (node-built gpu b (● pair second) (● pair first) last pinned))
               (new Build
                 (label label)
                 (buffers (empty-table))
                 (pool (● given scratch))
                 (capacities (empty-table))
                 (holding (empty-table))
                 (pipelines (empty-table))
                 (steps (Nil))
                 (params (empty-table))
                 (given (● given params))
                 (objects (Nil))
                 (made (Nil))
                 (borrowing (not (null? (table-keys (● given scratch)))))
                 (in-place in-place)
                 (sweep (● given sweep))
                 (candidate (● given candidate))
                 (swept (empty-table)))
               (zip (iota (length order)) order)))
             (sunk (fold-left (lambda (state view) (sink-built gpu state view))
                              (Pair built (Nil))
                              sinks))
             (done
              (fold-left (lambda (b u)
                           (if (written-in-place? in-place u)
                               b
                               (copied-into gpu b (● u second) (view-buffer b (● u first)))))
                         (● sunk first)
                         assignments)))
        (new Program
          (steps (reverse (● done steps)))
          (params (● done params))
          (sinks (reverse (● sunk second)))
          (scratch (● done pool))
          (made (● done made))
          (objects (● done objects))
          (sweep (● given sweep))
          (candidate (● given candidate)))))

    (define (port-key (n Node) (port String)) (→ String) (string-append (● n key) "." port))

    ;; The nodes, refused on a device without WGSL's `f16` when any port
    ;; holds halves: a graph of halves is built anywhere, and lowered only
    ;; where a kernel can compute them.
    (define (halves-held (gpu G) (label String) (order (List Node))) (→ (List Node)) (∀ (G))
      (⊨ (Gpu G))
      (when (and (any? (lambda (n) (any? (lambda (p) (same-etype? (● p etype) (Half))) (● n ports)))
                       order)
                 (not (member? "shader-f16" (device-features gpu))))
        (panic (string-append "tensor lower: "
                              label
                              " computes in f16, which this device lacks (shader-f16)")))
      order)

    ;; An update's param's name, or a node's key when it is no param, which
    ;; `prepare-update` refuses.
    (define (param-label (view View)) (→ String)
      (match (● view node kind)
        ((Param name) name)
        (_ (● view node key))))

    (define (fill? (view View)) (→ Bool)
      (match (● view node kind)
        ((Fill _) #t)
        (_ #f)))

    ;; The arguments of a node that are buffers: every kernel generated
    ;; here reads a `Fill` as a literal, and only a custom one cannot.
    (define (buffer-args (n Node)) (→ (List View))
      (match (● n kind)
        ((Custom-Kind _) (● n args))
        (_ (filter (lambda (a) (not (fill? a))) (● n args)))))

    ;; The step after which no node reads each node's ports.
    (define (last-uses (order (List Node))) (→ (Table I64))
      (fold-left (lambda (last pair)
                   (fold-left (lambda (last a) (table-set last (● a node key) (● pair first)))
                              last
                              (buffer-args (● pair second))))
                 (empty-table)
                 (zip (iota (length order)) order)))

    (define (pinned-keys (roots (List View))) (→ (Table Bool))
      (fold-left (lambda (pinned r) (table-set pinned (● r node key) #t)) (empty-table) roots))

    ;; A node's ports given buffers and its steps added, then the buffers
    ;; of arguments read for the last time back in the pool.
    (define (node-built (gpu G)
                        (b Build)
                        (n Node)
                        (t I64)
                        (last (Table I64))
                        (pinned (Table Bool)))
      (→ Build) (∀ (G)) (⊨ (Gpu G))
      ;; Only a custom kernel reads a Fill through a buffer. Sinks and
      ;; assignments, like generated kernels, can copy its literal directly.
      (if (match (● n kind)
            ((Fill _) (not (table-contains? last (● n key))))
            (_ #f))
          b
          (let ((ready (fold-left (lambda (b port) (port-given gpu b n port)) b (● n ports))))
            (fold-left (lambda (b a)
                         (if (and (= (table-ref-or last (● a node key) -1) t)
                                  (not (table-contains? pinned (● a node key)))
                                  (pooled? (● a node kind)))
                             (released-node b (● a node))
                             b))
                       (node-steps gpu ready (reading-own-port ready n))
                       (unique-nodes (buffer-args n))))))

    ;; The values `f` answers for the items it answers one for.
    (define (filter-map (f (Fn T → (Option U))) (items (List T))) (→ (List U)) (∀ (T U))
      (fold-right (lambda (item rest)
                    (match (f item)
                      ((Some value) (Cons value rest))
                      ((None) rest)))
                  (Nil)
                  items))

    (define (table-ref-or (table (Table I64)) (key String) (default I64)) (→ I64)
      (match (table-ref table key)
        ((Some value) value)
        ((None) default)))

    (define (pooled? (kind Kind)) (→ Bool)
      (match kind
        ((Param _) #f)
        ((Constant _ _) #f)
        (_ #t)))

    (define (unique-nodes (views (List View))) (→ (List View))
      (● (fold-left (lambda (seen v)
                      (if (table-contains? (● seen second) (● v node key))
                          seen
                          (Pair (Cons v (● seen first))
                                (table-set (● seen second) (● v node key) #t))))
                    (Pair (Nil) (empty-table))
                    views)
         first))

    ;; ---- Buffers ----

    ;; A port's buffer: its elements, two bytes a half and four any other,
    ;; in whole words, which WebGPU copies and binds.
    (define (bytes-of (port Port)) (→ I64) (buffer-bytes (● port etype) (product (● port shape))))

    ;; A port's elements' bytes, without the padding of its last word.
    (define (element-bytes (port Port)) (→ I64)
      (* (etype-bytes (● port etype)) (product (● port shape))))

    ;; Data of a buffer's words, `bytes` long, zeros after the elements it
    ;; holds, as a buffer of an odd number of halves pads its last word.
    (define (whole-words (data Bytes) (bytes I64)) (→ Bytes)
      (if (= (array-length data) bytes)
          data
          (array-append data (make-array (- bytes (array-length data)) (i32->u8 0)))))

    ;; A storage buffer of `size` bytes, refused past what the device binds:
    ;; WebGPU would make it invalid, and with it every pass that binds it,
    ;; so that every sink would read zeros.
    (define (new-buffer (gpu G) (label String) (size I64)) (→ Gpu-Buffer) (∀ (G)) (⊨ (Gpu G))
      (let ((most (i32->i64 (storage-binding-size gpu))))
        (when (> size most)
          (panic (string-append "tensor lower: "
                                label
                                " takes "
                                (repr size)
                                " bytes, past the "
                                (repr most)
                                " the device binds"))))
      (create-buffer gpu (new Buffer-Descriptor
                           (label label)
                           (size (i64->i32 size))
                           (usage (list (Storage) (Copy-Src) (Copy-Dst))))))

    ;; A buffer of `size` bytes: the smallest free one in the pool that
    ;; holds them, or a new one. A buffer serves ports of other sizes in
    ;; turn, each bound at its own bytes (`holding`), so a kernel sees its
    ;; port's length as `arrayLength` does. Taking only a free buffer of
    ;; the same size held 2.17 GB of scratch for a training step of
    ;; 4,194,304 gaussians, whose ports live at once peak at 1.58 GB.
    (define (taken (gpu G) (b Build) (label String) (size I64))
      (→ (Pair Build Gpu-Buffer))
      (∀ (G))
      (⊨ (Gpu G))
      (match (fitting (● b pool) size)
        ((Some capacity)
         (match (table-ref (● b pool) (repr capacity))
           ((Some (Cons buffer rest))
            (Pair (held (Build-pool-set b (table-set (● b pool) (repr capacity) rest))
                        buffer
                        capacity
                        size)
                  buffer))
           (_ (panic "tensor lower: a pool's size with no buffer"))))
        ((None)
         (let ((buffer (new-buffer gpu (string-append (● b label) "/" label) size)))
           (Pair (held (made-buffer b "scratch" buffer size) buffer size size) buffer)))))

    ;; The least size among the pool's free buffers of at least `size`
    ;; bytes.
    (define (fitting (pool (Table (List Gpu-Buffer))) (size I64)) (→ (Option I64))
      (fold-left (lambda (best key)
                   (match (Pair (string->i64 key) (table-ref pool key))
                     ((Pair (Some capacity) (Some (Cons _ _)))
                      (if (and (>= capacity size)
                               (match best
                                 ((Some least) (< capacity least))
                                 ((None) #t)))
                          (Some capacity)
                          best))
                     (_ best)))
                 (None)
                 (table-keys pool)))

    ;; `buffer`, of `capacity` bytes, holding `size` of them.
    (define (held (b Build) (buffer Gpu-Buffer) (capacity I64) (size I64)) (→ Build)
      (let ((id (repr (gpu-handle-id buffer))))
        (Build-holding-set (Build-capacities-set b (table-set (● b capacities) id capacity))
                           (table-set (● b holding) id size))))

    ;; The bytes a pooled buffer holds now, which its bindings span; 0, the
    ;; whole buffer, for one not pooled, such as a param's.
    (define (bound-bytes (b Build) (buffer Gpu-Buffer)) (→ I64)
      (match (table-ref (● b holding) (repr (gpu-handle-id buffer)))
        ((Some size) size)
        ((None) 0)))

    (define (owned (b Build) (object Gpu-Object)) (→ Build)
      (Build-objects-set b (Cons object (● b objects))))

    ;; A buffer the program made, and so releases, noted with its use and
    ;; size.
    (define (made-buffer (b Build) (use String) (buffer Gpu-Buffer) (size I64)) (→ Build)
      (Build-made-set (owned b (Buffer-Object buffer))
                      (Cons (new Made (use use) (size size) (buffer buffer)) (● b made))))

    ;; `buffer` free again, under its own size, whatever it held.
    (define (given-back (b Build) (size I64) (buffer Gpu-Buffer)) (→ Build)
      (let* ((capacity (match (table-ref (● b capacities) (repr (gpu-handle-id buffer)))
                         ((Some capacity) capacity)
                         ((None) size)))
             (free (match (table-ref (● b pool) (repr capacity))
                     ((Some free) free)
                     ((None) (Nil)))))
        (Build-pool-set b (table-set (● b pool) (repr capacity) (Cons buffer free)))))

    (define (released-node (b Build) (n Node)) (→ Build)
      (fold-left (lambda (b port) (given-back b (bytes-of port) (buffer-of b n (● port name))))
                 b
                 (● n ports)))

    ;; A port's buffer: a param's its own, by name; a constant's written
    ;; with its data; one writing an update in place its param's; any
    ;; other from the pool.
    (define (port-given (gpu G) (b Build) (n Node) (port Port)) (→ Build) (∀ (G)) (⊨ (Gpu G))
      (let ((key (port-key n (● port name))))
        (match (● n kind)
          ((Param name)
           (let ((made (param-buffer-for gpu b name port)))
             (Build-params-set (buffer-set (● made first) key (● made second))
                               (table-set (● b params)
                                          name
                                          (new Binding (buffer (● made second)) (port port))))))
          ((Constant name data)
           (let ((buffer (new-buffer gpu (string-append (● b label) "/" name) (bytes-of port))))
             (write-buffer gpu buffer 0 (whole-words data (bytes-of port)))
             (buffer-set (made-buffer b "constant" buffer (bytes-of port)) key buffer)))
          (_
           (match (table-ref (● b in-place) key)
             ((Some target) (buffer-set b key (view-buffer b target)))
             ((None)
              (let ((pair (taken gpu b key (bytes-of port))))
                (buffer-set (● pair first) key (● pair second)))))))))

    ;; A param's buffer: the given one of its name and size, or its own.
    (define (param-buffer-for (gpu G) (b Build) (name String) (port Port))
      (→ (Pair Build Gpu-Buffer)) (∀ (G)) (⊨ (Gpu G))
      (match (table-ref (● b given) name)
        ((Some binding)
         (if (= (bytes-of (● binding port)) (bytes-of port))
             (Pair b (● binding buffer))
             (panic (string-append "tensor lower: given param " name " has another size"))))
        ((None)
         (let ((buffer (new-buffer gpu (string-append (● b label) "/" name) (bytes-of port))))
           (Pair (made-buffer b "param" buffer (bytes-of port)) buffer)))))

    (define (buffer-set (b Build) (key String) (buffer Gpu-Buffer)) (→ Build)
      (Build-buffers-set b (table-set (● b buffers) key buffer)))

    (define (buffer-of (b Build) (n Node) (port String)) (→ Gpu-Buffer)
      (match (table-ref (● b buffers) (port-key n port))
        ((Some buffer) buffer)
        ((None)
         (panic (string-append "tensor lower: "
                               (● b label)
                               " reads port "
                               (port-key n port)
                               " before it has a buffer")))))

    (define (view-buffer (b Build) (view View)) (→ Gpu-Buffer)
      (buffer-of b (● view node) (● view port)))

    ;; ---- Dispatches ----

    ;; A dispatch of `entry` in `code` over `entries`, bindings and their
    ;; buffers, in rows of at most 65535 workgroups. Pipelines are shared
    ;; by their code.

    (define (dispatched (gpu G) (b Build)
                        (code String)
                        (entry String)
                        (entries (List (Pair I64 Gpu-Buffer)))
                        (workgroups I64))
      (→ Build) (∀ (G)) (⊨ (Gpu G))
      (if (= workgroups 0)
          b
          (let* ((with (pipeline-for gpu b (with-halves code) entry))
                 (pipeline (● with second))
                 (group (group-for gpu
                                   (string-append (● b label) "/" entry)
                                   pipeline
                                   (map (lambda (e) (Pair e (bound-bytes b (● e second))))
                                        entries)))
                 (rows (rows-of workgroups)))
            (Build-steps-set (owned (● with first) (Bind-Group-Object group))
                             (Cons (Dispatch pipeline
                                             group
                                             (● rows first)
                                             (● rows second)
                                             code
                                             entry)
                                   (● with first steps))))))

    ;; Code that names `f16` enables it first, as WGSL asks of a module
    ;; computing in halves, unless it does already.
    (define (with-halves (code String)) (→ String)
      (match (Pair (string-search code "f16" 0) (string-search code "enable f16;" 0))
        ((Pair (Some _) (None)) (string-append "enable f16;\n" code))
        (_ code)))

    ;; A bind group of each binding's buffer, over the bytes given with it,
    ;; or the whole buffer for 0.
    (define (group-for (gpu G) (label String)
                       (pipeline Gpu-Compute-Pipeline)
                       (entries (List (Pair (Pair I64 Gpu-Buffer) I64))))
      (→ Gpu-Bind-Group) (∀ (G)) (⊨ (Gpu G))
      (create-bind-group gpu
                         (new Bind-Group-Descriptor
                           (label label)
                           (pipeline (Compute-Pipeline pipeline))
                           (group 0)
                           (entries
                            (map (lambda (e)
                                   (Buffer-Entry (i64->i32 (● e first first))
                                                 (● e first second)
                                                 0
                                                 (i64->i32 (● e second))))
                                 entries)))))

    ;; Workgroups as rows of at most 65535, as many as a dispatch's x and
    ;; y: the fewest rows, then the fewest in each.
    (define (rows-of (workgroups I64)) (→ (Pair I64 I64))
      (let ((y (quotient (+ workgroups 65534) 65535)))
        (Pair (quotient (+ workgroups (- y 1)) y) y)))

    (define (pipeline-for (gpu G) (b Build) (code String) (entry String))
      (→ (Pair Build Gpu-Compute-Pipeline)) (∀ (G)) (⊨ (Gpu G))
      (let ((key (string-append entry "#" code)))
        (match (table-ref (● b pipelines) key)
          ((Some pipeline) (Pair b pipeline))
          ((None)
           (let* ((module (create-shader-module gpu
                                                (new Shader-Module-Descriptor
                                                  (label (● b label))
                                                  (code code))))
                  (pipeline (create-compute-pipeline gpu
                                                     (new Compute-Pipeline-Descriptor
                                                       (label (● b label))
                                                       (module module)
                                                       (entry entry)))))
             (Pair (Build-pipelines-set
                    (owned (owned b (Module-Object module)) (Compute-Pipeline-Object pipeline))
                    (table-set (● b pipelines) key pipeline)) pipeline))))))

    (define (step-added (b Build) (step Step)) (→ Build)
      (Build-steps-set b (Cons step (● b steps))))

    ;; A generated kernel's dispatch: its buffer arguments at their
    ;; bindings, its ports after them.
    (define (generated (gpu G) (b Build) (n Node) (code String) (workgroups I64))
      (→ Build)
      (∀ (G))
      (⊨ (Gpu G))
      (dispatched gpu b code "main" (kernel-entries b n) workgroups))

    (define (kernel-entries (b Build) (n Node)) (→ (List (Pair I64 Gpu-Buffer)))
      (append (arg-entries b n)
              (map-indexed (lambda (j port)
                             (Pair (+ (first-port-binding n) j) (buffer-of b n (● port name))))
                           (● n ports))))

    (define (arg-entries (b Build) (n Node)) (→ (List (Pair I64 Gpu-Buffer)))
      (map
       (lambda (pair) (Pair (● pair first) (view-buffer b (● pair second))))
       (bound-args n)))

    ;; ---- Bindings ----

    ;; The buffers a generated kernel binds, each at its binding. The
    ;; arguments of a node with a body, a map or a reduction, share one
    ;; where they see one port, so a fused body binds each buffer once; any
    ;; other kernel binds each argument that is not a fill at its place
    ;; among the arguments. The node's ports follow.

    (define (bound-args (n Node)) (→ (List (Pair I64 View)))
      (if (bodied? n)
          (let ((ports (map-ports n))) (zip (iota (length ports)) ports))
          (filter (lambda (pair) (not (fill? (● pair second))))
                  (zip (iota (length (● n args))) (● n args)))))

    (define (first-port-binding (n Node)) (→ I64)
      (if (bodied? n) (length (map-ports n)) (length (● n args))))

    (define (arg-binding (n Node) (k I64)) (→ I64)
      (if (bodied? n)
          (let ((name (view-port-key (list-ref (● n args) k))))
            (match (list-index (lambda (v) (= (view-port-key v) name)) (map-ports n))
              ((Some j) j)
              ((None) (panic "tensor lower: a body's argument has no binding"))))
          k))

    (define (bodied? (n Node)) (→ Bool)
      (match (● n kind)
        ((Map _) #t)
        ((Reduce _ _ _) #t)
        (_ #f)))

    ;; One view of each port a body's arguments see, in the order they
    ;; first see them, but of the node's own, which it binds as a port.
    (define (map-ports (n Node)) (→ (List View))
      (reverse (fold-left (lambda (seen a)
                            (if (or (own-port? n a)
                                    (any?
                                     (lambda (s) (= (view-port-key s) (view-port-key a)))
                                     seen))
                                seen
                                (Cons a seen)))
                          (Nil)
                          (● n args))))

    (define (view-port-key (view View)) (→ String) (port-key (● view node) (● view port)))

    ;; Every word of a buffer set to zero.
    (define (zeroed (gpu G) (b Build) (buffer Gpu-Buffer) (size I64)) (→ Build) (∀ (G)) (⊨ (Gpu G))
      (dispatched gpu b
                  zero-code
                  "main"
                  (list (Pair 0 buffer))
                  (tiles (quotient size 4) 256)))

    ;; ---- Nodes ----

    ;; Each kind's dispatches, its ports already given buffers.

    (define (node-steps (gpu G) (b Build) (n Node)) (→ Build) (∀ (G)) (⊨ (Gpu G))
      (let ((out (lambda () (port-of n default-port))) (arg (lambda (k) (list-ref (● n args) k))))
        (match (● n kind)
          ((Param _) b)
          ((Constant _ _) b)
          ((Reduce op span _) (reduce-steps gpu b n op span))
          ((Place accessor)
           (generated gpu (zeroed gpu b (buffer-of b n default-port) (bytes-of (out)))
                      n
                      (place-code n accessor)
                      (tiles (element-count (arg 0)) 256)))
          ((Scatter-Add _)
           (generated gpu (zeroed gpu b (buffer-of b n default-port) (bytes-of (out)))
                      n
                      (scatter-code n)
                      (tiles (element-count (arg 0)) 256)))
          ((Sort bits) (sort-steps gpu b n bits))
          ((Prefix-Sum) (scan-steps gpu b n))
          ((Compact) (generated gpu b n (compact-code n) (tiles (element-count (arg 0)) 256)))
          ((Custom-Kind c) (custom-steps gpu b n c))
          ((Matrix-Product) (product-steps gpu b n))
          (_ (if (every? (lambda (p) (member? 0 (● p shape))) (● n ports))
                 b
                 (generated gpu b n (thread-code n) (tiles (threads n) 256)))))))

    ;; The threads a node's own kernel runs: one an element of its port,
    ;; but a map's one an element of its leading axes, each computing a
    ;; tile of each port.
    (define (threads (n Node)) (→ I64)
      (let ((shape (● (port-of n default-port) shape)))
        (match (● n kind)
          ((Map bodies)
           (product (take shape (- (length shape) (length (expr-tile (list-ref bodies 0)))))))
          (_ (product shape)))))

    ;; The keys and values sorted into the ports: all of them, or as many
    ;; as the node's count, its third argument, says. The sort's first pass
    ;; reads them where they are, so it copies nothing, unless one is a
    ;; fill or part of a buffer: then both are copied into scratch the pool
    ;; lends for the sort.
    (define (sort-steps (gpu G) (b Build) (n Node) (bits I64)) (→ Build) (∀ (G)) (⊨ (Gpu G))
      (let* ((keys (list-ref (● n args) 0))
             (values (list-ref (● n args) 1))
             (lent (or (lent? keys) (lent? values)))
             (from (if lent
                       (lent-lane gpu b keys values)
                       (Pair b (read-lane b keys values))))
             (counted (match (list-tail (● n args) 2)
                        ((Cons count _) (Some (count-buffer b count)))
                        ((Nil) (None))))
             (sorter (make-sorter gpu (string-append (● b label) "/sort")
                                  (● from second)
                                  (new Sort-Lane
                                    (keys (buffer-of b n "keys"))
                                    (values (buffer-of b n "values")))
                                  (element-count keys)
                                  bits
                                  counted))
             (sorted (step-added (● from first) (Sorting sorter))))
        (if lent (lane-returned sorted (● from second) keys values) sorted)))

    ;; Whether a sort reads a view from a copy: a fill has no buffer, and a
    ;; sort reads every element of a buffer from its start.
    (define (lent? (view View)) (→ Bool)
      (or (fill? view) (not (whole-buffer? view))))

    (define (read-lane (b Build) (keys View) (values View)) (→ Sort-Lane)
      (new Sort-Lane (keys (view-buffer b keys)) (values (view-buffer b values))))

    ;; Keys and values copied into two buffers the pool lends.
    (define (lent-lane (gpu G) (b Build) (keys View) (values View))
      (→ (Pair Build Sort-Lane))
      (∀ (G))
      (⊨ (Gpu G))
      (let* ((k (taken gpu b "sort/keys" (* 4 (element-count keys))))
             (v (taken gpu (● k first) "sort/values" (* 4 (element-count values)))))
        (Pair (copied-into gpu (copied-into gpu (● v first) keys (● k second)) values (● v second))
              (new Sort-Lane (keys (● k second)) (values (● v second))))))

    ;; The lent buffers back in the pool once the sort's steps are added:
    ;; a later node's steps that write them run after it.
    (define (lane-returned (b Build) (lane Sort-Lane) (keys View) (values View)) (→ Build)
      (given-back (given-back b (* 4 (element-count keys)) (● lane keys))
                  (* 4 (element-count values))
                  (● lane values)))

    ;; A count's buffer: a port of one u32, which the sort reads at its
    ;; start.
    (define (count-buffer (b Build) (count View)) (→ Gpu-Buffer)
      (if (and (not (fill? count))
               (whole-buffer? count)
               (= (element-count count) 1)
               (same-etype? (etype-of count) (Unsigned)))
          (view-buffer b count)
          (panic "tensor lower: a count is a port of one u32, seen whole")))

    (define (scan-steps (gpu G) (b Build) (n Node)) (→ Build) (∀ (G)) (⊨ (Gpu G))
      (let* ((out (buffer-of b n default-port))
             (scan (make-scan gpu (string-append (● b label) "/scan")
                              out
                              (element-count (list-ref (● n args) 0)))))
        (step-added (copied-into gpu b (list-ref (● n args) 0) out) (Scanning scan))))

    ;; A view's elements written densely into `buffer`.
    (define (copied-into (gpu G) (b Build) (view View) (buffer Gpu-Buffer))
      (→ Build)
      (∀ (G))
      (⊨ (Gpu G))
      (if (fill? view)
          (dispatched gpu b
                      (copy-code view)
                      "main"
                      (list (Pair 1 buffer))
                      (tiles (element-count view) 256))
          (dispatched gpu b
                      (copy-code view)
                      "main"
                      (list (Pair 0 (view-buffer b view))
                            (Pair 1 buffer))
                      (tiles (element-count view) 256))))

    ;; Every port zeroed, then each kernel over the bindings it uses: the
    ;; arguments first, then the ports.
    (define (custom-steps (gpu G) (b Build) (n Node) (c Custom)) (→ Build) (∀ (G)) (⊨ (Gpu G))
      (let ((buffers (append (map (lambda (a) (view-buffer b a)) (● n args))
                             (map (lambda (port) (buffer-of b n (● port name))) (● n ports)))))
        (fold-left (lambda (b kernel)
                     (dispatched gpu b
                                 (● kernel code)
                                 (● kernel entry)
                                 (map
                                  (lambda (k) (Pair k (list-ref buffers k)))
                                  (● kernel bindings))
                                 (● kernel workgroups)))
                   (fold-left
                    (lambda (b port) (zeroed gpu b (buffer-of b n (● port name)) (bytes-of port)))
                    b
                    (● n ports))
                   (● c kernels))))

    ;; A reduction over a span of up to 256 elements: a thread an output.
    ;; Over more: a workgroup reduces each part of 4096, and the parts are
    ;; reduced the same way, level by level, until one part is left.
    (define (reduce-steps (gpu G) (b Build) (n Node) (op Reduction) (span (List I64)))
      (→ Build)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((count (product span)) (outputs (product (● (port-of n default-port) shape))))
        (if (<= count 256)
            (generated gpu b n (thread-code n) (tiles outputs 256))
            (reduce-levels gpu b n op outputs count (None)))))

    ;; One level over `span` elements an output, from the node's arguments
    ;; or from the parts a level below wrote, into the port or into parts
    ;; for the level above.
    (define (reduce-levels (gpu G) (b Build)
                           (n Node)
                           (op Reduction)
                           (outputs I64)
                           (span I64)
                           (from (Option Gpu-Buffer)))
      (→ Build) (∀ (G)) (⊨ (Gpu G))
      (let* ((parts (tiles span 4096))
             (code (level-code n op outputs span parts (some? from)))
             (source (match from
                       ((Some buffer) (list (Pair 0 buffer)))
                       ((None) (arg-entries b n))))
             (into (lambda (buffer)
                     (append source
                             (list (Pair (if (some? from) 1 (first-port-binding n)) buffer))))))
        (if (= parts 1)
            (dispatched gpu b code "main" (into (buffer-of b n default-port)) outputs)
            (let* ((pair (taken gpu b "partial" (* 4 (* outputs parts))))
                   (partial (● pair second))
                   (next
                    (dispatched gpu (● pair first) code "main" (into partial) (* outputs parts)))
                   (done (reduce-levels gpu next n op outputs parts (Some partial))))
              (given-back done (* 4 (* outputs parts)) partial)))))

    (define (some? (value (Option Gpu-Buffer))) (→ Bool)
      (match value
        ((Some _) #t)
        ((None) #f)))

    ;; ---- Matrix products ----

    ;; A matrix product's operands are packed into dense scratch first,
    ;; each matrix padded with zeros to whole blocks: rows and columns to
    ;; multiples of 64, and k to a multiple of 16. Packing reads a view of
    ;; any accessor, transposed, broadcast or offset, in one place, so the
    ;; product reads whole blocks with no bound to check, for one pass over
    ;; each operand, little beside the product. An operand broadcast on
    ;; every leading axis is packed once, and every batch reads it. Every
    ;; path sums in floats: the product writes the port itself when it is
    ;; of floats and its matrices are whole blocks, and otherwise scratch,
    ;; which is cropped into the port, each sum rounded to a half for a
    ;; product of halves.
    ;;
    ;; The product is computed a block of 64 x 64 at a time. On a device
    ;; with cooperative matrices of halves summed in floats, 16 x 16 or 8 x
    ;; 8, a product of halves is packed as halves, and one subgroup
    ;; computes each block as cooperative matrices of the larger side the
    ;; device has, multiplied and added a side along k at a time: of 16 x
    ;; 16, 4 x 4 of them, 146 TFLOPS of 4096 x 4096 x 4096 on an RTX 5090,
    ;; 70% of its 209.5; lavapipe, which CI runs on, has only 8 x 8.
    ;; Anywhere else a workgroup of 256 threads computes each block through
    ;; workgroup memory, 4 x 4 a thread, 16 along k at a time: 25 TFLOPS of
    ;; the same product in floats there. A product of halves on that path
    ;; packs the halves as floats, which hold them exactly, so both paths
    ;; multiply the same values and differ only in the order of the sums.

    ;; The side of the cooperative matrices of halves summed in floats the
    ;; device has, the larger where it has both, if it has them and halves
    ;; in shaders.
    (define (cooperative-side (gpu G)) (→ (Option I64)) (∀ (G)) (⊨ (Gpu G))
      (let* ((features (device-features gpu))
             (has (lambda (side)
                    (member? (string-append "wgpu-cooperative-matrix-"
                                            (repr side) "x" (repr side) "x" (repr side) "-f16-f32")
                             features))))
        (cond ((not (member? "shader-f16" features)) (None))
              ((has 16) (Some 16))
              ((has 8) (Some 8))
              (else (None)))))

    (define (some-side? (side (Option I64))) (→ Bool)
      (match side
        ((Some _) #t)
        ((None) #f)))

    (define (padded (n I64) (block I64)) (→ I64)
      (* block (quotient (+ n (- block 1)) block)))

    ;; Whether a view differs from batch to batch: whether any leading axis
    ;; has a pitch.
    (define (batch-varies? (v View)) (→ Bool)
      (let ((pitch (● v accessor pitch)))
        (any? (lambda (p) (not (= p 0))) (take pitch (- (length pitch) 2)))))

    (define (batches-of (v View)) (→ I64)
      (let ((shape (shape-of v)))
        (if (batch-varies? v) (product (take shape (- (length shape) 2))) 1)))

    ;; A way to compute a product a block at a time. `Threads`: a
    ;; workgroup of 256 threads a block of `rows` by `columns`, each thread
    ;; `each-rows` by `each-columns` of it, through slices `depth` long
    ;; along k in workgroup memory. `Subgroup`: one subgroup a block of
    ;; cooperative matrices `side` square, rows / side by columns / side
    ;; of them, a side along k at a time.
    (enum Blocking
      (Threads ((rows I64) (columns I64) (depth I64) (each-rows I64) (each-columns I64)))
      (Subgroup ((rows I64) (columns I64) (side I64))))

    (define (block-rows (blocking Blocking)) (→ I64)
      (match blocking
        ((Threads rows _ _ _ _) rows)
        ((Subgroup rows _ _) rows)))

    (define (block-columns (blocking Blocking)) (→ I64)
      (match blocking
        ((Threads _ columns _ _ _) columns)
        ((Subgroup _ columns _) columns)))

    ;; The blockings a product may take, the first where no sweep chooses
    ;; (Sweeps): of floats, each thread 4 x 4, 4 x 8, 8 x 4 or 8 x 8 of a
    ;; block; of halves on cooperative matrices, a subgroup 4 x 4, 4 x 2,
    ;; 2 x 4 or 2 x 2 of them. Of 4096^3 on an RTX 5090, floats ran at 25
    ;; to 27 TFLOPS in the first four and 21 in the last, and halves at
    ;; 146, 117, 121 and 59; a smaller block pads a smaller product less.
    (define (blockings (side (Option I64))) (→ (List Blocking))
      (match side
        ((Some s)
         (map (lambda (t) (Subgroup (* s (● t first)) (* s (● t second)) s))
              (list (Pair 4 4) (Pair 4 2) (Pair 2 4) (Pair 2 2))))
        ((None)
         (list (Threads 64 64 16 4 4)
               (Threads 64 128 8 4 8)
               (Threads 128 64 8 8 4)
               (Threads 64 64 8 4 4)
               (Threads 128 128 8 8 8)))))

    ;; A product node's batches, its m, k and c, and its operands.
    (record Product-Shape
      ((batches I64)
       (m I64)
       (k I64)
       (c I64)
       (left View)
       (right View)))

    (define (product-shape (n Node)) (→ Product-Shape)
      (let* ((a (list-ref (● n args) 0))
             (shape (● (port-of n default-port) shape))
             (r (length shape)))
        (new Product-Shape
          (batches (product (take shape (- r 2))))
          (m (list-ref shape (- r 2)))
          (k (list-ref (shape-of a) (- r 1)))
          (c (list-ref shape (- r 1)))
          (left a)
          (right (list-ref (● n args) 1)))))

    ;; Both operands packed, the product, and the crop, the scratch then
    ;; back in the pool, in the blocking chosen for the product's shape.
    (define (product-steps (gpu G) (b Build) (n Node)) (→ Build) (∀ (G)) (⊨ (Gpu G))
      (let* ((p (product-shape n))
             (etype (● (port-of n default-port) etype))
             (side (if (same-etype? etype (Half)) (cooperative-side gpu) (None)))
             (halves (some-side? side))
             (chosen (chosen-blocking gpu b p side))
             (blocking (● chosen second))
             (mp (padded (● p m) (block-rows blocking)))
             (kp (padded (● p k) 16))
             (cp (padded (● p c) (block-columns blocking)))
             (sizes (scratch-sizes p halves mp kp cp))
             (left (taken gpu (● chosen first) "product/left" (list-ref sizes 0)))
             (right (taken gpu (● left first) "product/right" (list-ref sizes 1)))
             (packed (packed-into gpu
                                  (packed-into gpu
                                               (● right first)
                                               (● p left)
                                               (● left second)
                                               halves
                                               mp
                                               kp)
                                  (● p right)
                                  (● right second)
                                  halves
                                  kp
                                  cp))
             (whole (and (= (● p m) mp) (= (● p c) cp) (same-etype? etype (Float))))
             (out (if whole
                      (Pair packed (buffer-of b n default-port))
                      (taken gpu packed "product/out" (list-ref sizes 2))))
             (multiplied (dispatched gpu (● out first)
                                     (product-code p blocking mp kp cp)
                                     "main"
                                     (list (Pair 0 (● left second))
                                           (Pair 1 (● right second))
                                           (Pair 2 (● out second)))
                                     (block-count p blocking mp cp)))
             (done (if whole
                       multiplied
                       (given-back (dispatched gpu multiplied
                                               (crop-code (● p batches) (● p m) (● p c) mp cp etype)
                                               "main"
                                               (list (Pair 0 (● out second))
                                                     (Pair 1 (buffer-of b n default-port)))
                                               (tiles (* (● p batches) (* (● p m) (● p c))) 256))
                                   (list-ref sizes 2)
                                   (● out second)))))
        (given-back (given-back done (list-ref sizes 0) (● left second))
                    (list-ref sizes 1)
                    (● right second))))

    ;; The bytes of the packed operands, halves or floats, and of the
    ;; padded output.
    (define (scratch-sizes (p Product-Shape) (halves Bool) (mp I64) (kp I64) (cp I64))
      (→ (List I64))
      (let ((width (if halves 2 4)))
        (list (* width (* (batches-of (● p left)) (* mp kp)))
              (* width (* (batches-of (● p right)) (* kp cp)))
              (* 4 (* (● p batches) (* mp cp))))))

    (define (block-count (p Product-Shape) (blocking Blocking) (mp I64) (cp I64)) (→ I64)
      (* (● p batches)
         (* (quotient mp (block-rows blocking)) (quotient cp (block-columns blocking)))))

    (define (product-code (p Product-Shape) (blocking Blocking) (mp I64) (kp I64) (cp I64))
      (→ String)
      (let ((strides (list (if (batch-varies? (● p left)) (* mp kp) 0)
                           (if (batch-varies? (● p right)) (* kp cp) 0))))
        (match blocking
          ((Threads _ _ _ _ _) (threads-code (● p batches) mp kp cp strides blocking))
          ((Subgroup _ _ _) (cooperative-code (● p batches) mp kp cp strides blocking)))))

    ;; A view's matrices packed into `into`, `rows` by `columns` each, the
    ;; rest zeros: as floats, or as halves, two a word.
    (define (packed-into (gpu G) (b Build)
                         (v View)
                         (into Gpu-Buffer)
                         (halves Bool)
                         (rows I64)
                         (columns I64))
      (→ Build) (∀ (G)) (⊨ (Gpu G))
      (dispatched gpu b
                  (pack-code v halves rows columns)
                  "main"
                  (if (fill? v)
                      (list (Pair 1 into))
                      (list (Pair 0 (view-buffer b v)) (Pair 1 into)))
                  (tiles (* (batches-of v) (* rows (if halves (quotient columns 2) columns))) 256)))

    ;; A thread a word: its matrix, row and column, the view's element
    ;; there if it has one, as a float; a half is one exactly.
    (define (pack-code (v View) (halves Bool) (rows I64) (columns I64)) (→ String)
      (let* ((shape (shape-of v))
             (r (length shape))
             (lead (take shape (- r 2)))
             (units (if halves (quotient columns 2) columns))
             (count (* (batches-of v) (* rows units)))
             (batch (if (batch-varies? v) (indices "bt" lead) (map (lambda (_) "0u") lead)))
             (element
                 (lambda (column)
                   (let ((at (address (● v accessor) (append batch (list "row" column)))))
                     (string-append "select(0.0f, "
                                    (match (● v node kind)
                                      ((Fill value) (literal (Float) value))
                                      (_ (as-type (Float) (string-append "a0[" at "]"))))
                                    ", row < " (u (list-ref shape (- r 2)))
                                    " && " column " < " (u (list-ref shape (- r 1))) ")")))))
        (thread-kernel
         (string-append (if (fill? v) "" (storage 0 "a0" "read" (etype-wgsl (etype-of v))))
                        (storage 1 "out" "read_write" (if halves "u32" "f32")))
         count
         (string-append "  let bt = i / " (u (* rows units)) ";\n"
                        "  let row = (i / " (u units) ") % " (u rows) ";\n"
                        "  let unit = i % " (u units) ";\n"
                        (if halves
                            (string-append "  out[i] = pack2x16float(vec2f("
                                           (element "(2u * unit)")
                                           ", "
                                           (element "(2u * unit + 1u)")
                                           "));\n")
                            (string-append "  out[i] = " (element "unit") ";\n"))))))

    ;; The block a workgroup computes: its batch, and its first row and
    ;; column; then the base of each operand's matrix and of the output's.
    (define (block-header (batches I64) (mp I64) (cp I64) (strides (List I64)) (blocking Blocking))
      (→ String)
      (let* ((across (quotient cp (block-columns blocking)))
             (per (* across (quotient mp (block-rows blocking)))))
        (string-append
         "  let block = wid.y * nwg.x + wid.x;\n"
         "  if (block >= " (u (* batches per)) ") { return; }\n"
         "  let batch = block / " (u per) ";\n"
         "  let row0 = ((block % " (u per) ") / " (u across) ") * " (u (block-rows blocking)) ";\n"
         "  let col0 = ((block % "
         (u per)
         ") % "
         (u across)
         ") * "
         (u (block-columns blocking))
         ";\n"
         "  let abase = batch * " (u (list-ref strides 0)) ";\n"
         "  let bbase = batch * " (u (list-ref strides 1)) ";\n"
         "  let obase = batch * " (u (* mp cp)) ";\n")))

    (define (product-bindings (element String)) (→ String)
      (string-append (storage 0 "a" "read" element)
                     (storage 1 "b" "read" element)
                     (storage 2 "out" "read_write" "f32")))

    ;; A workgroup a block: 256 threads, each `each-rows` x `each-columns`
    ;; of it, from slices of a, rows x depth, and of b, depth x columns, in
    ;; workgroup memory, a's transposed so that a thread reads its rows'
    ;; values together.
    (define (threads-code (batches I64) (mp I64) (kp I64) (cp I64)
                          (strides (List I64))
                          (blocking Blocking))
      (→ String)
      (match blocking
        ((Threads rows columns depth each-rows each-columns)
         (let* ((is (iota each-rows))
                (js (iota each-columns))
                (across (quotient columns each-columns))
                (cell (lambda (i j) (string-append "c" (repr i) "_" (repr j))))
                (cells (lambda (line)
                         (string-concatenate
                          (map (lambda (i) (string-concatenate (map (lambda (j) (line i j)) js)))
                               is)))))
           (string-append
            (product-bindings "f32")
            "var<workgroup> ta: array<f32, " (repr (* depth rows)) ">;\n"
            "var<workgroup> tb: array<f32, " (repr (* depth columns)) ">;\n"
            "@compute @workgroup_size(256)\n"
            "fn main(@builtin(workgroup_id) wid: vec3u, @builtin(num_workgroups) nwg: vec3u,\n"
            "        @builtin(local_invocation_index) t: u32) {\n"
            (block-header batches mp cp strides blocking)
            "  let tr = (t / " (u across) ") * " (u each-rows) ";\n"
            "  let tc = (t % " (u across) ") * " (u each-columns) ";\n"
            (cells (lambda (i j) (string-append "  var " (cell i j) " = 0.0f;\n")))
            "  for (var k0 = 0u; k0 < " (u kp) "; k0 += " (u depth) ") {\n"
            "    for (var e = t; e < " (u (* rows depth)) "; e += 256u) {\n"
            "      ta[(e % "
            (u depth)
            ") * "
            (u rows)
            " + e / "
            (u depth)
            "] = a[abase + (row0 + e / "
            (u depth) ") * " (u kp) " + k0 + e % " (u depth) "];\n"
            "    }\n"
            "    for (var e = t; e < " (u (* depth columns)) "; e += 256u) {\n"
            "      tb[e] = b[bbase + (k0 + e / "
            (u columns)
            ") * "
            (u cp)
            " + col0 + e % "
            (u columns)
            "];\n"
            "    }\n"
            "    workgroupBarrier();\n"
            "    for (var kk = 0u; kk < " (u depth) "; kk++) {\n"
            (string-concatenate
             (map (lambda (i)
                    (string-append "      let x"
                                   (repr i)
                                   " = ta[kk * "
                                   (u rows)
                                   " + tr + "
                                   (u i)
                                   "];\n"))
                  is))
            (string-concatenate
             (map (lambda (j)
                    (string-append "      let y"
                                   (repr j)
                                   " = tb[kk * "
                                   (u columns)
                                   " + tc + "
                                   (u j)
                                   "];\n"))
                  js))
            (cells (lambda (i j)
                     (string-append "      "
                                    (cell i j)
                                    " = fma(x"
                                    (repr i)
                                    ", y"
                                    (repr j)
                                    ", "
                                    (cell i j)
                                    ");\n")))
            "    }\n"
            "    workgroupBarrier();\n"
            "  }\n"
            (cells (lambda (i j)
                     (string-append "  out[obase + (row0 + tr + "
                                    (u i)
                                    ") * "
                                    (u cp)
                                    " + col0 + tc + "
                                    (u j) "] = " (cell i j) ";\n")))
            "}\n")))
        (_ (panic "tensor lower: a subgroup's blocking has no threads"))))

    ;; A subgroup a block: cooperative matrices of floats, each step of a
    ;; side along k loading a column of tiles of a and a row of b, halves,
    ;; and multiplying and adding each pair. A workgroup is one subgroup of
    ;; up to 32 invocations, as NVIDIA's, Intel's and lavapipe's are; where
    ;; a subgroup is smaller, each computes the same block.
    (define (cooperative-code (batches I64) (mp I64) (kp I64) (cp I64)
                              (strides (List I64))
                              (blocking Blocking))
      (→ String)
      (match blocking
        ((Subgroup rows columns side)
         (let* ((is (iota (quotient rows side)))
                (js (iota (quotient columns side)))
                (matrix (lambda (role element)
                          (string-append "coop_mat"
                                         (repr side)
                                         "x"
                                         (repr side)
                                         "<"
                                         element
                                         ", "
                                         role
                                         ">")))
                (tile (lambda (i j) (string-append "c" (repr i) "_" (repr j))))
                (pairs (concatenate (map (lambda (i) (map (lambda (j) (Pair i j)) js)) is))))
           (string-append
            "enable f16;\n"
            "enable wgpu_cooperative_matrix;\n"
            (product-bindings "f16")
            "@compute @workgroup_size(32)\n"
            "fn main(@builtin(workgroup_id) wid: vec3u, @builtin(num_workgroups) nwg: vec3u) {\n"
            (block-header batches mp cp strides blocking)
            (string-concatenate
             (map (lambda (p)
                    (string-append "  var "
                                   (tile (● p first) (● p second))
                                   " = "
                                   (matrix "C" "f32")
                                   "();\n"))
                  pairs))
            "  for (var k = 0u; k < " (u kp) "; k += " (u side) ") {\n"
            (string-concatenate
             (map (lambda (i)
                    (string-append "    let a" (repr i) " = coopLoadT<" (matrix "A" "f16")
                                   ">(&a[abase + (row0 + " (u (* side i)) ") * " (u kp) " + k], "
                                   (u kp) ");\n"))
                  is))
            (string-concatenate
             (map (lambda (j)
                    (string-append "    let b" (repr j) " = coopLoadT<" (matrix "B" "f16")
                                   ">(&b[bbase + k * " (u cp) " + col0 + " (u (* side j)) "], "
                                   (u cp) ");\n"))
                  js))
            (string-concatenate
             (map (lambda (p)
                    (let ((name (tile (● p first) (● p second))))
                      (string-append "    " name " = coopMultiplyAdd(a" (repr (● p first))
                                     ", b" (repr (● p second)) ", " name ");\n")))
                  pairs))
            "  }\n"
            (string-concatenate
             (map (lambda (p)
                    (string-append "  coopStoreT(" (tile (● p first) (● p second))
                                   ", &out[obase + (row0 + " (u (* side (● p first))) ") * " (u cp)
                                   " + col0 + " (u (* side (● p second))) "], " (u cp) ");\n"))
                  pairs))
            "}\n")))
        (_ (panic "tensor lower: a threads' blocking has no subgroup"))))

    ;; The product's matrices, padded sums in floats, into the port's, a
    ;; thread an element, each rounded to the port's type.
    (define (crop-code (batches I64) (m I64) (c I64) (mp I64) (cp I64) (etype Etype)) (→ String)
      (thread-kernel (string-append (storage 0 "a0" "read" "f32")
                                    (storage 1 "out" "read_write" (etype-wgsl etype)))
                     (* batches (* m c))
                     (string-append "  let bt = i / " (u (* m c)) ";\n"
                                    "  let row = (i / " (u c) ") % " (u m) ";\n"
                                    "  out[i] = "
                                    (as-type etype
                                             (string-append "a0[bt * " (u (* mp cp)) " + row * "
                                                            (u cp) " + i % " (u c) "]"))
                                    ";\n")))

    ;; ---- Sweeps ----

    ;; A node with candidate kernels, as a matrix product's blockings are,
    ;; takes the one that runs fastest on the device it is lowered for.
    ;; Each candidate's kernel runs once untimed, then `sweep` times, the
    ;; Given's, in a pass the device times, over scratch of its own sizes,
    ;; and the least time wins, the earliest of a tie. How long a kernel
    ;; takes does not depend on the values it reads, so the scratch holds
    ;; whatever it holds, and goes once timed. Without a sweep, `sweep` of
    ;; 0, or on a device without `timestamp-query`, a node takes its first
    ;; candidate. A lowering times each shape once. A sweep costs the
    ;; lowering a pipeline and `sweep` + 1 runs of each candidate; the best
    ;; and worst of a product's blockings differed by up to 2.5 times on an
    ;; RTX 5090. A browser rounds times to 100 μs unless its WebGPU
    ;; developer features are on, so there small products tie, and the
    ;; first candidate wins.

    (define (chosen-blocking (gpu G) (b Build) (p Product-Shape) (side (Option I64)))
      (→ (Pair Build Blocking)) (∀ (G)) (⊨ (Gpu G))
      (let ((candidates (blockings side)) (key (sweep-key p side)))
        (match (● b candidate)
          ((Some place) (Pair b (list-ref candidates (min place (- (length candidates) 1)))))
          ((None) (swept-blocking gpu b p side candidates key)))))

    (define (swept-blocking (gpu G) (b Build)
                            (p Product-Shape)
                            (side (Option I64))
                            (candidates (List Blocking))
                            (key String))
      (→ (Pair Build Blocking)) (∀ (G)) (⊨ (Gpu G))
      (if (or (<= (● b sweep) 0) (not (member? "timestamp-query" (device-features gpu))))
          (Pair b (list-ref candidates 0))
          (match (table-ref (● b swept) key)
            ((Some blocking) (Pair b blocking))
            ((None)
             (let* ((timed (fold-left (lambda (state blocking)
                                        (let ((t (timed-blocking gpu
                                                                 (● state first)
                                                                 p
                                                                 side
                                                                 blocking)))
                                          (Pair (● t first)
                                                (Cons (Pair blocking (● t second))
                                                      (● state second)))))
                                      (Pair b (Nil))
                                      candidates))
                    (best (fastest (reverse (● timed second)))))
               (Pair
                (Build-swept-set (● timed first) (table-set (● (● timed first) swept) key best))
                best))))))

    ;; What decides a product's blocking: its sizes, which operands vary
    ;; with the batch, and the side of its cooperative matrices, if any.
    (define (sweep-key (p Product-Shape) (side (Option I64))) (→ String)
      (string-join (map repr
                        (list (● p batches)
                              (● p m)
                              (● p k)
                              (● p c)
                              (if (batch-varies? (● p left)) 1 0)
                              (if (batch-varies? (● p right)) 1 0)
                              (match side
                                ((Some s) s)
                                ((None) 0))))
                   ","))

    ;; The candidate of least time, the earliest of those that tie.
    (define (fastest (times (List (Pair Blocking F64)))) (→ Blocking)
      (● (fold-left (lambda (best t) (if (< (● t second) (● best second)) t best))
                    (list-ref times 0)
                    times)
         first))

    ;; A blocking's kernel over scratch of its sizes, and the seconds a run
    ;; took; the scratch and the bind group go once timed.
    (define (timed-blocking (gpu G)
                            (b Build)
                            (p Product-Shape)
                            (side (Option I64))
                            (blocking Blocking))
      (→ (Pair Build F64)) (∀ (G)) (⊨ (Gpu G))
      (let* ((mp (padded (● p m) (block-rows blocking)))
             (kp (padded (● p k) 16))
             (cp (padded (● p c) (block-columns blocking)))
             (buffers
              (map (lambda (size) (new-buffer gpu (string-append (● b label) "/sweep") size))
                   (scratch-sizes p (some-side? side) mp kp cp)))
             (code (product-code p blocking mp kp cp))
             (with (pipeline-for gpu b code "main"))
             (group (group-for gpu
                               (string-append (● b label) "/sweep")
                               (● with second)
                               (map-indexed (lambda (k buffer) (Pair (Pair k buffer) 0)) buffers)))
             (rows (rows-of (block-count p blocking mp cp)))
             (seconds (timed-runs gpu
                                  (Dispatch (● with second)
                                            group
                                            (● rows first)
                                            (● rows second)
                                            code
                                            "main")
                                  (● b sweep))))
        (destroy gpu (Bind-Group-Object group))
        (for-each (lambda (buffer) (destroy gpu (Buffer-Object buffer))) buffers)
        (Pair (● with first) seconds)))

    ;; The seconds a run of `step` takes on the device: one run untimed,
    ;; then `runs` in a pass it times.
    (define (timed-runs (gpu G) (step Step) (runs I64)) (→ F64) (∀ (G)) (⊨ (Gpu G))
      (let* ((warm (create-command-encoder gpu))
             (pass (begin-compute-pass gpu warm)))
        (encode-step gpu pass step)
        (end-compute-pass gpu pass)
        (submit gpu (list (finish gpu warm)))
        (let* ((queries (create-query-set gpu (new Query-Set-Descriptor (label "sweep") (count 2))))
               (encoder (create-command-encoder gpu))
               (timed (begin-timed-compute-pass gpu
                                                encoder
                                                (new Timestamp-Writes
                                                  (query-set queries)
                                                  (beginning 0)
                                                  (end 1)))))
          (for-each (lambda (_) (encode-step gpu timed step)) (iota runs))
          (end-compute-pass gpu timed)
          (let ((times (submit-timed gpu encoder queries 2)))
            (destroy gpu (Query-Set-Object queries))
            (/ (elapsed-seconds times 0 1) (i64->f64 runs))))))

    ;; ---- Sinks and updates ----

    ;; A sink's buffer: its port's when it reads a computed port whole and
    ;; in order, in any shape, a copy otherwise; and a buffer to read it
    ;; back through.
    (define (sink-built (gpu G) (state (Pair Build (List Sink))) (view View))
      (→ (Pair Build (List Sink))) (∀ (G)) (⊨ (Gpu G))
      (let* ((b (● state first))
             (bytes (* (etype-bytes (etype-of view)) (element-count view)))
             (size (buffer-bytes (etype-of view) (element-count view)))
             (direct (and (whole-buffer? view)
                          (not (fill? view))
                          (pooled? (● view node kind))
                          (not (● b borrowing))))
             (made (if direct
                       (Pair b (view-buffer b view))
                       (let ((buffer (new-buffer gpu (string-append (● b label) "/sink") size)))
                         (Pair (copied-into gpu (made-buffer b "sink" buffer size) view buffer)
                               buffer))))
             (readback (create-buffer gpu (new Buffer-Descriptor
                                            (label (string-append (● b label) "/readback"))
                                            (size (i64->i32 size))
                                            (usage (list (Map-Read) (Copy-Dst)))))))
        (Pair (made-buffer (● made first) "readback" readback size)
              (Cons (new Sink (buffer (● made second)) (readback readback) (size bytes))
                    (● state second)))))

    ;; A view of a param written by this step needs its old contents. Make
    ;; that read a graph node, so it runs before any assignment. Computed
    ;; values already have their own buffers.
    (define (prepare-update (update (Pair View View)) (written (Table Bool))) (→ (Pair View View))
      (let ((target (● update first)) (value (● update second)))
        (match (● target node kind)
          ((Param name)
           (unless (identity? target)
             (panic (string-append "tensor lower: update must cover the whole param " name)))
           (unless (same-etype? (etype-of target) (etype-of value))
             (panic (string-append "tensor lower: cannot update " (etype-wgsl (etype-of target))
                                   " param " name " with " (etype-wgsl (etype-of value))))))
          (_ (panic "tensor lower: an update's target must be a whole param")))
        (unless (= (element-count target) (element-count value))
          (panic "tensor lower: an update's value is not its param's size"))
        (if (table-contains? written (● value node key))
            (Pair target (copy value))
            update)))

    ;; ---- In place ----

    ;; A map computing a whole update writes it into its param's own
    ;; buffer, sparing the copy after every node, where nothing could tell:
    ;; the map reads the param, if at all, only at the elements each thread
    ;; writes, and each thread loads all it needs before it stores (Map
    ;; text); no later node reads the param, whose old value is gone once
    ;; the map runs, and neither does a sink or another update's copy,
    ;; which run after every node; and the param has its buffer before
    ;; then. Training's Adam updates are such maps, and fusing makes each
    ;; param's three one map of three ports, each written in place.
    ;; Answered by the map's port, with the param it writes.
    (define (in-place-ports (assignments (List (Pair View View)))
                            (sinks (List View))
                            (order (List Node))
                            (last (Table I64)))
      (→ (Table View))
      (let ((at (positions order))
            (read-last (pinned-keys (append sinks (map (lambda (u) (● u second)) assignments)))))
        (fold-left (lambda (ports u)
                     (let ((key (port-key (● u second node) (● u second port))))
                       (if (and (not (table-contains? ports key))
                                (not (table-contains? read-last (● u first node key)))
                                (writes-in-place? (● u first) (● u second) at last))
                           (table-set ports key (● u first))
                           ports)))
                   (empty-table)
                   assignments)))

    ;; `order` with each update's map moved past the last node reading its
    ;; param, where nothing between reads what the map computes: a map
    ;; running before a reader of its param cannot write it in place, so
    ;; its value takes a buffer beside the param's and is copied in after
    ;; every node. A training step's scales were so, behind the rotations'
    ;; gradient, which reads them through the covariance's forward map: a
    ;; copy of 50 MB a step at 4,194,304 gaussians. Moving a node later
    ;; keeps the order topological when nothing it passes reads it.
    (define (deferred-updates (order (List Node)) (assignments (List (Pair View View))))
      (→ (List Node))
      (fold-left deferred order assignments))

    (define (deferred (order (List Node)) (u (Pair View View))) (→ (List Node))
      (let* ((m (● u second node))
             (from (table-ref-or (positions order) (● m key) -1))
             (until (table-ref-or (last-uses order) (● u first node key) -1))
             (between (take (list-drop order (+ from 1)) (max 0 (- until from)))))
        (if (and (match (● m kind)
                   ((Map _) #t)
                   (_ #f))
                 (>= from 0)
                 (> until from)
                 (not (any? (lambda (n) (any? (lambda (a) (= (● a node key) (● m key))) (● n args)))
                            between)))
            (append (take order from) (append between (Cons m (list-drop order (+ until 1)))))
            order)))

    ;; Each node's step in `order`.
    (define (positions (order (List Node))) (→ (Table I64))
      (fold-left (lambda (at pair) (table-set at (● pair second key) (● pair first)))
                 (empty-table)
                 (zip (iota (length order)) order)))

    (define (writes-in-place? (target View) (value View) (at (Table I64)) (last (Table I64)))
      (→ Bool)
      (let* ((n (● value node))
             (param (● target node key))
             (step (table-ref-or at (● n key) -1))
             (shape (● (port-of n (● value port)) shape)))
        (and (match (● n kind)
               ((Map _) #t)
               (_ #f))
             (whole-buffer? value)
             (< (table-ref-or at param step) step)
             (<= (table-ref-or last param -1) step)
             (every? (lambda (a)
                       (or (not (= (● a node key) param))
                           (and (whole-buffer? a) (equal-lists? (shape-of a) shape))))
                     (● n args)))))

    ;; Whether update `u`'s map writes it into its param.
    (define (written-in-place? (ports (Table View)) (u (Pair View View))) (→ Bool)
      (match (table-ref ports (port-key (● u second node) (● u second port)))
        ((Some target) (= (● target node key) (● u first node key)))
        ((None) #f)))

    ;; A map writing updates in place, as it is built: reading each param
    ;; through the port that writes it, which is the param's buffer, so its
    ;; kernel binds the buffer once and loads the param from that port
    ;; (`load`). WebGPU forbids a dispatch to bind a buffer it writes any
    ;; other way. Fusing counted on these bindings (fuse.sld, `bindings`),
    ;; so a map of more than eight is refused here, where it would fail.
    (define (reading-own-port (b Build) (n Node)) (→ Node)
      (let ((read (fold-left (lambda (n port) (reading-port b n (● port name))) n (● n ports))))
        (when (and (bodied? read) (> (+ (length (map-ports read)) (length (● read ports))) 8))
          (panic "tensor lower: a fused map binds more than eight buffers"))
        read))

    (define (reading-port (b Build) (n Node) (port String)) (→ Node)
      (match (table-ref (● b in-place) (port-key n port))
        ((Some target)
         (new Node
           (key (● n key))
           (kind (● n kind))
           (args (map (lambda (a)
                        (if (= (● a node key) (● target node key))
                            (new View (node n) (port port) (accessor (● a accessor)))
                            a))
                      (● n args)))
           (ports (● n ports))))
        ((None) n)))

    ;; Whether an argument is a port of the node itself, as one a map
    ;; writing an update in place reads its param through.
    (define (own-port? (n Node) (a View)) (→ Bool) (= (● a node key) (● n key)))

    ;; ---- Running ----

    (define (write-param (gpu G) (program Program) (name String) (data Bytes))
      (→ Unit)
      (∀ (G))
      (⊨ (Gpu G))
      (match (table-ref (● program params) name)
        ((Some binding)
         (unless (= (array-length data) (element-bytes (● binding port)))
           (panic (string-append "tensor: param " name " written with the wrong number of bytes")))
         (write-buffer gpu (● binding buffer) 0 (whole-words data (bytes-of (● binding port)))))
        ((None) (panic (string-append "tensor: the program has no param " name)))))

    ;; A param's buffer, for a host to copy into on the device, as from a
    ;; texture; and a sink's, for a pass that draws it. Either holds what
    ;; the last run that was submitted left.

    (define (param-buffer (program Program) (name String)) (→ Gpu-Buffer)
      (match (table-ref (● program params) name)
        ((Some binding) (● binding buffer))
        ((None) (panic (string-append "tensor: the program has no param " name)))))

    (define (sink-buffer (program Program) (k I64)) (→ Gpu-Buffer)
      (● (list-ref (● program sinks) k) buffer))

    ;; The program's steps encoded into the caller's compute pass, in order.
    (define (encode-steps (gpu G) (pass Gpu-Compute-Pass) (program Program))
      (→ Unit)
      (∀ (G))
      (⊨ (Gpu G))
      (for-each (lambda (step) (encode-step gpu pass step)) (● program steps)))

    ;; The program's steps in a compute pass of their own, submitted.
    (define (run-program (gpu G) (program Program)) (→ Unit) (∀ (G)) (⊨ (Gpu G))
      (run-steps gpu (● program steps)))

    (define (run-steps (gpu G) (steps (List Step))) (→ Unit) (∀ (G)) (⊨ (Gpu G))
      (let* ((encoder (create-command-encoder gpu)) (pass (begin-compute-pass gpu encoder)))
        (for-each (lambda (step) (encode-step gpu pass step)) steps)
        (end-compute-pass gpu pass)
        (submit gpu (list (finish gpu encoder)))))

    (define (encode-step (gpu G) (pass Gpu-Compute-Pass) (step Step)) (→ Unit) (∀ (G)) (⊨ (Gpu G))
      (match step
        ((Dispatch pipeline group x y _ _)
         (set-compute-pipeline gpu pass pipeline)
         (set-compute-bind-group gpu pass 0 group)
         (dispatch-workgroups gpu pass (i64->i32 x) (i64->i32 y) 1))
        ((Sorting sorter) (dispatch-sort gpu pass sorter))
        ((Scanning scan) (dispatch-scan gpu pass scan))))

    ;; Sink `k`'s bytes as the last run left them, its whole words copied
    ;; and read, and the padding of an odd number of halves dropped.
    (define (read-sink (gpu G) (program Program) (k I64)) (→ Bytes) (∀ (G)) (⊨ (Gpu G))
      (let* ((sink (list-ref (● program sinks) k))
             (size (● sink size))
             (words (i64->i32 (* 4 (quotient (+ size 3) 4)))))
        (if (= size 0)
            #u8()
            (let ((encoder (create-command-encoder gpu)))
              (copy-buffer-to-buffer gpu encoder (● sink buffer) 0 (● sink readback) 0 words)
              (submit gpu (list (finish gpu encoder)))
              (subarray (read-buffer gpu (● sink readback) 0 words) 0 size)))))

    ;; A param's bytes, through a buffer made for the reading.
    (define (read-param (gpu G) (program Program) (name String)) (→ Bytes) (∀ (G)) (⊨ (Gpu G))
      (match (table-ref (● program params) name)
        ((Some binding)
         (let* ((size (bytes-of (● binding port)))
                (readback (create-buffer gpu (new Buffer-Descriptor
                                               (label (string-append "read " name))
                                               (size (i64->i32 size))
                                               (usage (list (Map-Read) (Copy-Dst))))))
                (encoder (create-command-encoder gpu)))
           (copy-buffer-to-buffer gpu encoder (● binding buffer) 0 readback 0 (i64->i32 size))
           (submit gpu (list (finish gpu encoder)))
           (let ((data (read-buffer gpu readback 0 (i64->i32 size))))
             (destroy gpu (Buffer-Object readback))
             (subarray data 0 (element-bytes (● binding port))))))
        ((None) (panic (string-append "tensor: the program has no param " name)))))

    (define (release-program (gpu G) (program Program)) (→ Unit) (∀ (G)) (⊨ (Gpu G))
      (for-each (lambda (step)
                  (match step
                    ((Sorting sorter) (release-sorter gpu sorter))
                    ((Scanning scan) (release-scan gpu scan))
                    (_ (unit))))
                (● program steps))
      (for-each (lambda (object) (destroy gpu object)) (● program objects)))

    ;; ---- Growing ----

    ;; A copy of every param of a program, made on the device, so a host
    ;; can release the program and lower a larger one before giving the
    ;; params back: two programs' scratch need not fit at once.
    (record Stash
      ((params (Table Binding))))

    (define (stash-params (gpu G) (program Program)) (→ Stash) (∀ (G)) (⊨ (Gpu G))
      (let* ((encoder (create-command-encoder gpu))
             (copies (map (lambda (name)
                            (match (table-ref (● program params) name)
                              ((Some binding)
                               (let ((copy (new-buffer gpu (string-append "stash/" name)
                                                       (bytes-of (● binding port)))))
                                 (copy-buffer-to-buffer gpu encoder
                                                        (● binding buffer)
                                                        0
                                                        copy
                                                        0
                                                        (i64->i32 (bytes-of (● binding port))))
                                 (Pair name (new Binding (buffer copy) (port (● binding port))))))
                              ((None) (panic "tensor: a param went missing"))))
                          (table-keys (● program params)))))
        (submit gpu (list (finish gpu encoder)))
        (new Stash
          (params (fold-left (lambda (t pair) (table-set t (● pair first) (● pair second)))
                             (empty-table)
                             copies)))))

    ;; Each stashed param copied into the program's of the same name, as
    ;; much of it as both hold, and the stash destroyed.
    (define (unstash-params (gpu G) (stash Stash) (program Program)) (→ Unit) (∀ (G)) (⊨ (Gpu G))
      (let ((encoder (create-command-encoder gpu)))
        (for-each (lambda (name)
                    (match (Pair (table-ref (● stash params) name)
                                 (table-ref (● program params) name))
                      ((Pair (Some source) (Some target))
                       (copy-buffer-to-buffer gpu encoder
                                              (● source buffer)
                                              0
                                              (● target buffer)
                                              0
                                              (i64->i32 (min (bytes-of (● source port))
                                                             (bytes-of (● target port))))))
                      (_ (unit))))
                  (table-keys (● stash params)))
        (submit gpu (list (finish gpu encoder)))
        (for-each (lambda (name)
                    (match (table-ref (● stash params) name)
                      ((Some binding) (destroy gpu (Buffer-Object (● binding buffer))))
                      ((None) (unit))))
                  (table-keys (● stash params)))))

    ;; ---- Profiling ----

    ;; Each step's time on the device, in seconds, with its kernel's entry
    ;; and code naming a dispatch. Each step runs in a compute pass of its
    ;; own, whose timestamps are written as it begins and as it ends, and
    ;; every pass is in one submission, so the device runs the steps as a
    ;; run does, with nothing waiting between them; a pass boundary costs a
    ;; little that one pass would not. The device must have the
    ;; `timestamp-query` feature, and a browser rounds the times unless its
    ;; WebGPU developer features are on. A query set holds at most 4096
    ;; queries, so the steps are timed 2048 at a time.
    (define (profile-program (gpu G) (program Program))
      (→ (List (Pair String F64)))
      (∀ (G))
      (⊨ (Gpu G))
      (concatenate (map (lambda (steps) (timed-steps gpu steps)) (groups (● program steps) 2048))))

    (define (groups (items (List T)) (size I64)) (→ (List (List T))) (∀ (T))
      (if (null? items)
          (Nil)
          (Cons (take items (min size (length items)))
                (groups (list-drop items (min size (length items))) size))))

    ;; The steps, each in a timed pass of its own, then their times read.
    (define (timed-steps (gpu G) (steps (List Step)))
      (→ (List (Pair String F64)))
      (∀ (G))
      (⊨ (Gpu G))
      (let* ((count (length steps))
             (queries (create-query-set gpu (new Query-Set-Descriptor
                                              (label "profile")
                                              (count (i64->i32 (* 2 count))))))
             (writes (map (lambda (k) (step-writes queries k)) (iota count)))
             (encoder (create-command-encoder gpu)))
        (for-each (lambda (pair) (timed-step gpu encoder (● pair first) (● pair second)))
                  (zip writes steps))
        (let ((times (submit-timed gpu encoder queries (i64->i32 (* 2 count)))))
          (destroy gpu (Query-Set-Object queries))
          (map (lambda (pair)
                 (Pair (step-name (● pair second))
                       (elapsed-seconds times (● pair first beginning) (● pair first end))))
               (zip writes steps)))))

    ;; Step `k`'s pass writes query 2k as it begins and 2k + 1 as it ends.
    (define (step-writes (queries Gpu-Query-Set) (k I64)) (→ Timestamp-Writes)
      (new Timestamp-Writes
        (query-set queries)
        (beginning (i64->i32 (* 2 k)))
        (end (i64->i32 (+ (* 2 k) 1)))))

    (define (timed-step (gpu G)
                        (encoder Gpu-Command-Encoder)
                        (writes Timestamp-Writes)
                        (step Step))
      (→ Unit) (∀ (G)) (⊨ (Gpu G))
      (let ((pass (begin-timed-compute-pass gpu encoder writes)))
        (encode-step gpu pass step)
        (end-compute-pass gpu pass)))

    ;; The bytes of the buffers a program made, by use and size, the
    ;; largest first; its sorts and scans hold their own beside these.
    (define (program-memory (program Program)) (→ (List (Pair String I64)))
      (let ((totals (fold-left (lambda (t made)
                                 (let ((key (string-append (● made use)
                                                           " of "
                                                           (repr (● made size)))))
                                   (table-set t
                                              key
                                              (+ (● made size)
                                                 (match (table-ref t key)
                                                   ((Some total) total)
                                                   ((None) 0))))))
                               (empty-table)
                               (● program made))))
        (list-sort (lambda (a b) (> (● a second) (● b second)))
                   (map (lambda (key)
                          (Pair key (match (table-ref totals key)
                                      ((Some total) total)
                                      ((None) 0))))
                        (table-keys totals)))))

    (define (step-name (step Step)) (→ String)
      (match step
        ((Dispatch _ _ x y code entry)
         (string-append entry " over " (repr (* x y)) " workgroups\n" code))
        ((Sorting _) "a sort")
        ((Scanning _) "a scan")))

    ;; ---- Kernel text ----

    ;; WGSL for each generated kernel, every size a literal. A thread
    ;; kernel finds its element `i` across rows of workgroups.

    (define (u (value I64)) (→ String) (string-append (repr value) "u"))

    (define (storage (binding I64) (name String) (access String) (type String)) (→ String)
      (string-append "@group(0) @binding("
                     (repr binding)
                     ") var<storage, "
                     access
                     "> "
                     name
                     ": array<"
                     type
                     ">;\n"))

    (define (thread-kernel (declarations String) (count I64) (body String)) (→ String)
      (string-append declarations
                     "@compute @workgroup_size(256)\n"
                     "fn main(@builtin(global_invocation_id) gid: vec3u, @builtin(num_workgroups) nwg: vec3u) {\n"
                     "  let i = gid.y * nwg.x * 256u + gid.x;\n"
                     "  if (i >= " (u count) ") { return; }\n"
                     body
                     "}\n"))

    (define zero-code
      (→ String)
      (string-append (storage 0 "out" "read_write" "u32")
                     "@compute @workgroup_size(256)\n"
                     "fn main(@builtin(global_invocation_id) gid: vec3u, @builtin(num_workgroups) nwg: vec3u) {\n"
                     "  let i = gid.y * nwg.x * 256u + gid.x;\n"
                     "  if (i < arrayLength(&out)) { out[i] = 0u; }\n"
                     "}\n"))

    ;; WGSL's pow has a positive-base domain. At zero the exponent
    ;; determines the limit; at a negative base an integral exponent's
    ;; parity determines the sign. In particular x^0 is one even at zero.
    (define power-wgsl
      (→ String)
      (string-append "fn tensor_pow(x: f32, y: f32) -> f32 {\n"
                     "  if (y == 0.0 || x == 1.0) { return 1.0; }\n"
                     "  if (x > 0.0) { return pow(x, y); }\n"
                     "  let odd = abs(y) % 2.0 == 1.0;\n"
                     "  if (x == 0.0) {\n"
                     "    let bits = select(0u, 0x7f800000u, y < 0.0);\n"
                     "    return bitcast<f32>(bits | select(0u, bitcast<u32>(x), odd));\n"
                     "  }\n"
                     "  if (trunc(y) != y) { return bitcast<f32>(bitcast<u32>(x) | 0x7fc00000u); }\n"
                     "  let v = pow(abs(x), y);\n"
                     "  return select(v, -v, odd);\n"
                     "}\n"))

    ;; The error function in single precision, within 1.1 units in the
    ;; last place against the exact function, from a polynomial of |x|
    ;; below 0.9277 and of e^(-x^2 ...) above, after Norbert Juffa's
    ;; `erff`.
    (define erf-wgsl
      (→ String)
      (string-append "fn tensor_erf(a: f32) -> f32 {\n"
                     "  let t = abs(a);\n"
                     "  let s = a * a;\n"
                     "  if (t > 0.927734375) {\n"
                     "    var r = fma(-1.72853470e-5, t, 3.83197126e-4);\n"
                     "    let w = fma(-3.88396438e-3, t, 2.42546219e-2);\n"
                     "    r = fma(r, s, w);\n"
                     "    r = fma(r, t, -1.06777877e-1);\n"
                     "    r = fma(r, t, -6.34846687e-1);\n"
                     "    r = fma(r, t, -1.28717512e-1);\n"
                     "    r = fma(r, t, -t);\n"
                     "    return sign(a) * (1.0 - exp(r));\n"
                     "  }\n"
                     "  var r = -5.96761703e-4;\n"
                     "  r = fma(r, s, 4.99119423e-3);\n"
                     "  r = fma(r, s, -2.67681349e-2);\n"
                     "  r = fma(r, s, 1.12819925e-1);\n"
                     "  r = fma(r, s, -3.76125336e-1);\n"
                     "  r = fma(r, s, 1.28379166e-1);\n"
                     "  return fma(r, a, a);\n"
                     "}\n"))

    ;; A node's buffer arguments, read only, then its ports.
    (define (declared (n Node)) (→ String)
      (string-append
       (if (bodied? n) (string-append power-wgsl erf-wgsl) "")
       (string-join (map (lambda (pair)
                           (storage (● pair first)
                                    (string-append "a" (repr (● pair first)))
                                    "read"
                                    (etype-wgsl (etype-of (● pair second)))))
                         (bound-args n))
                    "")
       (string-join (map-indexed (lambda (j port)
                                   (storage (+ (first-port-binding n) j)
                                            (● port name)
                                            "read_write"
                                            (etype-wgsl (● port etype))))
                                 (● n ports))
                    "")))

    ;; The index of flat element `var` on each axis of `shape`.
    (define (indices (var String) (shape (List I64))) (→ (List String))
      (map-indexed (lambda (k pair)
                     (let ((over (if (= (● pair second) 1)
                                     var
                                     (string-append "(" var " / " (u (● pair second)) ")"))))
                       (if (= k 0) over (string-append "(" over " % " (u (● pair first)) ")"))))
                   (zip shape (contiguous-pitch shape))))

    ;; The address of the element at `index` under an accessor; an axis of
    ;; pitch 0 adds nothing.
    (define (address (a Accessor) (index (List String))) (→ String)
      (let ((terms (filter-map (lambda (k)
                                 (let ((pitch (list-ref (● a pitch) k)))
                                   (if (= pitch 0)
                                       (None)
                                       (Some (if (= pitch 1)
                                                 (list-ref index k)
                                                 (string-append (list-ref index k)
                                                                " * "
                                                                (u pitch)))))))
                               (iota (length index)))))
        (string-append "(" (string-join (Cons (u (● a offset)) terms) " + ") ")")))

    ;; The address of flat element `var` of a view over its own shape.
    (define (flat-address (a Accessor) (var String)) (→ String)
      (if (equal-pitches? (● a pitch) (contiguous-pitch (● a shape)))
          (string-append "(" (u (● a offset)) " + " var ")")
          (address a (indices var (● a shape)))))

    (define (equal-pitches? (a (List I64)) (b (List I64))) (→ Bool)
      (every? (lambda (pair) (= (● pair first) (● pair second))) (zip a b)))

    ;; Argument `k` of a node at `at`: a literal for a `Fill`, and the
    ;; port's own variable for one of the node's own ports.
    (define (load (n Node) (k I64) (at String)) (→ String)
      (let ((a (list-ref (● n args) k)))
        (match (● a node kind)
          ((Fill value) (literal (etype-of a) value))
          (_ (if (own-port? n a)
                 (string-append (● a port) "[" at "]")
                 (string-append "a" (repr (arg-binding n k)) "[" at "]"))))))

    ;; A value as its type holds it, as the evaluator rounds it: a float
    ;; rounded to single precision or to a half, an integer wrapped to 32
    ;; bits. WGSL refuses a literal its type cannot hold, an infinity or
    ;; NaN among them, and a module refused makes the whole pass invalid,
    ;; so that every sink reads zeros: a fill and a body refuse one where
    ;; they are built (`finite-in?`).
    (define (literal (etype Etype) (value F64)) (→ String)
      (match etype
        ((Float) (float-literal etype value))
        ((Half) (float-literal etype value))
        ((Unsigned) (u (modulo (f64->i64 value) 4294967296)))
        ((Signed)
         (string-append "i32("
                        (repr (- (modulo (+ (f64->i64 value) 2147483648) 4294967296) 2147483648))
                        ")"))))

    (define (float-literal (etype Etype) (value F64)) (→ String)
      (unless (finite-in? etype value)
        (panic (string-append "tensor lower: no "
                              (etype-wgsl etype)
                              " literal for "
                              (f64->string value))))
      (string-append (etype-wgsl etype)
                     "("
                     (f64->string (rounded-to etype value))
                     ")"))

    ;; A copy of a view, dense, from binding 0 to binding 1.
    (define (copy-code (view View)) (→ String)
      (let ((type (etype-wgsl (etype-of view))))
        (thread-kernel (string-append (if (fill? view) "" (storage 0 "a0" "read" type))
                                      (storage 1 "out" "read_write" type))
                       (element-count view)
                       (string-append "  out[i] = "
                                      (match (● view node kind)
                                        ((Fill value) (literal (etype-of view) value))
                                        (_ (string-append "a0["
                                                          (flat-address (● view accessor) "i")
                                                          "]")))
                                      ";\n"))))

    ;; A thread an output element, or a map's tile: maps, fills, gathers,
    ;; concats and small reductions.
    (define (thread-code (n Node)) (→ String)
      (let ((out (port-of n default-port)))
        (thread-kernel (declared n)
                       (threads n)
                       (match (● n kind)
                         ((Fill value)
                          (string-append "  out[i] = " (literal (● out etype) value) ";\n"))
                         ((Map bodies) (map-statements n bodies))
                         ((Gather) (gather-text n))
                         ((Concat axis) (concat-text n axis))
                         ((Reduce op span _) (small-reduce-text n op span))
                         (_ (panic "tensor lower: no thread kernel for this node"))))))

    ;; Argument k of a node at thread i, at index t of its load's tile.
    (define (operand (n Node) (k I64) (t (List I64))) (→ String)
      (load n k (flat-address (tile-element (● (list-ref (● n args) k) accessor) t) "i")))

    ;; Index t of a view's trailing axes, as an accessor over its leading
    ;; ones: its offset moved there.
    (define (tile-element (a Accessor) (t (List I64))) (→ Accessor)
      (let ((lead (- (length (● a shape)) (length t))))
        (new Accessor
          (offset (fold-left +
                             (● a offset)
                             (map (lambda (pair) (* (● pair first) (● pair second)))
                                  (zip (list-drop (● a pitch) lead) t))))
          (shape (take (● a shape) lead))
          (pitch (take (● a pitch) lead)))))

    ;; ---- Map text ----

    ;; The statements so far, the last first; each expression's name by
    ;; its text; how many names were made, which numbers the next; and the
    ;; names of each choice of zero computed in an `if`, by its
    ;; condition's name and its value's text.
    (record Lets
      ((statements (List String))
       (names (Table String))
       (count I64)
       (choices (Table (List String)))))

    ;; A map's bodies as statements of element i of its leading axes: a
    ;; `let` for each distinct load and operation of any of them, and for
    ;; each element of its tile, numbered in the order the bodies need
    ;; them; then each element of each port's tile there, body k's into
    ;; port k, every store after every load, so that a port written in
    ;; place has loaded its param. A load reads its argument's elements
    ;; there, through the argument's accessor. An expression fusing copied
    ;; into two places, or two bodies, is computed once, and no expression
    ;; nests another, so a fused body of hundreds stays within what a
    ;; shader compiler parses.
    (define (map-statements (n Node) (bodies (List Expr))) (→ String)
      (let ((done (bodies-text (lambda (k t) (operand n k t)) bodies)))
        (string-append (string-join (● done first) "")
                       (string-join
                        (map (lambda (pair) (port-stores (● pair first) (● pair second)))
                             (zip (● n ports) (● done second)))
                        ""))))

    (define (port-stores (port Port) (names (List String))) (→ String)
      (string-join
       (map-indexed (lambda (j name) (stored (● port name) (length names) j name)) names)
       ""))

    ;; Element j of a tile of `size` elements of `port`, at thread i's tile.
    (define (stored (port String) (size I64) (j I64) (name String)) (→ String)
      (if (= size 1)
          (string-append "  " port "[i] = " name ";\n")
          (string-append "  " port "[i * " (u size) " + " (u j) "] = " name ";\n")))

    ;; A body's statements, in order, and the names of its value's
    ;; elements, each load of argument k at index t of its tile reading
    ;; what `element` answers for k and t.
    (define (body-text (element (Fn I64 (List I64) → String)) (body Expr))
      (→ (Pair (List String) (List String)))
      (let ((done (bodies-text element (list body))))
        (Pair (● done first) (list-ref (● done second) 0))))

    ;; Bodies' statements, sharing every `let`, and each body's names.
    (define (bodies-text (element (Fn I64 (List I64) → String)) (bodies (List Expr)))
      (→ (Pair (List String) (List (List String))))
      (let ((done (fold-left (lambda (state body)
                               (let ((next (named element body (● state first))))
                                 (Pair (● next first) (Cons (● next second) (● state second)))))
                             (Pair (new Lets
                                     (statements (Nil))
                                     (names (empty-table))
                                     (count 0)
                                     (choices (empty-table))) (Nil))
                             bodies)))
        (Pair (reverse (● done first statements)) (reverse (● done second)))))

    ;; What names each element of `e`'s value, with the lets that compute
    ;; them: a literal stands for itself.
    (define (named (element (Fn I64 (List I64) → String)) (e Expr) (lets Lets))
      (→ (Pair Lets (List String)))
      (match e
        ((Load k _ tile) (lets-for lets (map (lambda (t) (element k t)) (tile-indices tile))))
        ((Literal value etype) (Pair lets (list (literal etype value))))
        ((Apply op operands etype tile)
         (if (guardable? op operands)
             (choice element op operands etype tile lets)
             (applied element op operands etype tile lets)))))

    ;; An operation's elements' names, its operands named first.
    (define (applied (element (Fn I64 (List I64) → String))
                     (op Op)
                     (operands (List Expr))
                     (etype Etype)
                     (tile (List I64))
                     (lets Lets))
      (→ (Pair Lets (List String)))
      (let ((args (fold-left (lambda (state o)
                               (let ((next (named element o (● state first))))
                                 (Pair (● next first)
                                       (append (● state second) (list (● next second))))))
                             (Pair lets (Nil))
                             operands)))
        (applied-names (● args first) op (● args second) operands etype tile)))

    ;; ---- Guards ----

    ;; A value where a condition holds and zero where it does not, the
    ;; condition one value however wide the value, as a tile of copies of
    ;; one value is once named: the value is computed inside an `if`, so
    ;; an element the condition culls, such as a gaussian off the screen,
    ;; reads and computes nothing for it, however deep the choice sits in
    ;; a fused body.
    (define (guardable? (op Op) (operands (List Expr))) (→ Bool)
      (match op
        ((Select) (zero-expr? (list-ref operands 2)))
        (_ #f)))

    (define (one-name? (names (List String))) (→ Bool)
      (every? (lambda (n) (= n (list-ref names 0))) names))

    ;; A choice of zero whose condition is one value takes the names a
    ;; choice of that condition and value already has, or a guard's. Fusing
    ;; copies a map into each place that reads it, as each degree of the
    ;; splats' harmonics reads their basis, so one choice can meet lowering
    ;; several times, and what one guard names inside its `if` the next
    ;; cannot see. Any other choice selects each element.
    (define (choice (element (Fn I64 (List I64) → String))
                    (op Op)
                    (operands (List Expr))
                    (etype Etype)
                    (tile (List I64))
                    (lets Lets))
      (→ (Pair Lets (List String)))
      (let ((tested (named element (list-ref operands 0) lets))
            (value (list-ref operands 1)))
        ;; A guard writes one result per element of its true branch. A
        ;; scalar chosen against a tile of zeros must broadcast as a select.
        (if (and (equal-lists? (expr-tile value) tile)
                 (not (null? (● tested second)))
                 (one-name? (● tested second)))
            (let ((key (string-append (list-ref (● tested second) 0) " ? " (expr-text value))))
              (match (table-ref (● tested first choices) key)
                ((Some names) (Pair (● tested first) names))
                ((None) (chosen key (guarded element tested (list-ref operands 0) value etype)))))
            (applied element op operands etype tile lets))))

    ;; `done`, its names kept as those of the choice `key`.
    (define (chosen (key String) (done (Pair Lets (List String)))) (→ (Pair Lets (List String)))
      (Pair (Lets-choices-set (● done first)
                              (table-set (● done first choices) key (● done second)))
            (● done second)))

    (define (zero-expr? (e Expr)) (→ Bool)
      (match e
        ((Literal value _) (= value 0.0))
        ((Apply (Pack) operands _ _) (every? zero-expr? operands))
        (_ #f)))

    ;; The choice's statements: the condition's lets where they were, a
    ;; `var` of zero for each element of the value, and an `if` holding the
    ;; value's lets and setting the vars. The names made inside the `if`,
    ;; and the choices, are its own, so what comes after makes its own
    ;; again; only the vars are seen after it.
    (define (guarded (element (Fn I64 (List I64) → String))
                     (tested (Pair Lets (List String)))
                     (condition Expr)
                     (value Expr)
                     (etype Etype))
      (→ (Pair Lets (List String)))
      (let* ((outer (● tested first))
             (inner (named element
                           value
                           (new Lets
                             (statements (Nil))
                             (names (● outer names))
                             (count (● outer count))
                             (choices (● outer choices)))))
             (results (map (lambda (j) (string-append "v" (repr (+ (● inner first count) j))))
                           (iota (length (● inner second)))))
             (type (etype-wgsl etype)))
        (Pair (new Lets
                (statements (Cons (string-append
                                   (string-concatenate
                                    (map (lambda (r)
                                           (string-append "  var " r ": " type " = "
                                                          (literal etype 0.0) ";\n"))
                                         results))
                                   "  if ("
                                   (unequal-text (list-ref (● tested second) 0)
                                                 (literal (expr-etype condition) 0.0))
                                   ") {\n"
                                   (string-concatenate (reverse (● inner first statements)))
                                   (string-concatenate
                                    (map (lambda (pair)
                                           (string-append "  "
                                                          (● pair first)
                                                          " = "
                                                          (● pair second)
                                                          ";\n"))
                                         (zip results (● inner second))))
                                   "  }\n")
                                  (● outer statements)))
                (names (● outer names))
                (count (+ (● inner first count) (length results)))
                (choices (● outer choices))) results)))

    ;; An operation's elements' names: a tile's own operations rearrange
    ;; or combine their operands' names; any other applies to each element,
    ;; a value's one name standing for every element.
    (define (applied-names (lets Lets)
                           (op Op)
                           (names (List (List String)))
                           (operands (List Expr))
                           (etype Etype)
                           (tile (List I64)))
      (→ (Pair Lets (List String)))
      (let ((from (expr-etype (list-ref operands 0)))
            (at (lambda (ns j) (if (= (length ns) 1) (list-ref ns 0) (list-ref ns j)))))
        (match op
          ((Pack) (Pair lets (concatenate names)))
          ((Pick indices)
           (Pair lets (map (lambda (j) (list-ref (list-ref names 0) j)) indices)))
          ((Halves)
           (lets-for lets
                     (concatenate (map (lambda (word)
                                         (list (string-append "unpack2x16float(" word ").x")
                                               (string-append "unpack2x16float(" word ").y")))
                                       (list-ref names 0)))))
          ((Product)
           (lets-for lets
                     (product-texts (list-ref names 0)
                                    (list-ref names 1)
                                    (expr-tile (list-ref operands 1)))))
          ((Fold combining)
           (lets-for lets (list (fold-left (lambda (acc name) (combine combining acc name))
                                           (list-ref (list-ref names 0) 0)
                                           (list-drop (list-ref names 0) 1)))))
          (_ (lets-for lets
                       (map (lambda (j)
                              (applied-text op (map (lambda (ns) (at ns j)) names) from etype))
                            (iota (product tile))))))))

    ;; The names of texts' values, each a new `let` the first time.
    (define (lets-for (lets Lets) (texts (List String))) (→ (Pair Lets (List String)))
      (let ((done (fold-left (lambda (state text)
                               (let ((next (let-for (● state first) text)))
                                 (Pair (● next first) (Cons (● next second) (● state second)))))
                             (Pair lets (Nil))
                             texts)))
        (Pair (● done first) (reverse (● done second)))))

    ;; Each element of a's tile, (m, k) or a row of k, by b's, (k, c),
    ;; row by row: a sum of products, in order.
    (define (product-texts (a (List String)) (b (List String)) (tb (List I64))) (→ (List String))
      (let ((k (list-ref tb 0)) (c (list-ref tb 1)))
        (map (lambda (at)
               (string-append
                "("
                (string-join (map (lambda (j)
                                    (string-append (list-ref a (+ (* (quotient at c) k) j))
                                                   " * "
                                                   (list-ref b (+ (* j c) (remainder at c)))))
                                  (iota k))
                             " + ")
                ")"))
             (iota (* (quotient (length a) k) c)))))

    ;; The name of the value `text` computes, a new `let` the first time.
    (define (let-for (lets Lets) (text String)) (→ (Pair Lets String))
      (match (table-ref (● lets names) text)
        ((Some name) (Pair lets name))
        ((None)
         (let ((name (string-append "v" (repr (● lets count)))))
           (Pair (new Lets
                   (statements (Cons (string-append "  let " name " = " text ";\n")
                                     (● lets statements)))
                   (names (table-set (● lets names) text name))
                   (count (+ (● lets count) 1))
                   (choices (● lets choices))) name)))))

    ;; A NaN differs from every float, including itself. Some devices
    ;; implement floating-point != as an ordered comparison.
    (define (unequal-text (a String) (b String)) (→ String)
      (string-append "!(" a " == " b ")"))

    ;; An operation on its operands' text, of type `from-etype`, answering
    ;; `to-etype`. A shift takes its amount's low five bits, as WGSL does
    ;; at run time; WGSL refuses a constant amount of 32 or more. `tanh`
    ;; takes its operand within 10 of 0, past which it is 1 in either
    ;; precision and an implementation through e^2x would overflow. The
    ;; error function and a power of halves are computed in floats
    ;; (`erf-wgsl`, `power-wgsl`), whose constants a half cannot hold, and
    ;; a conversion to halves converts a float, so that one past 65504 is
    ;; the infinity of its sign wherever it comes from.
    (define (applied-text (op Op) (operands (List String)) (from-etype Etype) (to-etype Etype))
      (→ String)
      (let* ((a (list-ref operands 0))
             (b (if (> (length operands) 1) (list-ref operands 1) ""))
             (from (etype-wgsl from-etype))
             (to (etype-wgsl to-etype))
             (infix (lambda (symbol) (string-append "(" a " " symbol " " b ")")))
             (call (lambda (name) (string-append name "(" a ")")))
             (truth (lambda (test) (string-append "select(" to "(0), " to "(1), " test ")"))))
        (match op
          ((Neg) (string-append "(" from "(0) - " a ")"))
          ((Exp) (call "exp"))
          ((Sigmoid)
           (let ((z (string-append "exp(-abs(" a "))")) (one (string-append to "(1)")))
             (string-append "(select(" one ", " z ", " a " < " to "(0)) / (" one " + " z "))")))
          ((Tanh) (string-append "tanh(clamp(" a ", " to "(-10), " to "(10)))"))
          ((Erf) (as-type to-etype (string-append "tensor_erf(" (as-type (Float) a) ")")))
          ((Log) (call "log"))
          ((Sqrt) (call "sqrt"))
          ((Sin) (call "sin"))
          ((Cos) (call "cos"))
          ((Abs) (call "abs"))
          ((Floor) (call "floor"))
          ((Round) (call "round"))
          ((Sign) (call "sign"))
          ((Add) (infix "+"))
          ((Sub) (infix "-"))
          ((Mul) (infix "*"))
          ((Div) (infix "/"))
          ((Pow)
           (as-type to-etype
                    (string-append "tensor_pow("
                                   (as-type (Float) a)
                                   ", "
                                   (as-type (Float) b)
                                   ")")))
          ((Max) (string-append "max(" a ", " b ")"))
          ((Min) (string-append "min(" a ", " b ")"))
          ((Less) (truth (infix "<")))
          ((Less-Equal) (truth (infix "<=")))
          ((Greater) (truth (infix ">")))
          ((Greater-Equal) (truth (infix ">=")))
          ((Equal) (truth (infix "==")))
          ((Not-Equal) (truth (unequal-text a b)))
          ((Bit-And) (infix "&"))
          ((Bit-Or) (infix "|"))
          ((Bit-Xor) (infix "^"))
          ((Shift-Left) (string-append "(" a " << (u32(" b ") & 31u))"))
          ((Shift-Right) (string-append "(" a " >> (u32(" b ") & 31u))"))
          ((Select)
           (string-append "select(" (list-ref operands 2) ", " b ", "
                          (unequal-text a (string-append from "(0)")) ")"))
          ((Convert _)
           (if (and (same-etype? to-etype (Half)) (not (same-etype? from-etype (Half))))
               (string-append "f16(" (as-type (Float) a) ")")
               (string-append to "(" a ")")))
          ((Bitcast _) (string-append "bitcast<" to ">(" a ")"))
          (_ (panic "tensor lower: a tile's own operation applied to each element")))))

    ;; `text` as a value of `etype`, by WGSL's conversion, which keeps a
    ;; value of that type as it is.
    (define (as-type (etype Etype) (text String)) (→ String)
      (string-append (etype-wgsl etype) "(" text ")"))

    ;; ---- Row text ----

    ;; Thread i a row: a kept row writes its index at its place, the
    ;; flags' exclusive sum there, and a row at or past the count writes
    ;; 0 at its own; the last row's place and flag give the count, which
    ;; the first thread writes.
    (define (compact-code (n Node)) (→ String)
      (let* ((flags (list-ref (● n args) 0))
             (sums (list-ref (● n args) 1))
             (rows (element-count flags))
             (flag (lambda (at) (load n 0 (address (● flags accessor) (list at)))))
             (place (lambda (at) (load n 1 (address (● sums accessor) (list at))))))
        (thread-kernel (declared n)
                       rows
                       (string-append "  let kept = " (place (u (- rows 1)))
                                      " + " (flag (u (- rows 1))) ";\n"
                                      "  if (i == 0u) { count[0] = kept; }\n"
                                      "  if (" (flag "i") " != 0u) { ids[" (place "i") "] = i; }\n"
                                      "  if (i >= kept) { ids[i] = 0u; }\n"
                                      "  live[i] = select(0.0, 1.0, i < kept);\n"))))

    ;; Output row r is source row indices[r].
    (define (gather-text (n Node)) (→ String)
      (let* ((source (list-ref (● n args) 0))
             (index (indices "i" (● (port-of n default-port) shape)))
             (row (string-append "u32("
                                 (load n
                                       1
                                       (address (● (list-ref (● n args) 1) accessor)
                                                (list (list-ref index 0))))
                                 ")")))
        (string-append "  out[i] = "
                       (load n 0 (address (● source accessor) (Cons row (list-tail index 1))))
                       ";\n")))

    ;; The output's index on the joined axis picks the argument whose span
    ;; holds it.
    (define (concat-text (n Node) (axis I64)) (→ String)
      (let ((index (indices "i" (● (port-of n default-port) shape))))
        (string-append "  let c = " (list-ref index axis) ";\n"
                       (string-join (map-indexed (lambda (k span)
                                                   (string-append (if (= k 0) "  if" " else if")
                                                                  " (c < "
                                                                  (u (+ (● span first)
                                                                        (● span second)))
                                                                  ") { out[i] = "
                                                                  (load n
                                                                        k
                                                                        (address
                                                                         (● (list-ref (● n args) k)
                                                                            accessor)
                                                                         (map-indexed
                                                                          (lambda (j text)
                                                                            (if (= j axis)
                                                                                (string-append
                                                                                 "(c - "
                                                                                 (u (● span first))
                                                                                 ")")
                                                                                text))
                                                                          index)))
                                                                  "; }"))
                                                 (spans-of (● n args) axis))
                                    "")
                       "\n")))

    ;; Where each view starts on `axis` when they are joined, and its size.
    (define (spans-of (views (List View)) (axis I64)) (→ (List (Pair I64 I64)))
      (reverse (● (fold-left (lambda (state v)
                               (let ((size (list-ref (shape-of v) axis)))
                                 (Pair (Cons (Pair (● state second) size)
                                             (● state first)) (+ (● state second) size))))
                             (Pair (Nil) 0)
                             views)
                  first)))

    ;; Source row r added to output row indices[r], word by word, by a
    ;; compare-and-swap loop for floats.
    (define (scatter-code (n Node)) (→ String)
      (let* ((source (list-ref (● n args) 0))
             (out (port-of n default-port))
             (etype (● out etype))
             (index (indices "i" (shape-of source)))
             (row (string-append "u32("
                                 (load n
                                       1
                                       (address (● (list-ref (● n args) 1) accessor)
                                                (list (list-ref index 0))))
                                 ")"))
             (target (address (dense-accessor (● out shape)) (Cons row (list-tail index 1))))
             (value (load n 0 (flat-address (● source accessor) "i"))))
        (thread-kernel
         (string-append (if (fill? source) "" (storage 0 "a0" "read" (etype-wgsl etype)))
                        (if (fill? (list-ref (● n args) 1)) "" (storage 1 "a1" "read" "u32"))
                        (storage 2 "out" "read_write" (match etype
                                                        ((Signed) "atomic<i32>")
                                                        (_ "atomic<u32>"))))
         (element-count source)
         (match etype
           ((Half) (panic "tensor lower: a scatter adds halves as floats"))
           ((Float) (string-append "  let at = " target ";\n"
                                   "  let v = " value ";\n"
                                   "  var old = atomicLoad(&out[at]);\n"
                                   "  loop {\n"
                                   "    let r = atomicCompareExchangeWeak(&out[at], old, bitcast<u32>(bitcast<f32>(old) + v));\n"
                                   "    if (r.exchanged) { break; }\n"
                                   "    old = r.old_value;\n"
                                   "  }\n"))
           (_ (string-append "  atomicAdd(&out[" target "], " value ");\n"))))))

    ;; g's element at index written to `accessor`'s address of it.
    (define (place-code (n Node) (accessor Accessor)) (→ String)
      (let ((g (list-ref (● n args) 0)))
        (thread-kernel (declared n)
                       (element-count g)
                       (string-append "  out[" (address accessor (indices "i" (shape-of g))) "] = "
                                      (load n 0 (flat-address (● g accessor) "i")) ";\n"))))

    ;; ---- Reduction text ----

    (define (combine (op Reduction) (a String) (b String)) (→ String)
      (match op
        ((Sum) (string-append "(" a " + " b ")"))
        ((Largest) (string-append "max(" a ", " b ")"))
        ((Smallest) (string-append "min(" a ", " b ")"))))

    ;; What a reduction starts from: 0, or the type's least or largest
    ;; value, a float's finite one.
    (define (identity-of (op Reduction) (etype Etype)) (→ String)
      (match op
        ((Sum) (string-append (etype-wgsl etype) "(0)"))
        ((Largest) (match etype
                     ((Float) "-0x1.fffffep+127f")
                     ((Half) "f16(-65504)")
                     ((Unsigned) "0u")
                     ((Signed) "i32(-2147483648)")))
        ((Smallest) (match etype
                      ((Float) "0x1.fffffep+127f")
                      ((Half) "f16(65504)")
                      ((Unsigned) "4294967295u")
                      ((Signed) "i32(2147483647)")))))

    ;; Argument k's element j of output o's span, at index t of the load's
    ;; tile: o's index over the port's axes, then j's over the span's,
    ;; through its accessor.
    (define (span-address (n Node) (span (List I64)) (k I64) (o String) (j String) (t (List I64)))
      (→ String)
      (address (tile-element (● (list-ref (● n args) k) accessor) t)
               (append (indices o (● (port-of n default-port) shape)) (indices j span))))

    ;; A reduction's body at element j of output o's span: its statements,
    ;; indented by `indent`, and the name of its value.
    (define (span-body (n Node) (o String) (j String) (indent String)) (→ (Pair String String))
      (match (● n kind)
        ((Reduce _ span body)
         (let ((done (body-text (lambda (k t) (load n k (span-address n span k o j t))) body)))
           (Pair (string-join (map (lambda (s) (string-append indent s)) (● done first)) "")
                 (list-ref (● done second) 0))))
        (_ (panic "tensor lower: a span body of a node not a reduction"))))

    (define (small-reduce-text (n Node) (op Reduction) (span (List I64))) (→ String)
      (let ((element (span-body n "i" "j" "  ")))
        (string-append "  var acc = " (identity-of op (● (port-of n default-port) etype)) ";\n"
                       "  for (var j = 0u; j < " (u (product span)) "; j++) {\n"
                       (● element first)
                       "    acc = " (combine op "acc" (● element second)) ";\n"
                       "  }\n"
                       "  out[i] = acc;\n")))

    ;; A workgroup a part of an output's span: each thread combines up to
    ;; 16 elements, then the workgroup's 256 combine pairwise. The first
    ;; level computes the body over the node's arguments; later ones read
    ;; the parts below, densely, from binding 0.
    (define (level-code (n Node) (op Reduction) (outputs I64) (span I64) (parts I64) (partial Bool))
      (→ String)
      (let* ((etype (● (port-of n default-port) etype))
             (type (etype-wgsl etype))
             (element (if partial
                          (Pair "" (string-append "a0[o * " (u span) " + j]"))
                          (span-body n "o" "j" "        "))))
        (string-append
         (if partial
             (string-append (storage 0 "a0" "read" type) (storage 1 "out" "read_write" type))
             (declared n))
         "var<workgroup> lane: array<" type ", 256>;\n"
         "@compute @workgroup_size(256)\n"
         "fn main(@builtin(workgroup_id) wid: vec3u, @builtin(num_workgroups) nwg: vec3u, @builtin(local_invocation_index) t: u32) {\n"
         "  let g = wid.y * nwg.x + wid.x;\n"
         "  let o = g / " (u parts) ";\n"
         "  let part = g % " (u parts) ";\n"
         "  var acc = " (identity-of op etype) ";\n"
         "  if (g < " (u (* outputs parts)) ") {\n"
         "    for (var r = 0u; r < 16u; r++) {\n"
         "      let j = part * 4096u + r * 256u + t;\n"
         "      if (j < " (u span) ") {\n"
         (● element first)
         "        acc = " (combine op "acc" (● element second)) ";\n"
         "      }\n"
         "    }\n"
         "  }\n"
         "  lane[t] = acc;\n"
         "  workgroupBarrier();\n"
         "  for (var s = 128u; s > 0u; s = s >> 1u) {\n"
         "    if (t < s) { lane[t] = " (combine op "lane[t]" "lane[t + s]") "; }\n"
         "    workgroupBarrier();\n"
         "  }\n"
         "  if (t == 0u && g < " (u (* outputs parts)) ") { out[g] = lane[0]; }\n"
         "}\n")))

    ;; ---- Fusing maps ----

    ;; Fusing maps, as Resin's `fuse_elementwise` fuses its dispatches: a map
    ;; whose argument another map computes takes that map's body in place of
    ;; the load, so one kernel computes both, and the producer's buffer is not
    ;; written unless something else reads it. Fusing rewrites a program's
    ;; graph: it answers views of the same values, computed by fewer nodes,
    ;; for `lower` to lower as it lowers any graph.
    ;;
    ;;   (let ((fused (fuse-program sinks updates)))
    ;;     (lower gpu "step" (● fused first) (● fused second)))
    ;;
    ;; A producer is inlined into each map that reads it, through that map's
    ;; view of its port: its loads are seen through the view, which must keep
    ;; to the port's axes (`seen-through`). A map of tiles, as a small matrix
    ;; product is, computes a tile once, so the view must read whole tiles of
    ;; it, and a map of values reading one so becomes a map of those tiles to
    ;; take it in (`at-tiles`). Bodies stay within 256 distinct expressions,
    ;; and a kernel within the eight storage buffers every device allows. A
    ;; reduction's body takes in maps as a map's does, so a large matrix
    ;; product computes its products as it sums them; but nothing takes in a
    ;; reduction, whose port is written. Any other node reads its arguments'
    ;; buffers as before, so a gather, a concat, a sort or a custom kernel
    ;; keeps the map that feeds it.
    ;;
    ;; Fusing plans from the roots down: a map takes in what it can, from its
    ;; first argument on, until nothing more fits, before anything it reads
    ;; takes in anything, so what it took in never leaves it too wide for the
    ;; map reading it. A producer that several kernels take in is computed in
    ;; each, reading what it reads in each, and what it reads stays alive
    ;; until the last of them, so one read more than once is taken in only
    ;; where that reads and holds no more than its own kernel and buffer would
    ;; (`worth-taking?`). That weighs every node reading a producer, so a
    ;; program's sinks and updates are fused together.
    ;;
    ;; A producer whose port is kept anyway, an update's value, a sink, or a
    ;; buffer a later kernel reads, is computed by its own kernel even where a
    ;; map reads it. A map reading it whole, at the elements each of its
    ;; threads computes, takes it in and writes its port too, a port of its
    ;; own, so the producer needs no kernel, where nothing that runs before
    ;; that map reads it (`writable?`): Adam's update of a param reads the
    ;; moments it updates, and the three become one kernel of three ports.

    ;; ---- Rewriting ----

    ;; A map or a reduction being fused: the axes its bodies are computed
    ;; at, a map's ports' leading axes or a reduction's port's and its
    ;; span's; its own body, then one for each producer it writes too, in
    ;; `written`'s order; the producers it took in that nothing else
    ;; reads, whose reads are its own; and the arguments the bodies load.
    (record Fusing
      ((node Node)
       (lead (List I64))
       (bodies (List Expr))
       (written (List Node))
       (taken (List Node))
       (args (List View))))

    ;; What fusing decided, from the roots down: the nodes still read, by
    ;; key, what each such map or reduction took in, and the producers a
    ;; kernel writes, which have no kernel of their own.
    (record Plan
      ((read (Table Bool))
       (bodies (Table Fusing))
       (written (Table Bool))))

    ;; A node as fusing built it, and the port of it that sees what a view
    ;; of the old node's port saw: a producer a kernel writes is a port of
    ;; that kernel's node.
    (record Made-Node
      ((node Node)
       (port (Option String))))

    ;; The roots, each a view of its node fused, in order: planned from the
    ;; roots down, then built from the leaves up.
    (define (fuse (roots (List View))) (→ (List View)) (fused-with roots (empty-table)))

    ;; A program's sinks and updates fused as one graph: each update's
    ;; value fused, its param, a leaf, kept.
    (define (fuse-program (sinks (List View)) (updates (List (Pair View View))))
      (→ (Pair (List View) (List (Pair View View))))
      (let ((fused (fused-with (append sinks (map (lambda (u) (● u second)) updates))
                               (update-targets updates))))
        (Pair (take fused (length sinks))
              (map (lambda (pair) (Pair (● pair first first) (● pair second)))
                   (zip updates (list-drop fused (length sinks)))))))

    (define (fused-with (roots (List View)) (targets (Table Node))) (→ (List View))
      (let* ((order (toposort roots))
             (graph (graph-of order roots targets))
             (plan (fold-left (lambda (plan n) (planned graph plan n))
                              (new Plan
                                (read (marked (empty-table) roots))
                                (bodies (empty-table))
                                (written (empty-table)))
                              (reverse order)))
             (done (fold-left (lambda (done n) (built plan done n)) (empty-table) order)))
        (map (lambda (r) (rewritten done r)) roots)))

    ;; The param each update writes, by the key of the node whose whole
    ;; port is its value: what a kernel writing that port may write in
    ;; place (`bindings`).
    (define (update-targets (updates (List (Pair View View)))) (→ (Table Node))
      (fold-left (lambda (t u)
                   (if (identity? (● u second))
                       (table-set t (● u second node key) (● u first node))
                       t))
                 (empty-table)
                 updates))

    ;; A node still read, planned after all that read it: a map or a
    ;; reduction takes in what its body can, and then what it reads is
    ;; read; any other reads its arguments. A producer a kernel writes was
    ;; planned with that kernel.
    (define (planned (graph Graph) (plan Plan) (n Node)) (→ Plan)
      (if (and (table-contains? (● plan read) (● n key))
               (not (table-contains? (● plan written) (● n key))))
          (match (body-of n)
            ((Some body)
             (let ((taken (absorbed graph
                                    (● plan read)
                                    (place-in (● graph places) n)
                                    (new Fusing
                                      (node n)
                                      (lead (lead-of n))
                                      (bodies (list body))
                                      (written (Nil))
                                      (taken (Nil))
                                      (args (● n args))))))
               (new Plan
                 (read (marked (● plan read) (● taken args)))
                 (bodies (table-set (● plan bodies) (● n key) taken))
                 (written (fold-left (lambda (t w) (table-set t (● w key) #t))
                                     (● plan written)
                                     (● taken written))))))
            ((None) (Plan-read-set plan (marked (● plan read) (● n args)))))
          plan))

    ;; The body a node fuses from: a map's, when it has one, or a
    ;; reduction's. A map of several bodies is fusing's own making.
    (define (body-of (n Node)) (→ (Option Expr))
      (match (● n kind)
        ((Map bodies) (one-body bodies))
        ((Reduce _ _ body) (Some body))
        (_ (None))))

    (define (one-body (bodies (List Expr))) (→ (Option Expr))
      (match bodies
        ((Cons body (Nil)) (Some body))
        (_ (None))))

    ;; The axes a body is computed at: a map's port's leading axes, before
    ;; its body's tile; a reduction's port's axes and its span's.
    (define (lead-of (n Node)) (→ (List I64))
      (let ((shape (● (port-of n default-port) shape)))
        (match (● n kind)
          ((Map bodies) (take shape (- (length shape) (length (expr-tile (list-ref bodies 0))))))
          ((Reduce _ span _) (append shape span))
          (_ shape))))

    (define (marked (read (Table Bool)) (views (List View))) (→ (Table Bool))
      (fold-left (lambda (t v) (table-set t (● v node key) #t)) read views))

    ;; A node still read, built after what it reads: a map or a reduction
    ;; over the bodies it took in, any other over its arguments rebuilt.
    ;; A producer a kernel writes is read by nothing before that kernel,
    ;; which makes it a port when it is built.
    (define (built (plan Plan) (done (Table Made-Node)) (n Node)) (→ (Table Made-Node))
      (cond ((table-contains? (● plan written) (● n key)) done)
            ((not (table-contains? (● plan read) (● n key))) done)
            (else
             (match (table-ref (● plan bodies) (● n key))
               ((Some taken) (built-fused done n taken))
               ((None)
                (table-set done
                           (● n key)
                           (new Made-Node
                             (node (with-args n (map (lambda (a) (rewritten done a)) (● n args))))
                             (port (None)))))))))

    ;; A kernel's node, and each producer it writes as its port k + 1.
    (define (built-fused (done (Table Made-Node)) (n Node) (taken Fusing)) (→ (Table Made-Node))
      (let ((m (rebuilt n (● taken bodies) (map (lambda (a) (rewritten done a)) (● taken args)))))
        (fold-left (lambda (done pair)
                     (table-set done
                                (● pair second key)
                                (new Made-Node
                                  (node m)
                                  (port (Some (map-port-name (● pair first)))))))
                   (table-set done (● n key) (new Made-Node (node m) (port (None))))
                   (zip (map (lambda (k) (+ k 1)) (iota (length (● taken written))))
                        (● taken written)))))

    ;; A map or a reduction as `n` is, over `bodies` and `args`: a map at
    ;; its port's axes before the first body's tile, which may now be
    ;; larger, with a port for each body.
    (define (rebuilt (n Node) (bodies (List Expr)) (args (List View))) (→ Node)
      (let ((shape (● (port-of n default-port) shape)) (body (list-ref bodies 0)))
        (match (● n kind)
          ((Map _)
           (mapped-ports bodies args (take shape (- (length shape) (length (expr-tile body))))))
          ((Reduce op span _) (● (reduced op body args shape span) node))
          (_ (panic "fuse: only a map or a reduction takes in a body")))))

    ;; A view of a node, now of its rewritten node: a rewritten map has
    ;; the same port, so the view sees the same elements, and a producer a
    ;; kernel writes is that kernel's port.
    (define (rewritten (done (Table Made-Node)) (view View)) (→ View)
      (match (table-ref done (● view node key))
        ((Some made)
         (new View
           (node (● made node))
           (port (match (● made port)
                   ((Some port) port)
                   ((None) (● view port))))
           (accessor (● view accessor))))
        ((None) (panic "fuse: a node rewritten before its arguments"))))

    ;; ---- The graph as given ----

    ;; Each node's place in the order lowering runs it, and what reads
    ;; each, by key: what sharing weighs. The roots are read at `end`,
    ;; after every node, and `targets` holds the param each update writes,
    ;; by its value's node.
    (record Graph
      ((places (Table I64))
       (readers (Table (List Reader)))
       (end I64)
       (targets (Table Node))))

    ;; A node reading another: its place, and how many of the other's
    ;; elements its views of it see. The roots are read whole at the end,
    ;; since their ports are kept.
    (record Reader
      ((place I64)
       (seen I64)))

    (define (graph-of (order (List Node)) (roots (List View)) (targets (Table Node))) (→ Graph)
      (let* ((places (fold-left (lambda (t pair) (table-set t (● pair second key) (● pair first)))
                                (empty-table)
                                (zip (iota (length order)) order)))
             (read (fold-left (lambda (t n) (read-by t (place-in places n) (● n args)))
                              (empty-table)
                              order)))
        (new Graph
          (places places)
          (readers (read-by read (length order) roots))
          (end (length order))
          (targets targets))))

    ;; `readers` with a node at `place` reading `views`, each distinct view
    ;; once.
    (define (read-by (readers (Table (List Reader))) (place I64) (views (List View)))
      (→ (Table (List Reader)))
      (fold-left (lambda (t v)
                   (table-set t
                              (● v node key)
                              (Cons (new Reader (place place) (seen (product (shape-of v))))
                                    (readers-of t (● v node)))))
                 readers
                 (fold-left (lambda (seen v)
                              (if (any? (lambda (s) (= (view-key s) (view-key v))) seen)
                                  seen
                                  (append seen (list v))))
                            (Nil)
                            views)))

    (define (readers-of (readers (Table (List Reader))) (n Node)) (→ (List Reader))
      (match (table-ref readers (● n key))
        ((Some those) those)
        ((None) (Nil))))

    (define (place-in (places (Table I64)) (n Node)) (→ I64)
      (match (table-ref places (● n key))
        ((Some place) place)
        ((None) (panic "fuse: a node out of order"))))

    ;; ---- Taking in producers ----

    ;; A body, of the kernel at `place`, with each producer it can take
    ;; in taken in, until none can be; `kept` holds the nodes the kernels
    ;; planned before it read.
    (define (absorbed (graph Graph) (kept (Table Bool)) (place I64) (f Fusing)) (→ Fusing)
      (match (first-taken graph kept place f 0)
        ((Some next) (absorbed graph kept place next))
        ((None) f)))

    ;; The bodies with the first producer from argument k on taken in
    ;; that the kernel can write, or that fits and is worth taking in.
    (define (first-taken (graph Graph) (kept (Table Bool)) (place I64) (f Fusing) (k I64))
      (→ (Option Fusing))
      (if (>= k (length (● f args)))
          (None)
          (or-taken (taken-at graph kept place f k)
                    (lambda () (first-taken graph kept place f (+ k 1))))))

    ;; Argument k's producer written as well as taken in where the kernel
    ;; can write it, which computes nothing twice and spares its kernel;
    ;; else taken in where that fits and is worth it.
    (define (taken-at (graph Graph) (kept (Table Bool)) (place I64) (f Fusing) (k I64))
      (→ (Option Fusing))
      (or-taken (if (writable? graph kept place f k) (written-in graph kept place f k) (None))
                (lambda ()
                  (match (taking-in graph place f k (None))
                    ((Some next)
                     (if (worth-taking? graph
                                        kept
                                        place
                                        (● (list-ref (● f args) k) node)
                                        (● f args)
                                        (● next args))
                         (Some next)
                         (None)))
                    ((None) (None))))))

    ;; Argument k's producer taken in and written, fused first as its own
    ;; kernel would be: what it takes in that nothing else reads comes in
    ;; with it, so the kernel's limits weigh what the kernel will bind,
    ;; and the reads of what it took in are the kernel's.
    (define (written-in (graph Graph) (kept (Table Bool)) (place I64) (f Fusing) (k I64))
      (→ (Option Fusing))
      (let* ((v (list-ref (● f args) k))
             (p (● v node))
             (own (absorbed graph kept (place-in (● graph places) p) (unfused p))))
        (taking-in graph
                   place
                   (if (null? (● own written))
                       (new Fusing
                         (node (● f node))
                         (lead (● f lead))
                         (bodies (● f bodies))
                         (written (● f written))
                         (taken (append (● f taken) (● own taken)))
                         (args (map-indexed (lambda (j a)
                                              (if (= j k)
                                                  (new View
                                                    (node (rebuilt p (● own bodies) (● own args)))
                                                    (port (● v port))
                                                    (accessor (● v accessor)))
                                                  a))
                                            (● f args))))
                       f)
                   k
                   (Some p))))

    ;; A map of one body as it is, before it takes anything in.
    (define (unfused (n Node)) (→ Fusing)
      (new Fusing
        (node n)
        (lead (lead-of n))
        (bodies (match (body-of n)
                  ((Some body) (list body))
                  ((None) (panic "fuse: a producer written has no body"))))
        (written (Nil))
        (taken (Nil))
        (args (● n args))))

    (define (or-taken (taken (Option Fusing)) (otherwise (Fn → (Option Fusing))))
      (→ (Option Fusing))
      (match taken
        ((Some _) taken)
        ((None) (otherwise))))

    ;; The bodies with argument k's producer inlined, each load of it a
    ;; tile of the axes after the bodies': computed a tile at a time first,
    ;; when it reads a map of tiles a whole tile at a time (`at-tiles`).
    ;; Written, as `writes` says, the producer's body is one more, its port
    ;; the kernel's; taken in and read by nothing else, its reads are the
    ;; kernel's.
    (define (taking-in (graph Graph) (place I64) (f Fusing) (k I64) (writes (Option Node)))
      (→ (Option Fusing))
      (let* ((v (list-ref (● f args) k))
             (at (at-tiles f v))
             (tile (list-drop (shape-of v) (length (● at lead)))))
        (match (inlined (● at bodies) (● f args) k tile (some-node? writes))
          ((Some next)
           (let ((taken (new Fusing
                          (node (● f node))
                          (lead (● at lead))
                          (bodies (● next first))
                          (written (match writes
                                     ((Some w) (append (● f written) (list w)))
                                     ((None) (● f written))))
                          (taken (if (and (not (some-node? writes))
                                          (read-only-by? graph place f (● v node)))
                                     (append (● f taken) (list (● v node)))
                                     (● f taken)))
                          (args (● next second)))))
             (if (within-limits? graph place taken) (Some taken) (None))))
          ((None) (None)))))

    (define (some-node? (n (Option Node))) (→ Bool)
      (match n
        ((Some _) #t)
        ((None) #f)))

    ;; The bodies and arguments with argument k's producer inlined, when
    ;; it is a map whose loads can be seen through the view of it, which
    ;; is loaded as `tile`s. Argument k's loads become the producer's body,
    ;; whose loads read the producer's arguments as the view sees them,
    ;; after the others; `writing` adds that body as the last.
    (define (inlined (bodies (List Expr))
                     (args (List View))
                     (k I64)
                     (tile (List I64))
                     (writing Bool))
      (→ (Option (Pair (List Expr) (List View))))
      (let ((v (list-ref args k)))
        (match (single-body (● v node))
          ((Some inner)
           (match (as-loaded v inner tile)
             ((Some through)
              (let* ((base (- (length args) 1))
                     (moved (map-loads (● through first)
                                       (lambda (j etype tile) (Load (+ base j) etype tile))))
                     (renumbered (lambda (body)
                                   (map-loads body
                                              (lambda (j etype tile)
                                                (cond ((= j k) moved)
                                                      ((> j k) (Load (- j 1) etype tile))
                                                      (else (Load j etype tile))))))))
                (let ((next (append (map renumbered bodies) (if writing (list moved) (Nil)))))
                  (if (> (tree-size next) largest-tree)
                      (None)
                      (Some (distinct next
                                      (append (append (take args k) (list-drop args (+ k 1)))
                                              (● through second))))))))
             ((None) (None))))
          ((None) (None)))))

    ;; A map's body, when it has one.
    (define (single-body (n Node)) (→ (Option Expr))
      (match (● n kind)
        ((Map bodies) (one-body bodies))
        (_ (None))))

    ;; ---- Writing producers ----

    ;; Whether the map at `place` can write argument k's producer as well
    ;; as take it in, so that the producer needs no kernel of its own: a
    ;; map of one body, read whole and in order, so that each thread
    ;; computes the producer's elements it loads; through no other view;
    ;; kept, its port read by a kernel planned before or by the roots; and
    ;; read by nothing but what the kernel takes in or writes already and
    ;; what runs after it, which reads the port the kernel wrote. So the
    ;; backward pass reads what the forward pass computed for itself
    ;; anyway, from the forward's kernel, and the step of bicycle's
    ;; training at 7,000 runs 25 fewer kernels.
    (define (writable? (graph Graph) (kept (Table Bool)) (place I64) (f Fusing) (k I64)) (→ Bool)
      (let* ((v (list-ref (● f args) k))
             (producer (● v node))
             (readers (readers-of (● graph readers) producer)))
        (and (map-kind? (● f node))
             (some-body? producer)
             (identity? v)
             (every? (lambda (a)
                       (or (= (view-key a) (view-key v))
                           (not (= (● a node key) (● producer key)))))
                     (● f args))
             (every? (lambda (r) (or (> (● r place) place) (in-kernel? graph place f (● r place))))
                     readers)
             (table-contains? kept (● producer key)))))

    (define (some-body? (n Node)) (→ Bool)
      (match (single-body n)
        ((Some _) #t)
        ((None) #f)))

    ;; Whether a reader at `at` is the kernel at `place`: the kernel
    ;; itself, a producer it writes, or one it took in that nothing else
    ;; reads.
    (define (in-kernel? (graph Graph) (place I64) (f Fusing) (at I64)) (→ Bool)
      (or (= at place)
          (any? (lambda (n) (= at (place-in (● graph places) n)))
                (append (● f written) (● f taken)))))

    ;; Whether nothing but the kernel at `place` reads a node.
    (define (read-only-by? (graph Graph) (place I64) (f Fusing) (n Node)) (→ Bool)
      (every? (lambda (r) (in-kernel? graph place f (● r place))) (readers-of (● graph readers) n)))

    ;; ---- Tiles ----

    ;; A map of values that reads a map of tiles a whole tile at a time,
    ;; over its port's last axes, computed a tile of those axes at a time,
    ;; so that it can take that map in; any other body as it is.
    (define (at-tiles (f Fusing) (a View)) (→ Fusing)
      (match (if (and (map-kind? (● f node)) (every? untiled? (● f bodies)))
                 (tile-reading (● f lead) a)
                 (None))
        ((Some tile)
         (Fusing-bodies-set
          (Fusing-lead-set f (take (● f lead) (- (length (● f lead)) (length tile))))
          (map (lambda (body) (lifted body tile)) (● f bodies))))
        ((None) f)))

    ;; The fewest of `lead`'s last axes at which a view of a map of tiles
    ;; reads whole tiles of it.
    (define (tile-reading (lead (List I64)) (a View)) (→ (Option (List I64)))
      (match (single-body (● a node))
        ((Some inner)
         (if (null? (expr-tile inner))
             (None)
             (find (lambda (tile)
                     (match (tile-view (● a accessor) (product (expr-tile inner)) tile)
                       ((Some _) #t)
                       ((None) #f)))
                   (map (lambda (j) (list-drop lead (- (length lead) (+ j 1))))
                        (iota (length lead))))))
        ((None) (None))))

    ;; A producer's body as a load of `tile`s through `v` sees it, with
    ;; the producer's arguments as that load sees them. A body of values,
    ;; with no tile in it, is computed at each element the load reads, so
    ;; it becomes the same operations on tiles, its arguments seen through
    ;; the load's view. A body of tiles is computed once a tile, so the
    ;; view must read whole tiles of the port and, within each, the same
    ;; places, which a pick takes; its arguments are seen through the
    ;; view's steps over the port's leading axes, each keeping its tile.
    (define (as-loaded (v View) (inner Expr) (tile (List I64))) (→ (Option (Pair Expr (List View))))
      (let ((args (● v node args)) (shape (● (port-of (● v node) (● v port)) shape)))
        (if (untiled? inner)
            (match (seen-all args (lambda (a) (seen-through (● a accessor) (● v accessor) shape)))
              ((Some views) (Some (Pair (lifted inner tile) views)))
              ((None) (None)))
            (let ((lead (take shape (- (length shape) (length (expr-tile inner))))))
              (match (tile-view (● v accessor) (product (expr-tile inner)) tile)
                ((Some split)
                 (match (seen-all args
                                  (lambda (a) (seen-leading (● a accessor) (● split first) lead)))
                   ((Some views)
                    (Some (Pair (picked inner (● split second) tile) views)))
                   ((None) (None))))
                ((None) (None)))))))

    ;; Whether no expression of a body is a tile.
    (define (untiled? (e Expr)) (→ Bool)
      (and (null? (expr-tile e))
           (match e
             ((Apply _ operands _ _) (every? untiled? operands))
             (_ #t))))

    ;; A body of values as the same operations on tiles, each load reading
    ;; a tile and each literal standing for every element.
    (define (lifted (e Expr) (tile (List I64))) (→ Expr)
      (match e
        ((Load k etype _) (Load k etype tile))
        ((Literal _ _) e)
        ((Apply op operands etype _)
         (Apply op (map (lambda (o) (lifted o tile)) operands) etype tile))))

    ;; A body of tiles as a load reading `places` of each, as `tile`s.
    (define (picked (e Expr) (places (List I64)) (tile (List I64))) (→ Expr)
      (if (and (same-list? tile (expr-tile e)) (same-list? places (iota (length places))))
          e
          (Apply (Pick places) (list e) (expr-etype e) tile)))

    ;; A view, read as `tile`s, of a port of tiles of `size` elements: its
    ;; steps over the port's leading axes, which must be whole tiles, an
    ;; axis of one element taking no step, and the places in a tile its
    ;; tile reads, which must stay inside one.
    (define (tile-view (a Accessor) (size I64) (tile (List I64)))
      (→ (Option (Pair Accessor (List I64))))
      (if (= size 0)
          (None)
          (let* ((lead (- (length (● a shape)) (length tile)))
                 (steps (map (lambda (pair) (if (= (● pair second) 1) 0 (● pair first)))
                             (zip (take (● a pitch) lead) (take (● a shape) lead))))
                 (places (map (lambda (t)
                                (+ (remainder (● a offset) size)
                                   (dot (list-drop (● a pitch) lead) t)))
                              (tile-indices tile))))
            (if (and (every? (lambda (p) (= (remainder p size) 0)) steps)
                     (every? (lambda (p) (< p size)) places))
                (Some (Pair (new Accessor
                              (offset (quotient (● a offset) size))
                              (shape (take (● a shape) lead))
                              (pitch (map (lambda (p) (quotient p size)) steps))) places))
                (None)))))

    ;; An argument a producer of tiles reads through `inner`, at `lead`
    ;; followed by its own tile, seen through `outer`'s steps over `lead`.
    (define (seen-leading (inner Accessor) (outer Accessor) (lead (List I64))) (→ (Option Accessor))
      (let ((r (length lead)))
        (match (seen-through (new Accessor
                               (offset (● inner offset))
                               (shape lead)
                               (pitch (take (● inner pitch) r)))
                             outer
                             lead)
          ((Some s)
           (Some (new Accessor
                   (offset (● s offset))
                   (shape (append (● s shape) (list-drop (● inner shape) r)))
                   (pitch (append (● s pitch) (list-drop (● inner pitch) r))))))
          ((None) (None)))))

    ;; The producer's arguments, each seen as `see` sees it, if each can be.
    (define (seen-all (inner (List View)) (see (Fn View → (Option Accessor))))
      (→ (Option (List View)))
      (fold-right (lambda (a rest)
                    (match rest
                      ((Some views)
                       (match (see a)
                         ((Some accessor) (Some (Cons (View-accessor-set a accessor) views)))
                         ((None) (None))))
                      ((None) (None))))
                  (Some (Nil))
                  inner))

    ;; ---- Sharing ----

    ;; A kernel taking in a producer reads what the producer reads, in
    ;; place of its port, and that may be more: a pick of one element of
    ;; each tile of a product reads every tile the product reads. It is
    ;; worth it where, were every reader to take the producer in, so that
    ;; its own kernel goes, they would read no more than they save: what
    ;; one adds to its reads, times the readers, is at most what the
    ;; producer's kernel reads and writes. A producer a kernel planned
    ;; before keeps is computed anyway, at its first place in the fused
    ;; order, so it is taken in only where that reads less than its port.
    ;;
    ;; Taking in a producer whose readers see each of its elements at most
    ;; once computes nothing twice. One read more is computed in each
    ;; kernel taking it in, and the buffers it reads stay alive until that
    ;; kernel: from the producer's place, where it would read them as a
    ;; kernel of its own, to the reader's. It is taken in only where those
    ;; buffers hold no more bytes for those steps than its own would. A
    ;; buffer the kernel binds already, or that a node there or later
    ;; reads, costs nothing.
    (define (worth-taking? (graph Graph)
                           (kept (Table Bool))
                           (place I64)
                           (producer Node)
                           (args (List View))
                           (taken (List View)))
      (→ Bool)
      (and (reads-no-more? graph kept producer args taken)
           (or (not (shared? graph producer)) (holds-no-more? graph place producer args))))

    (define (reads-no-more? (graph Graph)
                            (kept (Table Bool))
                            (producer Node)
                            (args (List View))
                            (taken (List View)))
      (→ Bool)
      (let ((added (- (reads taken) (reads args))))
        (if (table-contains? kept (● producer key))
            (< added 0)
            (<= (* added (reader-count graph producer))
                (+ (reads (● producer args)) (port-elements producer))))))

    (define (holds-no-more? (graph Graph) (place I64) (producer Node) (args (List View))) (→ Bool)
      (let ((made (place-in (● graph places) producer)))
        (<= (kept-alive graph made place producer args) (* (port-bytes producer) (- place made)))))

    ;; The kernels reading a node, each counted once however many views
    ;; of it it reads.
    (define (reader-count (graph Graph) (n Node)) (→ I64)
      (length (delete-duplicates (lambda (a b) (= a b))
                                 (map (lambda (r) (● r place)) (readers-of (● graph readers) n)))))

    ;; Whether what reads a node sees more elements than it has.
    (define (shared? (graph Graph) (n Node)) (→ Bool)
      (> (fold-left + 0 (map (lambda (r) (● r seen)) (readers-of (● graph readers) n)))
         (port-elements n)))

    ;; Bytes times steps: what the buffers under `producer` add, kept
    ;; alive from `made` to `place` by a kernel binding `args`.
    (define (kept-alive (graph Graph) (made I64) (place I64) (producer Node) (args (List View)))
      (→ I64)
      (fold-left + 0
                 (map (lambda (n)
                        (if (any? (lambda (a) (= (● a node key) (● n key))) args)
                            0
                            (* (port-bytes n) (max 0 (- place (max made (last-read graph n)))))))
                      (table-values (buffers-under graph producer (empty-table))))))

    (define (last-read (graph Graph) (n Node)) (→ I64)
      (fold-left (lambda (last r) (max last (● r place))) -1 (readers-of (● graph readers) n)))

    ;; The pooled buffers a map reads, by key, directly or through the maps
    ;; it alone reads, which are taken in with it. A map others read too
    ;; is a buffer here: whether it is taken in is weighed in its own
    ;; turn, but each kernel reading it keeps what it reads alive.
    (define (buffers-under (graph Graph) (n Node) (found (Table Node))) (→ (Table Node))
      (fold-left (lambda (found a)
                   (let ((m (● a node)))
                     (cond ((or (table-contains? found (● m key)) (not (pooled-node? m))) found)
                           ((and (map-kind? m) (not (shared? graph m)))
                            (buffers-under graph m found))
                           (else (table-set found (● m key) m)))))
                 found
                 (● n args)))

    (define (map-kind? (n Node)) (→ Bool)
      (match (● n kind)
        ((Map _) #t)
        (_ #f)))

    ;; Whether a node's ports are in buffers lowering pools: a param's,
    ;; a constant's and a fill's are not.
    (define (pooled-node? (n Node)) (→ Bool)
      (match (● n kind)
        ((Param _) #f)
        ((Constant _ _) #f)
        ((Fill _) #f)
        (_ #t)))

    (define (port-elements (n Node)) (→ I64)
      (fold-left + 0 (map (lambda (p) (product (● p shape))) (● n ports))))

    (define (port-bytes (n Node)) (→ I64) (fold-left + 0 (map element-bytes (● n ports))))

    ;; ---- Reads ----

    ;; The elements a kernel reads of the buffers its arguments view, each
    ;; buffer once, as far as its views of it span: a view stepping a few
    ;; elements at a time touches every line of memory it passes, so a
    ;; pick of one element of each tile reads all of them.
    (define (reads (args (List View))) (→ I64)
      (fold-left + 0 (table-values (fold-left widest (empty-table) args))))

    (define (widest (spans (Table I64)) (a View)) (→ (Table I64))
      (let ((name (port-name a)))
        (table-set spans
                   name
                   (match (table-ref spans name)
                     ((Some s) (max s (span a)))
                     ((None) (span a))))))

    ;; The elements from a view's first to its last, within its port.
    (define (span (v View)) (→ I64)
      (min (product (● (port-of (● v node) (● v port)) shape))
           (fold-left + 1
                      (map (lambda (pair) (* (abs (● pair first)) (max 0 (- (● pair second) 1))))
                           (zip (● v accessor pitch) (● v accessor shape))))))

    ;; ---- Limits ----

    ;; Bodies of at most 256 distinct expressions in all, an expression
    ;; inlined twice counted once, since lowering names each once: so the
    ;; text a kernel holds is bounded, as Resin bounds a fused tree, and a
    ;; producer read by several of a body's expressions, as the harmonics'
    ;; basis by each degree's product, is still taken in. And at most the
    ;; eight storage buffers every device lets a kernel bind, its ports
    ;; among them (`bindings`).
    ;;
    ;; A body is a tree, which fusing, lowering and a node's key walk whole,
    ;; so a body also stays within `largest-tree` expressions counted as a
    ;; tree, once each place it occurs: a chain whose every step reads the
    ;; last three times triples a step, and fusing 12 steps took 4.3
    ;; seconds. Training's largest body is 1,890.
    (define largest-tree (→ I64) 65536)

    ;; The bodies' expressions counted as a tree, up to just past
    ;; `largest-tree`, so counting a larger one stops there.
    (define (tree-size (bodies (List Expr))) (→ I64)
      (fold-left (lambda (n body) (counted body n)) 0 bodies))

    (define (counted (e Expr) (n I64)) (→ I64)
      (if (> n largest-tree)
          n
          (match e
            ((Apply _ operands _ _) (fold-left (lambda (n o) (counted o n)) (+ n 1) operands))
            (_ (+ n 1)))))

    (define (within-limits? (graph Graph) (place I64) (f Fusing)) (→ Bool)
      (and (<= (distinct-size (● f bodies)) 256) (<= (bindings graph place f) 8)))

    ;; The buffers a kernel binds: one a port, and one for each buffer its
    ;; arguments see, but for a param a port writes in place, which is
    ;; that port's. Lowering writes an update's port into its param in
    ;; place where the param is read only by that kernel, as it reads it
    ;; here, at the elements each thread writes (lower.sld, "In place");
    ;; counting on that only for a param nothing else reads, such as
    ;; Adam's moments, keeps the count no lower than lowering's.
    (define (bindings (graph Graph) (place I64) (f Fusing)) (→ I64)
      (let ((owners (Cons (● f node) (● f written))))
        (+ (length owners)
           (buffer-count
            (filter (lambda (a) (not (fused-in-place? graph place f owners a))) (● f args))))))

    ;; Whether argument `a` is a param one of the kernel's ports writes in
    ;; place: the target of an update whose value is that port, seen whole
    ;; in the port's shape, and read only by the kernel.
    (define (fused-in-place? (graph Graph) (place I64) (f Fusing) (owners (List Node)) (a View))
      (→ Bool)
      (and (whole-buffer? a)
           (any? (lambda (owner)
                   (match (table-ref (● graph targets) (● owner key))
                     ((Some param)
                      (and (= (● param key) (● a node key))
                           (equal-lists? (shape-of a) (● (port-of owner default-port) shape))
                           (read-only-by? graph place f param)))
                     ((None) #f)))
                 owners)))


    ;; The expressions of the bodies, each counted once however often it
    ;; occurs, as lowering names each distinct value once.
    (define (distinct-size (bodies (List Expr))) (→ I64)
      (● (fold-left (lambda (names body) (● (expression-name body names) first))
                    (new Names (numbers (empty-table)) (count 0))
                    bodies)
         count))

    ;; The distinct expressions met so far, each numbered by its text.
    (record Names
      ((numbers (Table I64))
       (count I64)))

    ;; An expression's name among `names`, which knows each distinct
    ;; expression by its operation and its operands' names: a new number
    ;; the first time, so a name stays short however deep the expression.
    (define (expression-name (e Expr) (names Names)) (→ (Pair Names String))
      (match e
        ((Apply op operands _ tile)
         (let ((inner (fold-left (lambda (state o)
                                   (let ((next (expression-name o (● state first))))
                                     (Pair (● next first) (Cons (● next second) (● state second)))))
                                 (Pair names (Nil))
                                 operands)))
           (named-once (● inner first)
                       (string-append (op-text op)
                                      " "
                                      (string-join (reverse (● inner second)) " ")
                                      ":"
                                      (string-join (map repr tile) "x")))))
        ((Load k _ tile)
         (named-once names (string-append "$" (repr k) ":" (string-join (map repr tile) "x"))))
        ((Literal value etype)
         (named-once names (string-append (f64->string value) (etype-wgsl etype))))))

    (define (named-once (names Names) (text String)) (→ (Pair Names String))
      (match (table-ref (● names numbers) text)
        ((Some number) (Pair names (string-append "#" (repr number))))
        ((None)
         (Pair (new Names
                 (numbers (table-set (● names numbers) text (● names count)))
                 (count (+ (● names count) 1))) (string-append "#" (repr (● names count)))))))

    (define (buffer-count (args (List View))) (→ I64)
      (length
       (table-keys (fold-left (lambda (t a) (table-set t (port-name a) #t)) (empty-table) args))))

    (define (port-name (view View)) (→ String)
      (string-append (● view node key) "." (● view port)))

    ;; ---- Loads in order ----

    ;; Bodies and their arguments with each view loaded once: equal views
    ;; are one argument, numbered in the order the bodies first load them,
    ;; depth first, as Resin numbers a fused tree's free loads.
    (define (distinct (bodies (List Expr)) (args (List View))) (→ (Pair (List Expr) (List View)))
      (let* ((order (fold-left (lambda (seen body) (first-loads body args seen)) (Nil) bodies))
             (index
              (fold-left (lambda (t pair) (table-set t (view-key (● pair second)) (● pair first)))
                         (empty-table)
                         (zip (iota (length order)) order))))
        (Pair (map (lambda (body)
                     (map-loads body
                                (lambda (k etype tile)
                                  (match (table-ref index (view-key (list-ref args k)))
                                    ((Some j) (Load j etype tile))
                                    ((None) (panic "fuse: a load of no argument"))))))
                   bodies) order)))

    ;; The views a body loads, each once, in the order it first loads them.
    (define (first-loads (e Expr) (args (List View)) (seen (List View))) (→ (List View))
      (match e
        ((Load k _ _)
         (let ((v (list-ref args k)))
           (if (any? (lambda (s) (= (view-key s) (view-key v))) seen)
               seen
               (append seen (list v)))))
        ((Literal _ _) seen)
        ((Apply _ operands _ _)
         (fold-left (lambda (seen o) (first-loads o args seen)) seen operands))))

    ;; ---- Views of views ----

    ;; A consumer sees a producer's port, dense in `shape`, through
    ;; `outer`; the producer read an argument through `inner`, of that
    ;; shape. The consumer's element is the producer's at the coordinate
    ;; outer's address names, so it reads the argument through inner at
    ;; that coordinate: a view of a view. That is an accessor when each
    ;; axis of outer steps along the port's axes without carrying from one
    ;; into the next, as broadcasting, permuting, narrowing, squeezing and
    ;; splitting an axis do; or when inner is dense, so that every address
    ;; passes through unchanged. A view that merges axes of a port its
    ;; producer read through a strided view is not an accessor, and that
    ;; producer stays a node.
    (define (seen-through (inner Accessor) (outer Accessor) (shape (List I64)))
      (→ (Option Accessor))
      (cond ((same-list? (● inner pitch) (contiguous-pitch shape))
             (Some (new Accessor
                     (offset (+ (● inner offset) (● outer offset)))
                     (shape (● outer shape))
                     (pitch (● outer pitch)))))
            ((member? 0 shape) (None))
            (else (let ((start (coordinates (● outer offset) shape))
                        (steps (map (lambda (p) (coordinates p shape)) (● outer pitch))))
                    (if (inside? start steps (● outer shape) shape)
                        (Some (new Accessor
                                (offset (+ (● inner offset) (dot (● inner pitch) start)))
                                (shape (● outer shape))
                                (pitch (map (lambda (s) (dot (● inner pitch) s)) steps))))
                        (None))))))

    ;; An address as a coordinate of a dense port of `shape`, each axis
    ;; its digit; the first takes all that is left, so an address past the
    ;; port shows as a coordinate past its first axis.
    (define (coordinates (x I64) (shape (List I64))) (→ (List I64))
      (map-indexed (lambda (a pitch)
                     (if (= a 0)
                         (quotient x pitch)
                         (remainder (quotient x pitch) (list-ref shape a))))
                   (contiguous-pitch shape)))

    ;; Whether every coordinate a walk from `start` reaches is inside the
    ;; port: on each axis, the start and each step times the last index
    ;; of its axis of `sizes` stay under the axis's size, so no digit
    ;; carries.
    (define (inside? (start (List I64))
                     (steps (List (List I64)))
                     (sizes (List I64))
                     (shape (List I64)))
      (→ Bool)
      (every? (lambda (a)
                (< (fold-left + (list-ref start a)
                              (map
                               (lambda (pair) (* (list-ref (● pair first) a) (- (● pair second) 1)))
                               (zip steps sizes)))
                   (list-ref shape a)))
              (iota (length shape))))

    (define (dot (a (List I64)) (b (List I64))) (→ I64)
      (fold-left + 0 (map (lambda (pair) (* (● pair first) (● pair second))) (zip a b))))

    (define (same-list? (a (List I64)) (b (List I64))) (→ Bool)
      (and (= (length a) (length b))
           (every? (lambda (pair) (= (● pair first) (● pair second))) (zip a b))))

    ))
