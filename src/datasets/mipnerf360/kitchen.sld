;; Mip-NeRF 360's kitchen, one of its indoor scenes: its sparse
;; reconstruction and its 279 photographs at a half of their size,
;; images_2, at which 3D Gaussian Splatting trains the indoor scenes. They
;; are read into the machine's cache the first time this library is built,
;; and linked from there ((datasets mipnerf360)).
(generate-library (datasets mipnerf360 kitchen)
                  (import
                   (snail core base)
                   (only (snail core io) Fs Host-Environment)
                   (only (snail shell web) Host-Web)
                   (datasets mipnerf360))
                  (legacy-mutation)
                  (lambda ((fs Fs) (web Host-Web) (environment Host-Environment))
                    (scene-library fs web environment
                                   (list "datasets" "mipnerf360" "kitchen")
                                   "kitchen"
                                   "images_2")))
