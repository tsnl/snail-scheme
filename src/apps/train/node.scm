;; Train on Node: 3D Gaussian Splatting trained by (apps train trainer),
;; on Mip-NeRF 360's bicycle as (datasets mipnerf360 bicycle) links it,
;; on the GPU wgpu finds and with nothing shown. The arguments are the
;; options (apps train dataset) reads, and `cloud=PATH` keeps what was
;; trained, as the .ply file the reference implementation writes. The
;; file is made before training starts, empty, so a path that cannot be
;; written stops the run then and not half an hour on:
;;
;;   node main.mjs steps=30000 cloud=bicycle.ply
;;
;; A photograph is read from the package's store as a task waits, and
;; decoded on the host's threads, so the next steps' photographs come
;; while a step trains.
(import
 (snail core base)
 (only (snail core io)
       Host
       Arguments
       Fs
       command-line
       write-line
       Standard-Output
       Io-Error
       Host-Clock
       expect-file
       write-binary-file)
 (only (snail shell resource) Host-Resources)
 (only (snail shell gpu) host-gpu request-device)
 (only (snail shell graphics splat) write-ply)
 (apps train dataset)
 (apps train trainer)
 (only (datasets mipnerf360 bicycle) files photographs))

(legacy-mutation)

(define (main (host Host)
              (arguments Arguments)
              (resources Host-Resources)
              (fs Fs)
              (clock Host-Clock)
              (out Standard-Output))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((gpu (host-gpu host)))
    (request-device gpu)
    (let* ((address (string-append "?" (string-join (list-tail (command-line arguments) 1) "&")))
           (dataset (linked-dataset resources files photographs))
           (cloud (setting address "cloud")))
      (match cloud
        ((Some path) (expect-file (write-binary-file fs path (make-array 0 (i32->u8 0))) path))
        ((None) (unit)))
      (let ((trained (train (new Photographs
                              (photograph (lambda (image) (dataset-photograph gpu dataset image))))
                            gpu
                            clock
                            out
                            (dataset-scene gpu dataset)
                            (options-of address)
                            shown-nowhere)))
        (match cloud
          ((Some path)
           (expect-file (write-binary-file fs path (write-ply (trained-cloud gpu trained))) path)
           (write-line out (string-append "kept the cloud in " path)))
          ((None) (Ok (unit))))))))
