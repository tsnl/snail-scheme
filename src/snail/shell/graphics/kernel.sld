;; Compute kernels on the GPU: what every library of them needs to make
;; and run one, and the two that sorting and compaction are built from, an
;; exclusive prefix sum and a stable radix sort of keys and values.
(define-library (snail shell graphics kernel)
  (export
   compute-kernel
   kernel-group
   dispatch-items
   dispatch-texels
   slot
   uniform-slots
   slot-entry
   uniform-buffer
   storage-buffer
   Scan-Level
   Scan
   make-scan
   dispatch-scan
   release-scan
   tiles
   dispatch-rows
   Sort-Pass
   Sort-Lane
   Sorter
   make-sorter
   dispatch-sort
   release-sorter)
  (import
   (snail core base)
   (snail shell gpu)
   (snail shell graphics pod)
   (snail shell graphics shaders))
  (begin

    ;; The kernel `entry` of `module`, labeled `label`/`entry`.
    (define (compute-kernel (gpu G) (module Gpu-Shader-Module) (label String) (entry String))
      (→ Gpu-Compute-Pipeline) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-compute-pipeline gpu (new Compute-Pipeline-Descriptor
                                     (label (string-append label "/" entry))
                                     (module module)
                                     (entry entry))))

    ;; Group `index` of `kernel`, whose layout it takes.
    (define (kernel-group (gpu G) (kernel Gpu-Compute-Pipeline)
                          (index I32)
                          (label String)
                          (entries (List Bind-Group-Entry)))
      (→ Gpu-Bind-Group) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-bind-group gpu (new Bind-Group-Descriptor
                               (label label)
                               (pipeline (Compute-Pipeline kernel))
                               (group index)
                               (entries entries))))

    ;; Workgroups of `size` for `count` items, at least one, in rows of
    ;; 65535, the most a dispatch has along an axis. Invocations past the
    ;; count run too, so a kernel returns for an index it has no item for.
    (define (dispatch-items (gpu G) (pass Gpu-Compute-Pass) (count I64) (size I64))
      (→ Unit) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((groups (max 1 (quotient (+ count (- size 1)) size))))
        (dispatch-workgroups gpu pass
                             (i64->i32 (min groups 65535))
                             (i64->i32 (quotient (+ groups 65534) 65535))
                             1)))

    ;; Workgroups of 8 by 8 for every texel of a width and a height.
    (define (dispatch-texels (gpu G) (pass Gpu-Compute-Pass) (width I32) (height I32))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (dispatch-workgroups gpu pass (quotient (+ width 7) 8) (quotient (+ height 7) 8) 1))

    ;; A uniform binds at a multiple of 256 bytes.
    (define slot (→ I64) 256)

    ;; Each value at the start of a slot of its own, in order.
    (define (uniform-slots (shape (Shape T)) (values (List T))) (→ Bytes) (∀ (T)) (⊨ (Pod T))
      (array-concatenate
       (map (lambda (value)
              (let ((bytes (pod-bytes shape value)))
                (array-append bytes (make-array (- slot (array-length bytes)) (i32->u8 0)))))
            values)))

    ;; Slot `index` of `buffer` at `binding`.
    (define (slot-entry (binding I32) (buffer Gpu-Buffer) (index I64)) (→ Bind-Group-Entry)
      (Buffer-Entry binding buffer (i64->i32 (* slot index)) (i64->i32 slot)))

    (define (uniform-buffer (gpu G) (label String) (bytes Bytes))
      (→ Gpu-Buffer)
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((buffer (create-buffer gpu (new Buffer-Descriptor
                                         (label label)
                                         (size (i64->i32 (array-length bytes)))
                                         (usage (list (Uniform) (Copy-Dst)))))))
        (write-buffer gpu buffer 0 bytes)
        buffer))

    ;; At least 16 bytes, since no buffer binds empty.
    (define (storage-buffer (gpu G) (label String) (size I64) (more (List Buffer-Usage)))
      (→ Gpu-Buffer) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-buffer gpu (new Buffer-Descriptor
                           (label label)
                           (size (i64->i32 (max 16 size)))
                           (usage (Cons (Storage) more)))))

    ;; ---- Prefix sums ----

    ;; An exclusive prefix sum of `u32` numbers in a storage buffer, in place,
    ;; on the GPU: afterwards each number is the sum of those before it, by
    ;; Blelloch's work-efficient scan (scan.wgsl.scm). A workgroup scans a tile
    ;; of 512 numbers and writes the tile's total to a buffer of sums one level
    ;; up, which is scanned the same way, until a level fits in one tile; each
    ;; level's scanned sums are then added back to the tiles below, top down.
    ;; A `Scan` is made once for a buffer and a count, and encoded into a
    ;; compute pass as often as the buffer changes:
    ;;
    ;;   (let ((scan (make-scan "counts" counts 4096)))
    ;;     (dispatch-scan pass scan)       ; in a pass from begin-compute-pass
    ;;     ...)
    ;;
    ;; Each level is one dispatch, its tiles in rows of at most 65535
    ;; workgroups. Sums wrap modulo 2^32.

    ;; ---- Levels ----

    ;; How many numbers a level holds, as its uniform tells the shader.
    (record Scan-Level
      ((count I32))
      (deriving Pod))

    (define level-shape (→ (Shape Scan-Level)) (shape))

    (define scan-code (→ String) (string-append (declarations level-shape) scan-shader))

    ;; The workgroups that cover `count` numbers, `size` to a workgroup.
    (define (tiles (count I64) (size I64)) (→ I64)
      (quotient (+ count (- size 1)) size))

    ;; A level: how many numbers it holds, its uniform saying so, the sums
    ;; of its tiles one level up, and the bind groups of its two steps,
    ;; each over its numbers and those sums.
    (record Level
      ((count I64)
       (uniform Gpu-Buffer)
       (sums Gpu-Buffer)
       (scan-group Gpu-Bind-Group)
       (add-group Gpu-Bind-Group)))

    ;; The shader and its two pipelines, and the levels from the buffer up.
    (record Scan
      ((module Gpu-Shader-Module)
       (scan-pipeline Gpu-Compute-Pipeline)
       (add-pipeline Gpu-Compute-Pipeline)
       (levels (List Level))))

    ;; ---- Making a scan ----

    (define (make-scan (gpu G) (label String) (data Gpu-Buffer) (count I64))
      (→ Scan) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let* ((module (create-shader-module gpu
                                           (new Shader-Module-Descriptor
                                             (label "scan")
                                             (code scan-code))))
             (scan (new Scan
                     (module module)
                     (scan-pipeline (step-pipeline gpu module "scan_tiles"))
                     (add-pipeline (step-pipeline gpu module "add_sums"))
                     (levels (Nil)))))
        (Scan-levels-set scan (levels gpu label scan data count))))

    (define (step-pipeline (gpu G) (module Gpu-Shader-Module) (entry String))
      (→ Gpu-Compute-Pipeline) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-compute-pipeline gpu
                               (new Compute-Pipeline-Descriptor
                                 (label (string-append "scan/" entry))
                                 (module module)
                                 (entry entry))))

    ;; The levels from `data` up, each holding the sums of the one below,
    ;; until one fits in a tile; its total goes to a sum nothing reads.

    (define (levels (gpu G) (label String) (scan Scan) (data Gpu-Buffer) (count I64))
      (→ (List Level)) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((level (level-of gpu label scan data count)))
        (if (<= count 512)
            (list level)
            (Cons level (levels gpu label scan (● level sums) (tiles count 512))))))

    (define (level-of (gpu G) (label String) (scan Scan) (data Gpu-Buffer) (count I64))
      (→ Level) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((uniform (level-uniform gpu label count))
            (sums (u32-buffer gpu (string-append label "/sums") (tiles count 512))))
        (new Level
          (count count)
          (uniform uniform)
          (sums sums)
          (scan-group (level-group gpu label (● scan scan-pipeline) uniform data sums))
          (add-group (level-group gpu label (● scan add-pipeline) uniform data sums)))))

    (define (u32-buffer (gpu G) (label String) (count I64))
      (→ Gpu-Buffer)
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (create-buffer gpu (new Buffer-Descriptor
                           (label label)
                           (size (i64->i32 (* 4 count)))
                           (usage (list (Storage) (Copy-Src) (Copy-Dst))))))

    (define (level-uniform (gpu G) (label String) (count I64))
      (→ Gpu-Buffer)
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((uniform (create-buffer gpu (new Buffer-Descriptor
                                          (label (string-append label "/level"))
                                          (size 16)
                                          (usage (list (Uniform) (Copy-Dst)))))))
        (write-buffer gpu
                      uniform
                      0
                      (pod-bytes level-shape (new Scan-Level (count (i64->i32 count)))))
        uniform))

    (define (level-group (gpu G) (label String)
                         (pipeline Gpu-Compute-Pipeline)
                         (uniform Gpu-Buffer)
                         (data Gpu-Buffer)
                         (sums Gpu-Buffer))
      (→ Gpu-Bind-Group) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-bind-group gpu (new Bind-Group-Descriptor
                               (label (string-append "scan/" label))
                               (pipeline (Compute-Pipeline pipeline))
                               (group 0)
                               (entries (list (Buffer-Entry 0 uniform 0 0)
                                              (Buffer-Entry 1 data 0 0)
                                              (Buffer-Entry 2 sums 0 0))))))

    ;; ---- Scanning ----

    ;; Every level scanned from the buffer up, then each level's sums added
    ;; to the level below, from the top down. Dispatches in a pass see the
    ;; writes of those before them.

    (define (dispatch-scan (gpu G) (pass Gpu-Compute-Pass) (scan Scan))
      (→ Unit)
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (set-compute-pipeline gpu pass (● scan scan-pipeline))
      (for-each (lambda (level) (dispatch-level gpu pass (● level scan-group) (● level count)))
                (● scan levels))
      (set-compute-pipeline gpu pass (● scan add-pipeline))
      (for-each (lambda (level) (dispatch-level gpu pass (● level add-group) (● level count)))
                (reverse (but-last (● scan levels)))))

    (define (dispatch-level (gpu G) (pass Gpu-Compute-Pass) (group Gpu-Bind-Group) (count I64))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (set-compute-bind-group gpu pass 0 group)
      (dispatch-rows gpu pass (tiles count 512)))

    ;; `count` workgroups in rows of at most 65535.
    (define (dispatch-rows (gpu G) (pass Gpu-Compute-Pass) (count I64))
      (→ Unit)
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((x (min count 65535)))
        (dispatch-workgroups gpu pass (i64->i32 x) (i64->i32 (tiles count x)) 1)))

    (define (but-last (items (List T))) (→ (List T)) (∀ (T))
      (match items
        ((Cons item (Cons next rest)) (Cons item (but-last (Cons next rest))))
        (_ (Nil))))

    ;; Everything the scan made goes at the next submit; the buffer it
    ;; scans stays.
    (define (release-scan (gpu G) (scan Scan)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (for-each (lambda (level)
                  (for-each (lambda (object) (destroy gpu object))
                            (list (Buffer-Object (● level uniform))
                                  (Buffer-Object (● level sums))
                                  (Bind-Group-Object (● level scan-group))
                                  (Bind-Group-Object (● level add-group)))))
                (● scan levels))
      (for-each (lambda (object) (destroy gpu object))
                (list (Compute-Pipeline-Object (● scan scan-pipeline))
                      (Compute-Pipeline-Object (● scan add-pipeline))
                      (Module-Object (● scan module)))))

    ;; ---- Radix sort ----

    ;; Sorting `u32` keys and their `u32` values in storage buffers on the
    ;; GPU: a least-significant-digit radix sort, eight bits a pass
    ;; (radix-sort.wgsl.scm). A pass counts the keys of each workgroup's run
    ;; of blocks by digit, scans the counts with (snail shell graphics kernel)
    ;; into where each run's keys of each digit go, and scatters the keys and
    ;; values there, stably, into another pair of buffers, which the next
    ;; pass reads. The sort is stable: equal keys keep their values' order.
    ;;
    ;;   (let* ((lane (new Sort-Lane (keys keys) (values values)))
    ;;          (sorter (make-sorter gpu "depths" lane lane count 32 (None))))
    ;;     (dispatch-sort gpu pass sorter) ; in a pass from begin-compute-pass
    ;;     ...)
    ;;
    ;; A sorter sorts the low `key-bits` bits of each key, 8, 16, 24 or 32. It
    ;; reads the lane `from` and leaves the pairs sorted in the lane `to`, its
    ;; passes alternating between `to` and a spare lane of its own so that the
    ;; last writes `to`; a sort of 8 bits, one pass, makes no spare. So `from`
    ;; may be `to`, a sort in place, only for an even number of passes: 16 or
    ;; 32 bits. It sorts all `count` pairs, or as many as the first `u32` of a
    ;; buffer it is given says, which the device may compute in the same pass,
    ;; and writes nothing of `to` past them.
    ;; Each pass dispatches a workgroup a block of the capacity, at most
    ;; `most-groups`, and the workgroups share the blocks counted in runs. So
    ;; the keys cost what the count says, but the digit table is sized by the
    ;; capacity: each pass writes and scans 256 counts a workgroup, 1,048,576
    ;; for a capacity of a million keys or more, even when none is counted.
    ;; Dispatching only the workgroups the count needs would take an indirect
    ;; dispatch, and a few thousand workgroups looping over the count cost the
    ;; device less (doc/book/graphics/plan.md, "Checks").

    ;; ---- Passes ----

    ;; Which digit a pass sorts by, and the most keys the sorter sorts, as
    ;; its uniform tells the shader.
    (record Sort-Pass
      ((shift I32)
       (capacity I32))
      (deriving Pod))

    (define pass-shape (→ (Shape Sort-Pass)) (shape))

    ;; The keys a sorter given no count of its own sorts, all it holds, as
    ;; its count buffer tells the shader.
    (record Sort-Count
      ((count I32))
      (deriving Pod))

    (define count-shape (→ (Shape Sort-Count)) (shape))

    (define sort-code (→ String) (string-append (declarations pass-shape) radix-sort-shader))

    ;; Keys and their values, side by side.
    (record Sort-Lane
      ((keys Gpu-Buffer)
       (values Gpu-Buffer)))

    ;; A pass's uniform and its bind groups: counting its input's digits,
    ;; and scattering its input to its output.
    (record Step
      ((uniform Gpu-Buffer)
       (count-group Gpu-Bind-Group)
       (scatter-group Gpu-Bind-Group)))

    ;; The shader and its pipelines, a step a pass, the counts by digit and
    ;; run and their scan, and the spare lane the passes alternate with the
    ;; sorted one, when there is more than one pass; the buffer counting the
    ;; keys sorted, whether the sorter made it, and the workgroups a pass
    ;; takes.
    (record Sorter
      ((module Gpu-Shader-Module)
       (count-pipeline Gpu-Compute-Pipeline)
       (scatter-pipeline Gpu-Compute-Pipeline)
       (steps (List Step))
       (counts Gpu-Buffer)
       (scan Scan)
       (spare (Option Sort-Lane))
       (counting Gpu-Buffer)
       (own-count Bool)
       (groups I64)))

    ;; Workgroups enough to keep a device busy, each taking a run of the
    ;; blocks counted. On an RTX 5090, eight dispatches of a kernel storing
    ;; each key of a block took 0.026 ms over 1.65 million keys with 4096
    ;; workgroups taking blocks in turn, and 0.75 ms with a workgroup a
    ;; block of a capacity of 33.5 million, most finding none; over 33.5
    ;; million keys they took 0.64 and 0.82 ms.
    (define most-groups (→ I64) 4096)

    ;; ---- Making a sort ----

    ;; A sorter of `count` keys and values from the lane `from` into the
    ;; lane `to`, whose buffers need the `Storage` usage, or of as many as
    ;; `counted` holds, a buffer of the `Storage` usage too. The counts
    ;; take 256 words a workgroup, a million for 4096 workgroups, and the
    ;; spare lane two words a key.

    (define (make-sorter (gpu G) (label String)
                         (from Sort-Lane)
                         (to Sort-Lane)
                         (count I64)
                         (key-bits I64)
                         (counted (Option Gpu-Buffer)))
      (→ Sorter) (! IO) (∀ (G)) (⊨ (Gpu G))
      (let ((passes (quotient key-bits 8)))
        (unless (and (any? (lambda (bits) (= bits key-bits)) (list 8 16 24 32)) (> count 0))
          (panic "radix-sort: a sorter sorts 8, 16, 24 or 32 bits of at least one key"))
        (when (and (= (remainder passes 2) 1) (shares-a-buffer? from to))
          (panic "radix-sort: a sorter sorts in place only 16 or 32 bits"))
        (let* ((module (create-shader-module gpu
                                             (new Shader-Module-Descriptor
                                               (label "radix-sort")
                                               (code sort-code))))
               (groups (min (tiles count 256) most-groups))
               (counts (u32-buffer gpu (string-append label "/counts") (* 256 groups)))
               (spare (if (= passes 1)
                          (None)
                          (Some (new Sort-Lane
                                  (keys (u32-buffer gpu (string-append label "/keys") count))
                                  (values
                                   (u32-buffer gpu (string-append label "/values") count))))))
               (sorter (new Sorter
                         (module module)
                         (count-pipeline (sort-pipeline gpu module "count_digits"))
                         (scatter-pipeline (sort-pipeline gpu module "scatter"))
                         (steps (Nil))
                         (counts counts)
                         (scan (make-scan gpu label counts (* 256 groups)))
                         (spare spare)
                         (counting (match counted
                                     ((Some buffer) buffer)
                                     ((None) (count-buffer gpu label count))))
                         (own-count (match counted
                                      ((Some _) #f)
                                      ((None) #t)))
                         (groups groups)))
               (written (lambda (pass)
                          (match spare
                            ((Some lane) (if (= (remainder (- passes pass) 2) 1) to lane))
                            ((None) to)))))
          (Sorter-steps-set sorter
                            (map (lambda (pass)
                                   (step gpu label
                                         sorter
                                         (pass-uniform gpu label (* 8 pass) count)
                                         (if (= pass 0) from (written (- pass 1)))
                                         (written pass)))
                                 (iota passes))))))

    ;; Whether two lanes share a buffer, so that a pass from one to the
    ;; other would write what it reads.
    (define (shares-a-buffer? (a Sort-Lane) (b Sort-Lane)) (→ Bool)
      (let ((ids
             (lambda (lane) (list (gpu-handle-id (● lane keys)) (gpu-handle-id (● lane values))))))
        (any? (lambda (id) (member? id (ids b))) (ids a))))

    (define (count-buffer (gpu G) (label String) (count I64))
      (→ Gpu-Buffer)
      (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((buffer (u32-buffer gpu (string-append label "/count") 1)))
        (write-buffer gpu
                      buffer
                      0
                      (pod-bytes count-shape (new Sort-Count (count (i64->i32 count)))))
        buffer))

    (define (sort-pipeline (gpu G) (module Gpu-Shader-Module) (entry String))
      (→ Gpu-Compute-Pipeline) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-compute-pipeline gpu (new Compute-Pipeline-Descriptor
                                     (label (string-append "radix-sort/" entry))
                                     (module module)
                                     (entry entry))))

    (define (pass-uniform (gpu G) (label String) (shift I64) (count I64))
      (→ Gpu-Buffer) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (let ((uniform (create-buffer gpu (new Buffer-Descriptor
                                          (label (string-append label "/pass"))
                                          (size 16)
                                          (usage (list (Uniform) (Copy-Dst)))))))
        (write-buffer gpu uniform
                      0
                      (pod-bytes pass-shape
                                 (new Sort-Pass
                                   (shift (i64->i32 shift))
                                   (capacity (i64->i32 count)))))
        uniform))

    ;; A pass from the lane `from` to the lane `to`.

    (define (step (gpu G)
                  (label String)
                  (sorter Sorter)
                  (uniform Gpu-Buffer)
                  (from Sort-Lane)
                  (to Sort-Lane))
      (→ Step) (! IO) (∀ (G)) (⊨ (Gpu G))
      (new Step
        (uniform uniform)
        (count-group (sort-group gpu label
                                 (● sorter count-pipeline)
                                 (list (Buffer-Entry 0 uniform 0 0)
                                       (Buffer-Entry 1 (● from keys) 0 0)
                                       (Buffer-Entry 3 (● sorter counts) 0 0)
                                       (Buffer-Entry 6 (● sorter counting) 0 0))))
        (scatter-group (sort-group gpu label
                                   (● sorter scatter-pipeline)
                                   (list (Buffer-Entry 0 uniform 0 0)
                                         (Buffer-Entry 1 (● from keys) 0 0)
                                         (Buffer-Entry 2 (● from values) 0 0)
                                         (Buffer-Entry 3 (● sorter counts) 0 0)
                                         (Buffer-Entry 4 (● to keys) 0 0)
                                         (Buffer-Entry 5 (● to values) 0 0)
                                         (Buffer-Entry 6 (● sorter counting) 0 0))))))

    (define (sort-group (gpu G) (label String)
                        (pipeline Gpu-Compute-Pipeline)
                        (entries (List Bind-Group-Entry)))
      (→ Gpu-Bind-Group) (! IO) (∀ (G)) (⊨ (Gpu G))
      (create-bind-group gpu (new Bind-Group-Descriptor
                               (label (string-append "radix-sort/" label))
                               (pipeline (Compute-Pipeline pipeline))
                               (group 0)
                               (entries entries))))

    ;; ---- Sorting ----

    ;; Each pass: count, scan the counts, scatter.

    (define (dispatch-sort (gpu G) (pass Gpu-Compute-Pass) (sorter Sorter))
      (→ Unit) (! IO)
      (∀ (G))
      (⊨ (Gpu G))
      (for-each (lambda (step)
                  (dispatch-blocks gpu pass (● sorter count-pipeline) (● step count-group) sorter)
                  (dispatch-scan gpu pass (● sorter scan))
                  (dispatch-blocks gpu
                                   pass
                                   (● sorter scatter-pipeline)
                                   (● step scatter-group)
                                   sorter))
                (● sorter steps)))

    (define (dispatch-blocks (gpu G) (pass Gpu-Compute-Pass)
                             (pipeline Gpu-Compute-Pipeline)
                             (group Gpu-Bind-Group)
                             (sorter Sorter))
      (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (set-compute-pipeline gpu pass pipeline)
      (set-compute-bind-group gpu pass 0 group)
      (dispatch-workgroups gpu pass (i64->i32 (● sorter groups)) 1 1))

    ;; Everything the sorter made, and its scan, goes at the next submit;
    ;; the lane it was given stays.
    (define (release-sorter (gpu G) (sorter Sorter)) (→ Unit) (! IO) (∀ (G)) (⊨ (Gpu G))
      (release-scan gpu (● sorter scan))
      (for-each (lambda (step)
                  (destroy gpu (Buffer-Object (● step uniform)))
                  (destroy gpu (Bind-Group-Object (● step count-group)))
                  (destroy gpu (Bind-Group-Object (● step scatter-group))))
                (● sorter steps))
      (when (● sorter own-count) (destroy gpu (Buffer-Object (● sorter counting))))
      (match (● sorter spare)
        ((Some lane)
         (destroy gpu (Buffer-Object (● lane keys)))
         (destroy gpu (Buffer-Object (● lane values))))
        ((None) (unit)))
      (for-each (lambda (object) (destroy gpu object))
                (list (Buffer-Object (● sorter counts))
                      (Compute-Pipeline-Object (● sorter count-pipeline))
                      (Compute-Pipeline-Object (● sorter scatter-pipeline))
                      (Module-Object (● sorter module)))))

    ))
