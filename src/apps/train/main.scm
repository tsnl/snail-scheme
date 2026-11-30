;; Train: 3D Gaussian Splatting trained in the page by (apps train
;; trainer), on Mip-NeRF 360's bicycle as (datasets mipnerf360 bicycle)
;; links it: the page's query gives the options (apps train dataset)
;; reads, the dataset's files are fetched from the page's store as the
;; trainer asks for them, and the canvas shows each 50th step's image. The
;; page is ready as soon as training starts. Nothing is kept; a reload
;; trains again.
(import
 (snail core base)
 (only (snail shell fetch page) Page-Fetch)
 (only (snail shell fetch) page-address)
 (only (snail shell resource) Host-Resources)
 (apps train dataset)
 (apps train trainer)
 (only (datasets mipnerf360 bicycle) files photographs)
 (only (snail shell gpu) Host-Gpu request-device)
 (only (snail shell page) Host-Events report-ready)
 (only (snail core io) Host-Clock Standard-Output Io-Error))

(legacy-mutation)

(define (main (gpu Host-Gpu)
              (fetch Page-Fetch)
              (resources Host-Resources)
              (events Host-Events)
              (clock Host-Clock)
              (out Standard-Output))
  (→ Unit) (! IO Suspend)
  (report-ready events)
  (let ((dataset (linked-dataset resources files photographs))
        (format (● (request-device gpu) format)))
    (train (new Photographs (photograph (lambda (image) (dataset-photograph gpu dataset image))))
           gpu
           clock
           out
           (dataset-scene gpu dataset)
           (options-of (page-address fetch))
           (shown-on-canvas gpu format)))
  (unit))
