;; The test's shaders, printed to WGSL when this library is built: `paint`
;; fills a target with a uniform's color, and `square` squares numbers in
;; a storage buffer.
(generate-library (gpu-test shaders)
                  (import
                   (snail core base)
                   (snail shell resource)
                   (snail shell graphics wgsl))
                  (lambda ((resources Host-Resources))
                    (shader-library resources (list "gpu-test" "shaders")
                                    (list (Pair "paint" (link-file "paint.wgsl.scm"))
                                          (Pair "water-probe" (link-file "water.wgsl.scm"))
                                          (Pair "square" (link-file "square.wgsl.scm"))))))
