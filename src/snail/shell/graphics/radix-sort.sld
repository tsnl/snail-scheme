;; Sorting `u32` keys and their `u32` values in storage buffers on the
;; GPU: a least-significant-digit radix sort, eight bits a pass
;; (radix-sort.wgsl.scm). A pass counts the keys of each workgroup's run
;; of blocks by digit, scans the counts with (snail shell graphics scan)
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
(define-library (snail shell graphics radix-sort)
  (export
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
   (snail shell graphics scan)
   (snail shell graphics shaders))
  (begin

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

    ;; ---- Making ----

    ;; A sorter of `count` keys and values from the lane `from` into the
    ;; lane `to`, whose buffers need the `Storage` usage, or of as many as
    ;; `counted` holds, a buffer of the `Storage` usage too. The counts
    ;; take 256 words a workgroup, a million for 4096 workgroups, and the
    ;; spare lane two words a key.

    (define (make-sorter (gpu Gpu) (label String)
                         (from Sort-Lane)
                         (to Sort-Lane)
                         (count I64)
                         (key-bits I64)
                         (counted (Option Gpu-Buffer)))
      (→ Sorter)
      (let ((passes (quotient key-bits 8)))
        (unless (and (any? (lambda (bits) (= bits key-bits)) (list 8 16 24 32)) (> count 0))
          (panic "radix-sort: a sorter sorts 8, 16, 24 or 32 bits of at least one key"))
        (when (and (= (remainder passes 2) 1) (shares-a-buffer? from to))
          (panic "radix-sort: a sorter sorts in place only 16 or 32 bits"))
        (let* ((module ((● gpu create-shader-module)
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

    (define (count-buffer (gpu Gpu) (label String) (count I64)) (→ Gpu-Buffer)
      (let ((buffer (u32-buffer gpu (string-append label "/count") 1)))
        ((● gpu write-buffer)
         buffer
         0
         (pod-bytes count-shape (new Sort-Count (count (i64->i32 count)))))
        buffer))

    (define (sort-pipeline (gpu Gpu) (module Gpu-Shader-Module) (entry String))
      (→ Gpu-Compute-Pipeline)
      ((● gpu create-compute-pipeline) (new Compute-Pipeline-Descriptor
                                         (label (string-append "radix-sort/" entry))
                                         (module module)
                                         (entry entry))))

    (define (u32-buffer (gpu Gpu) (label String) (count I64)) (→ Gpu-Buffer)
      ((● gpu create-buffer) (new Buffer-Descriptor
                               (label label)
                               (size (i64->i32 (* 4 count)))
                               (usage (list (Storage) (Copy-Src) (Copy-Dst))))))

    (define (pass-uniform (gpu Gpu) (label String) (shift I64) (count I64)) (→ Gpu-Buffer)
      (let ((uniform ((● gpu create-buffer) (new Buffer-Descriptor
                                              (label (string-append label "/pass"))
                                              (size 16)
                                              (usage (list (Uniform) (Copy-Dst)))))))
        ((● gpu write-buffer) uniform
         0
         (pod-bytes pass-shape
                    (new Sort-Pass (shift (i64->i32 shift)) (capacity (i64->i32 count)))))
        uniform))

    ;; A pass from the lane `from` to the lane `to`.

    (define (step (gpu Gpu)
                  (label String)
                  (sorter Sorter)
                  (uniform Gpu-Buffer)
                  (from Sort-Lane)
                  (to Sort-Lane))
      (→ Step)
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

    (define (sort-group (gpu Gpu) (label String)
                        (pipeline Gpu-Compute-Pipeline)
                        (entries (List Bind-Group-Entry)))
      (→ Gpu-Bind-Group)
      ((● gpu create-bind-group) (new Bind-Group-Descriptor
                                   (label (string-append "radix-sort/" label))
                                   (pipeline (Compute-Pipeline pipeline))
                                   (group 0)
                                   (entries entries))))

    ;; ---- Sorting ----

    ;; Each pass: count, scan the counts, scatter.

    (define (dispatch-sort (gpu Gpu) (pass Gpu-Compute-Pass) (sorter Sorter)) (→ Unit)
      (for-each (lambda (step)
                  (dispatch-blocks gpu pass (● sorter count-pipeline) (● step count-group) sorter)
                  (dispatch-scan gpu pass (● sorter scan))
                  (dispatch-blocks gpu
                                   pass
                                   (● sorter scatter-pipeline)
                                   (● step scatter-group)
                                   sorter))
                (● sorter steps)))

    (define (dispatch-blocks (gpu Gpu) (pass Gpu-Compute-Pass)
                             (pipeline Gpu-Compute-Pipeline)
                             (group Gpu-Bind-Group)
                             (sorter Sorter))
      (→ Unit)
      ((● gpu set-compute-pipeline) pass pipeline)
      ((● gpu set-compute-bind-group) pass 0 group)
      ((● gpu dispatch-workgroups) pass (i64->i32 (● sorter groups)) 1 1))

    ;; Everything the sorter made, and its scan, goes at the next submit;
    ;; the lane it was given stays.
    (define (release-sorter (gpu Gpu) (sorter Sorter)) (→ Unit)
      (release-scan gpu (● sorter scan))
      (for-each (lambda (step)
                  ((● gpu destroy) (Buffer-Object (● step uniform)))
                  ((● gpu destroy) (Bind-Group-Object (● step count-group)))
                  ((● gpu destroy) (Bind-Group-Object (● step scatter-group))))
                (● sorter steps))
      (when (● sorter own-count) ((● gpu destroy) (Buffer-Object (● sorter counting))))
      (match (● sorter spare)
        ((Some lane)
         ((● gpu destroy) (Buffer-Object (● lane keys)))
         ((● gpu destroy) (Buffer-Object (● lane values))))
        ((None) (unit)))
      (for-each (lambda (object) ((● gpu destroy) object))
                (list (Buffer-Object (● sorter counts))
                      (Compute-Pipeline-Object (● sorter count-pipeline))
                      (Compute-Pipeline-Object (● sorter scatter-pipeline))
                      (Module-Object (● sorter module)))))

    ))
