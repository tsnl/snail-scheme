;; WGSL programs shared by the graphics, tensor and splat libraries.
(generate-library (snail shell graphics shaders)
                  (import
                   (snail core base)
                   (snail shell resource)
                   (snail shell graphics wgsl))
                  (lambda ((resources Host-Resources))
                    (shader-library resources (list "snail" "shell" "graphics" "shaders")
                                    (list (Pair "blit-shader" (link-file "blit.wgsl.scm"))
                                          (Pair "atlas-shader" (link-file "atlas.wgsl.scm"))
                                          (Pair "tone-shader" (link-file "tone.wgsl.scm"))
                                          (Pair "post-shader" (link-file "post.wgsl.scm"))
                                          (Pair "scan-shader" (link-file "scan.wgsl.scm"))
                                          (Pair "radix-sort-shader"
                                                (link-file "radix-sort.wgsl.scm"))
                                          (Pair "splat-project-shader"
                                                (link-file "splat-project.wgsl.scm"))
                                          (Pair "splat-draw-shader"
                                                (link-file "splat-draw.wgsl.scm"))
                                          (Pair "splat-present-shader"
                                                (link-file "splat-present.wgsl.scm"))
                                          (Pair "splat-tiles-shader"
                                                (link-file "splat-tiles.wgsl.scm"))
                                          (Pair "splat-count-shader"
                                                (link-file "splat-count.wgsl.scm"))
                                          (Pair "splat-keys-shader"
                                                (link-file "splat-keys.wgsl.scm"))
                                          (Pair "splat-ranges-shader"
                                                (link-file "splat-ranges.wgsl.scm"))
                                          (Pair "splat-forward-shader"
                                                (link-file "splat-forward.wgsl.scm"))
                                          (Pair "splat-forward-state-shader"
                                                (link-file "splat-forward-state.wgsl.scm"))
                                          (Pair "splat-backward-shader"
                                                (link-file "splat-backward.wgsl.scm"))
                                          (Pair "splat-ssim-shader"
                                                (link-file "splat-ssim.wgsl.scm"))
                                          (Pair "splat-ssim-forward-shader"
                                                (link-file "splat-ssim-forward.wgsl.scm"))
                                          (Pair "splat-ssim-backward-shader"
                                                (link-file "splat-ssim-backward.wgsl.scm"))
                                          (Pair "splat-place-shader"
                                                (link-file "splat-place.wgsl.scm"))
                                          (Pair "splat-normals-shader"
                                                (link-file "splat-normals.wgsl.scm"))
                                          (Pair "splat-knn-shader"
                                                (link-file "splat-knn.wgsl.scm"))))))
