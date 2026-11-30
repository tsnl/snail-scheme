;; Tensor cores from snail-scheme, on a device that has them: a 4096 x
;; 4096 x 4096 product of f16 matrices, once with wgpu's cooperative
;; matrices (16 x 16 tiles a subgroup loads, multiplies and adds together)
;; and once a value per invocation in f32, each timed by the device. The
;; inputs are multiples of 1/8 below 1, so both sums are exact in f32 and
;; must agree everywhere. A device without f16 shaders, cooperative
;; matrices or timestamps says which it lacks.
(import
 (snail core base)
 (snail core io)
 (snail shell gpu))

(define size (→ I32) 4096)

(define (constants) (→ String)
  (string-append "const N: u32 = " (i64->string (i32->i64 size)) "u;\n"))

;; A shader's directives come before every declaration.
(define (shader (directives (List String)) (code String)) (→ String)
  (string-append
   (string-concatenate (map (lambda (name) (string-append "enable " name ";\n")) directives))
   (constants)
   code))

;; A[i] and B[i] in [-0.75, 0.75], steps of 1/8.
(define fill-shader (→ String)
  (shader (list "f16") "@group(0) @binding(0) var<storage, read_write> a: array<f16>;
@group(0) @binding(1) var<storage, read_write> b: array<f16>;
@compute @workgroup_size(256) fn fill(@builtin(global_invocation_id) id: vec3<u32>) {
  let i = id.x + id.y * 1048576u;
  if (i >= N * N) { return; }
  a[i] = f16((f32((i * 7u) % 13u) - 6.0) / 8.0);
  b[i] = f16((f32((i * 5u) % 11u) - 5.0) / 8.0);
}
"))

;; One subgroup a 16 x 16 tile of C, walking K a tile at a time.
(define tensor-shader (→ String)
  (shader (list "f16" "wgpu_cooperative_matrix")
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
(define scalar-shader (→ String)
  (shader (list "f16") "@group(0) @binding(0) var<storage, read> a: array<f16>;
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
(define compare-shader (→ String)
  (shader (list) "@group(0) @binding(0) var<storage, read> p: array<f32>;
@group(0) @binding(1) var<storage, read> q: array<f32>;
@group(0) @binding(2) var<storage, read_write> differ: atomic<u32>;
@compute @workgroup_size(256) fn compare(@builtin(global_invocation_id) id: vec3<u32>) {
  let i = id.x + id.y * 1048576u;
  if (i < N * N && p[i] != q[i]) { atomicAdd(&differ, 1u); }
}
"))

(define (storage-buffer (gpu Gpu) (label String) (bytes I32)) (→ Gpu-Buffer)
  ((● gpu create-buffer) (new Buffer-Descriptor
                           (label label)
                           (size bytes)
                           (usage (list (Storage) (Copy-Src) (Copy-Dst))))))

(define (pipeline (gpu Gpu) (label String) (code String) (entry String)) (→ Gpu-Compute-Pipeline)
  ((● gpu create-compute-pipeline)
   (new Compute-Pipeline-Descriptor
     (label label)
     (module ((● gpu create-shader-module)
              (new Shader-Module-Descriptor
                (label label)
                (code code))))
     (entry entry))))

(define (group (gpu Gpu) (pipeline Gpu-Compute-Pipeline) (buffers (List Gpu-Buffer)))
  (→ Gpu-Bind-Group)
  ((● gpu create-bind-group)
   (new Bind-Group-Descriptor
     (label "matrices")
     (pipeline (Compute-Pipeline pipeline))
     (group 0)
     (entries
      (map-indexed (lambda (index buffer) (Buffer-Entry (i64->i32 index) buffer 0 0)) buffers)))))

;; One pass of `pipeline` over `groups` workgroups, timed into queries
;; `first` and `first` + 1 when `timed` holds a query set.
(define (run (gpu Gpu) (encoder Gpu-Command-Encoder) (timed (Option Gpu-Query-Set)) (first I32)
             (pipeline Gpu-Compute-Pipeline) (buffers (List Gpu-Buffer)) (x I32) (y I32))
  (→ Unit)
  (let ((pass (match timed
                ((Some queries) ((● gpu begin-timed-compute-pass) encoder
                                 (new Timestamp-Writes
                                   (query-set queries)
                                   (beginning first)
                                   (end (+ first 1)))))
                ((None) ((● gpu begin-compute-pass) encoder)))))
    ((● gpu set-compute-pipeline) pass pipeline)
    ((● gpu set-compute-bind-group) pass 0 (group gpu pipeline buffers))
    ((● gpu dispatch-workgroups) pass x y 1)
    ((● gpu end-compute-pass) pass)))

(define (teraflops (seconds F64)) (→ String)
  (let ((n (i32->f64 size)))
    (f64->string (/ (round (/ (* 2.0 (* n (* n n))) (* seconds 1.0e10))) 100.0))))

(define (word-at (bytes Bytes)) (→ I64)
  (fold-right (lambda (k total) (+ (* total 256) (i32->i64 (u8->i32 (array-ref bytes k)))))
              0
              (iota 4)))

(define (products (gpu Gpu) (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((elements (* size size))
         (a (storage-buffer gpu "a" (* 2 elements)))
         (b (storage-buffer gpu "b" (* 2 elements)))
         (c (storage-buffer gpu "c tensor" (* 4 elements)))
         (d (storage-buffer gpu "c scalar" (* 4 elements)))
         (differ (storage-buffer gpu "differ" 4))
         (readback ((● gpu create-buffer)
                    (new Buffer-Descriptor
                      (label "readback")
                      (size 4)
                      (usage (list (Map-Read) (Copy-Dst))))))
         (queries ((● gpu create-query-set) (new Query-Set-Descriptor (label "times") (count 4))))
         (rows (quotient elements 1048576))
         (encoder ((● gpu create-command-encoder))))
    (run gpu encoder (None) 0 (pipeline gpu "fill" fill-shader "fill") (list a b) 4096 rows)
    (run gpu encoder (Some queries) 0 (pipeline gpu "tensor" tensor-shader "product") (list a b c)
         (quotient size 16) (quotient size 16))
    (run gpu encoder (Some queries) 2 (pipeline gpu "scalar" scalar-shader "product") (list a b d)
         (quotient size 16) (quotient size 16))
    (run gpu encoder (None) 0 (pipeline gpu "compare" compare-shader "compare") (list c d differ)
         4096 rows)
    ((● gpu copy-buffer-to-buffer) encoder differ 0 readback 0 4)
    (let* ((times (submit-timed gpu encoder queries 4))
           (count (word-at ((● gpu read-buffer) readback 0 4))))
      (result-let* ((_ (write-line out
                                   (string-append "cooperative matrices: "
                                                  (teraflops (elapsed-seconds times 0 1))
                                                  " TFLOPS")))
                    (_ (write-line out
                                   (string-append "f32 per invocation: "
                                                  (teraflops (elapsed-seconds times 2 3))
                                                  " TFLOPS"))))
        (write-line out (string-append "elements that differ: " (i64->string count)))))))

(define (main (host Host) (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((gpu (host-gpu host))
         (features (● ((● gpu request-device)) features))
         (lacking (filter (lambda (name) (not (member? name features)))
                          (list "shader-f16" "wgpu-cooperative-matrix" "timestamp-query"))))
    (if (null? lacking)
        (products gpu out)
        (write-line out (string-append "this device lacks " (string-join lacking ", "))))))
