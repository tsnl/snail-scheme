;; A sampled fullscreen triangle copies between textures of different sizes
;; and color formats. Only this pipeline depends on the destination format.
(define-library (snail shell graphics compositor)
  (export Compositor make-compositor composite! present! release-compositor)
  (import
   (snail core base)
   (snail shell gpu)
   (only (snail shell graphics shaders) blit-shader)
   (only (snail shell graphics passes) screen-group screen-pass))
  (begin
    (record Compositor
      ((pipeline Gpu-Render-Pipeline)
       (sampler Gpu-Sampler)
       (bound (Option (Pair Gpu-Texture-View Gpu-Bind-Group)))))
    (define (make-compositor (gpu Gpu) (format Texture-Format)) (→ Compositor)
      (let* ((module ((● gpu create-shader-module)
                      (new Shader-Module-Descriptor (label "compositor") (code blit-shader))))
             (pipeline ((● gpu create-render-pipeline)
                        (new Render-Pipeline-Descriptor (label "compositor/blit") (module module)
                             (vertex-entry "blit_vertex") (buffers (Nil))
                             (fragment (Some (new Fragment-State (entry "blit_fragment")
                                                  (targets (list (Some (new Color-Target
                                                                         (format format)
                                                                         (blend (None)))))))))
                             (topology (Triangle-List)) (cull (Cull-None)) (depth (None)))))
             (sampler ((● gpu create-sampler) (new Sampler-Descriptor (label "compositor/linear")
                                                   (mag-filter (Linear))
                                                   (min-filter (Linear))
                                                   (mipmap-filter (Nearest))
                                                   (address (Clamp-To-Edge))))))
        ((● gpu destroy) (Module-Object module))
        (new Compositor (pipeline pipeline) (sampler sampler) (bound (None)))))
    (define (source-group! (gpu Gpu) (c Compositor) (source Gpu-Texture-View)) (→ Gpu-Bind-Group)
      (let ((bind (lambda ()
                    (let ((g (screen-group gpu "compositor/input" (● c pipeline)
                                           (list (Texture-Entry 0 source)
                                                 (Sampler-Entry 1 (● c sampler))))))
                      (set! (● c bound) (Some (new Pair (first source) (second g)))) g))))
        (match (● c bound)
          ((Some (Pair view group)) (if (= (gpu-handle-id source) (gpu-handle-id view)) group
                                        (begin ((● gpu destroy) (Bind-Group-Object group)) (bind))))
          ((None) (bind)))))
    (define (composite! (gpu Gpu) (c Compositor) (encoder Gpu-Command-Encoder)
                        (source Gpu-Texture-View) (target Gpu-Texture-View)) (→ Unit)
                        (screen-pass gpu
                                     encoder
                                     target
                                     (● c pipeline)
                                     (source-group! gpu c source)))
    ;; The host owns the acquired surface image. Its temporary view is only
    ;; needed until this command buffer is submitted.
    (define (present! (gpu Gpu) (c Compositor) (encoder Gpu-Command-Encoder)
                      (source Gpu-Texture-View) (surface Image)) (→ Unit)
                      (let ((view (view-of gpu (● surface texture) 1)))
                        (composite! gpu c encoder source view)
                        ((● gpu destroy) (View-Object view))))
    (define (release-compositor (gpu Gpu) (c Compositor)) (→ Unit)
      (match (● c bound)
        ((Some item) ((● gpu destroy) (Bind-Group-Object (● item second))))
        (_ (unit)))
      ((● gpu destroy) (Sampler-Object (● c sampler)))
      ((● gpu destroy) (Pipeline-Object (● c pipeline))))))
