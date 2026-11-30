;; Mip-NeRF 360's flowers, one of its outdoor scenes: its sparse
;; reconstruction and its 173 photographs at a quarter of their size,
;; images_4, at which 3D Gaussian Splatting trains the outdoor scenes. They
;; are read into the machine's cache the first time this library is built,
;; and linked from there ((datasets mipnerf360)).
(generate-library (datasets mipnerf360 flowers)
                  (import
                   (snail core base)
                   (only (snail core io) Fs Process-Environment)
                   (only (snail shell web) Web)
                   (datasets mipnerf360))
                  (lambda ((fs Fs) (web Web) (environment Process-Environment))
                    (scene-library fs web environment
                                   (list "datasets" "mipnerf360" "flowers")
                                   "flowers"
                                   "images_4")))
