;; Tensor cores from snail-scheme, on a device that has them: an N x N x N
;; product of f16 matrices, N 4096 or the argument, a multiple of 16, once
;; with wgpu's cooperative matrices (16 x 16 tiles a subgroup loads,
;; multiplies and adds together) and once a value per invocation in f32,
;; each timed by the device. The inputs are multiples of 1/8 below 1, so
;; both sums are exact in f32 and must agree everywhere. A device without
;; f16 shaders, cooperative matrices or timestamps says which it lacks.
;; tests/gpu.mjs checks a 256 x 256 product; at 4096 it is a benchmark.
(import
 (snail core base)
 (only (snail core io) Host Arguments Standard-Output Io-Error command-line write-line)
 (snail shell gpu))

(define (constants (size I32)) (→ String)
  (string-append "const N: u32 = " (i64->string (i32->i64 size)) "u;\n"))

;; A shader's directives come before every declaration.
(define (shader (size I32) (directives (List String)) (code String)) (→ String)
  (string-append
   (string-concatenate (map (lambda (name) (string-append "enable " name ";\n")) directives))
   (constants size)
   code))

;; A[i] and B[i] in [-0.75, 0.75], steps of 1/8.
(define (fill-shader (size I32)) (→ String)
  (shader size (list "f16") "@group(0) @binding(0) var<storage, read_write> a: array<f16>;
@group(0) @binding(1) var<storage, read_write> b: array<f16>;
@compute @workgroup_size(256) fn fill(@builtin(global_invocation_id) id: vec3<u32>) {
  let i = id.x + id.y * 1048576u;
  if (i >= N * N) { return; }
  a[i] = f16((f32((i * 7u) % 13u) - 6.0) / 8.0);
  b[i] = f16((f32((i * 5u) % 11u) - 5.0) / 8.0);
}
"))

;; One subgroup a 16 x 16 tile of C, walking K a tile at a time.
(define (tensor-shader (size I32)) (→ String)
  (shader size (list "f16" "wgpu_cooperative_matrix")
          "@group(0) @binding(0) var<storage, read> a: array<f16>;
@group(0) @binding(1) var<storage, read> b: array<f16>;
@group(0) @binding(2) var<storage, read_write> c: array<f32>;
@compute @workgroup_size(32) fn product(@builtin(workgroup_id) tile: vec3<u32>) {
  let row = tile.y * 16u;
  let column = tile.x * 16u;
  var sum = coop_mat16x16<f32, C>();
  for (var k = 0u; k < N; k += 16u) {
    let x = coopLoadT<coop_mat16x16<f16, A>>(&a[row * N + k], N);
    let y = coopLoadT<coop_mat16x16<f16, B>>(&b[k * N + column], N);
    sum = coopMultiplyAdd(x, y, sum);
  }
  coopStoreT(sum, &c[row * N + column], N);
}
"))

;; One invocation an element of C, through 16 x 16 tiles in workgroup
;; memory.
(define (scalar-shader (size I32)) (→ String)
  (shader size (list "f16") "@group(0) @binding(0) var<storage, read> a: array<f16>;
@group(0) @binding(1) var<storage, read> b: array<f16>;
@group(0) @binding(2) var<storage, read_write> c: array<f32>;
var<workgroup> x: array<array<f32, 16>, 16>;
var<workgroup> y: array<array<f32, 16>, 16>;
@compute @workgroup_size(16, 16) fn product(@builtin(global_invocation_id) id: vec3<u32>,
                                            @builtin(local_invocation_id) local: vec3<u32>) {
  var sum = 0.0;
  for (var k = 0u; k < N; k += 16u) {
    x[local.y][local.x] = f32(a[id.y * N + k + local.x]);
    y[local.y][local.x] = f32(b[(k + local.y) * N + id.x]);
    workgroupBarrier();
    for (var j = 0u; j < 16u; j++) { sum += x[local.y][j] * y[j][local.x]; }
    workgroupBarrier();
  }
  c[id.y * N + id.x] = sum;
}
"))

;; How many elements of the two products differ.
(define (compare-shader (size I32)) (→ String)
  (shader size (list) "@group(0) @binding(0) var<storage, read> p: array<f32>;
@group(0) @binding(1) var<storage, read> q: array<f32>;
@group(0) @binding(2) var<storage, read_write> differ: atomic<u32>;
@compute @workgroup_size(256) fn compare(@builtin(global_invocation_id) id: vec3<u32>) {
  let i = id.x + id.y * 1048576u;
  if (i < N * N && p[i] != q[i]) { atomicAdd(&differ, 1u); }
}
"))

(define (storage-buffer (gpu Host-Gpu) (label String) (bytes I32)) (→ Gpu-Buffer) (! IO)
  (create-buffer gpu (new Buffer-Descriptor
                       (label label)
                       (size bytes)
                       (usage (list (Storage) (Copy-Src) (Copy-Dst))))))

(define (pipeline (gpu Host-Gpu) (label String) (code String) (entry String))
  (→ Gpu-Compute-Pipeline) (! IO)
  (create-compute-pipeline gpu
                           (new Compute-Pipeline-Descriptor
                             (label label)
                             (module (create-shader-module gpu
                                                           (new Shader-Module-Descriptor
                                                             (label label)
                                                             (code code))))
                             (entry entry))))

(define (group (gpu Host-Gpu) (pipeline Gpu-Compute-Pipeline) (buffers (List Gpu-Buffer)))
  (→ Gpu-Bind-Group) (! IO)
  (create-bind-group gpu
                     (new Bind-Group-Descriptor
                       (label "matrices")
                       (pipeline (Compute-Pipeline pipeline))
                       (group 0)
                       (entries
                        (map-indexed
                         (lambda (index buffer) (Buffer-Entry (i64->i32 index) buffer 0 0))
                         buffers)))))

;; One pass of `pipeline` over `groups` workgroups, timed into queries
;; `first` and `first` + 1 when `timed` holds a query set.
(define (run (gpu Host-Gpu) (encoder Gpu-Command-Encoder) (timed (Option Gpu-Query-Set)) (first I32)
             (pipeline Gpu-Compute-Pipeline) (buffers (List Gpu-Buffer)) (x I32) (y I32))
  (→ Unit) (! IO)
  (let ((pass (match timed
                ((Some queries) (begin-timed-compute-pass gpu encoder
                                                          (new Timestamp-Writes
                                                            (query-set queries)
                                                            (beginning first)
                                                            (end (+ first 1)))))
                ((None) (begin-compute-pass gpu encoder)))))
    (set-compute-pipeline gpu pass pipeline)
    (set-compute-bind-group gpu pass 0 (group gpu pipeline buffers))
    (dispatch-workgroups gpu pass x y 1)
    (end-compute-pass gpu pass)))

(define (teraflops (size I32) (seconds F64)) (→ String)
  (let ((n (i32->f64 size)))
    (f64->string (/ (round (/ (* 2.0 (* n (* n n))) (* seconds 1.0e10))) 100.0))))

(define (word-at (bytes Bytes)) (→ I64)
  (fold-right (lambda (k total) (+ (* total 256) (i32->i64 (u8->i32 (array-ref bytes k)))))
              0
              (iota 4)))

(define (products (gpu Host-Gpu) (out Standard-Output) (size I32))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  (let* ((elements (* size size))
         (a (storage-buffer gpu "a" (* 2 elements)))
         (b (storage-buffer gpu "b" (* 2 elements)))
         (c (storage-buffer gpu "c tensor" (* 4 elements)))
         (d (storage-buffer gpu "c scalar" (* 4 elements)))
         (differ (storage-buffer gpu "differ" 4))
         (readback (create-buffer gpu
                                  (new Buffer-Descriptor
                                    (label "readback")
                                    (size 4)
                                    (usage (list (Map-Read) (Copy-Dst))))))
         (queries (create-query-set gpu (new Query-Set-Descriptor (label "times") (count 4))))
         (columns (min 4096 (quotient (+ elements 255) 256)))
         (rows (quotient (+ elements 1048575) 1048576))
         (encoder (create-command-encoder gpu)))
    (run gpu
         encoder
         (None)
         0
         (pipeline gpu "fill" (fill-shader size) "fill")
         (list a b)
         columns
         rows)
    (run gpu
         encoder
         (Some queries)
         0
         (pipeline gpu "tensor" (tensor-shader size) "product")
         (list a b c)
         (quotient size 16) (quotient size 16))
    (run gpu
         encoder
         (Some queries)
         2
         (pipeline gpu "scalar" (scalar-shader size) "product")
         (list a b d)
         (quotient size 16) (quotient size 16))
    (run gpu
         encoder
         (None)
         0
         (pipeline gpu "compare" (compare-shader size) "compare")
         (list c d differ)
         columns rows)
    (copy-buffer-to-buffer gpu encoder differ 0 readback 0 4)
    (let* ((times (submit-timed gpu encoder queries 4))
           (count (word-at (read-buffer gpu readback 0 4))))
      (result-let* ((_ (write-line out
                                   (string-append "cooperative matrices: "
                                                  (teraflops size (elapsed-seconds times 0 1))
                                                  " TFLOPS")))
                    (_ (write-line out
                                   (string-append "f32 per invocation: "
                                                  (teraflops size (elapsed-seconds times 2 3))
                                                  " TFLOPS"))))
        (write-line out (string-append "elements that differ: " (i64->string count)))))))

(define (main (host Host) (arguments Arguments) (out Standard-Output))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  (let* ((gpu (host-gpu host))
         (size (match (list-tail (command-line arguments) 1)
                 ((Cons given _)
                  (match (string->i64 given)
                    ((Some n) (i64->i32 n))
                    ((None) (panic "the size is a number, a multiple of 16"))))
                 ((Nil) 4096)))
         (features (● (request-device gpu) features))
         (lacking (filter (lambda (name) (not (member? name features)))
                          (list "shader-f16"
                                "wgpu-cooperative-matrix-16x16x16-f16-f32"
                                "timestamp-query"))))
    (if (null? lacking)
        (products gpu out size)
        (write-line out (string-append "this device lacks " (string-join lacking ", "))))))
