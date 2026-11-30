;; Full-screen passes. A frame is lit into a `Post`'s light target,
;; `light-format` so a highlight can be brighter than 1, and `draw-post`
;; brings it to the screen in two more passes: tone mapping into an 8-bit
;; target, then FXAA into the canvas (post.wgsl.scm). A `Post` is made once for the canvas's
;; format and size and a `Tone`, and resized with the canvas.
(define-library (snail shell graphics passes)
  (export
   light-format
   Post
   Post-Targets
   Tone
   Neutral
   Filmic
   Photographic
   make-post
   resize-post release-post
   draw-post screen-pass screen-group)
  (import
   (snail core base)
   (snail shell wire)
   (snail shell gpu)
   (only (snail shell graphics kernel) compute-kernel kernel-group dispatch-texels)
   (snail shell graphics shaders))
  (begin

    ;; ---- Tone mapping and FXAA ----

    (define light-format (→ Texture-Format) (Rgba16-Float))

    ;; How light becomes the screen's colors: `Neutral` for light already
    ;; in display terms, which keeps colors below 0.8 as they are;
    ;; `Filmic` applies Hable's curve per channel. `Photographic` preserves
    ;; hue through the shoulder. Both encode scene-linear light as sRGB.
    (enum Tone
      (Neutral)
      (Filmic)
      (Photographic)
      (deriving Serialize Deserialize))

    ;; The tone curve and its pipeline, FXAA's pipeline and sampler, and
    ;; the targets for the canvas's size.
    (record Post
      ((curve Tone)
       (tone Gpu-Compute-Pipeline)
       (fxaa Gpu-Render-Pipeline)
       (sampler Gpu-Sampler)
       (targets Post-Targets)))

    ;; The light the frame is lit into, the tone-mapped 8-bit target, and
    ;; the groups each pass reads them through.
    (record Post-Targets
      ((width I32)
       (height I32)
       (light Gpu-Texture)
       (light-view Gpu-Texture-View)
       (toned Gpu-Texture)
       (toned-view Gpu-Texture-View)
       (tone-group Gpu-Bind-Group)
       (fxaa-group Gpu-Bind-Group)))

    (define (make-post (gpu Gpu) (format Texture-Format) (width I32) (height I32) (curve Tone))
      (→ Post)
      (let* ((module
              ((● gpu create-shader-module)
               (new Shader-Module-Descriptor (label "post")
                    (code (string-append tone-shader post-shader)))))
             (tone (compute-kernel gpu module "post"
                                   (match curve
                                     ((Neutral) "tone_neutral")
                                     ((Filmic) "tone_filmic")
                                     ((Photographic) "tone_photographic"))))
             (fxaa (screen-pipeline gpu module "fxaa_fragment" format))
             (sampler ((● gpu create-sampler) (new Sampler-Descriptor
                                                (label "post/bilinear")
                                                (mag-filter (Linear))
                                                (min-filter (Linear))
                                                (mipmap-filter (Nearest))
                                                (address (Clamp-To-Edge))))))
        ((● gpu destroy) (Module-Object module))
        (new Post
          (curve curve)
          (tone tone)
          (fxaa fxaa)
          (sampler sampler)
          (targets (post-targets gpu tone fxaa sampler width height)))))

    ;; Targets of the new size; the old go.
    (define (resize-post (gpu Gpu) (post Post) (width I32) (height I32)) (→ Post)
      (let ((old (● post targets)))
        (for-each (lambda (group) ((● gpu destroy) (Bind-Group-Object group)))
                  (list (● old tone-group) (● old fxaa-group)))
        (for-each (lambda (view) ((● gpu destroy) (View-Object view)))
                  (list (● old light-view) (● old toned-view)))
        (for-each (lambda (texture) ((● gpu destroy) (Texture-Object texture)))
                  (list (● old light) (● old toned)))
        (Post-targets-set post
                          (post-targets gpu (● post tone)
                                        (● post fxaa)
                                        (● post sampler)
                                        width
                                        height))))

    (define (release-post (gpu Gpu) (post Post)) (→ Unit)
      (let ((t (● post targets)))
        (for-each (lambda (obj) ((● gpu destroy) obj))
                  (list (Compute-Pipeline-Object (● post tone))
                        (Pipeline-Object (● post fxaa))
                        (Sampler-Object (● post sampler))
                        (Bind-Group-Object (● t tone-group)) (Bind-Group-Object (● t fxaa-group))
                        (View-Object (● t light-view)) (View-Object (● t toned-view))
                        (Texture-Object (● t light)) (Texture-Object (● t toned))))))
    (define (post-targets (gpu Gpu) (tone Gpu-Compute-Pipeline)
                          (fxaa Gpu-Render-Pipeline)
                          (sampler Gpu-Sampler)
                          (width I32)
                          (height I32))
      (→ Post-Targets)
      (let* ((light (screen-target gpu "post/light" width height light-format))
             (toned ((● gpu create-texture)
                     (new Texture-Descriptor (label "post/toned") (width width) (height height)
                          (layers 1)
                          (mips 1)
                          (format (Rgba8-Unorm))
                          (usage (list (Storage-Binding) (Texture-Binding))))))
             (light-view (view-of gpu light 1))
             (toned-view (view-of gpu toned 1)))
        (new Post-Targets (width width) (height height)
             (light light)
             (light-view light-view)
             (toned toned)
             (toned-view toned-view)
             (tone-group (kernel-group gpu
                                       tone
                                       0
                                       "post/tone"
                                       (list (Texture-Entry 0 light-view)
                                             (Texture-Entry 3 toned-view))))
             (fxaa-group (screen-group gpu "post/fxaa"
                                       fxaa
                                       (list (Texture-Entry 1 toned-view)
                                             (Sampler-Entry 2 sampler)))))))

    ;; The light tone-mapped, then smoothed into `canvas`.
    (define (draw-post (gpu Gpu)
                       (encoder Gpu-Command-Encoder)
                       (canvas Gpu-Texture-View)
                       (post Post))
      (→ Unit)
      (let ((pass ((● gpu begin-compute-pass) encoder)))
        ((● gpu set-compute-pipeline) pass (● post tone))
        ((● gpu set-compute-bind-group) pass 0 (● post targets tone-group))
        (dispatch-texels gpu pass (● post targets width) (● post targets height))
        ((● gpu end-compute-pass) pass))
      (screen-pass gpu encoder canvas (● post fxaa) (● post targets fxaa-group)))

    ;; One triangle over `target`, every pixel of which it writes.
    (define (screen-pass (gpu Gpu) (encoder Gpu-Command-Encoder)
                         (target Gpu-Texture-View)
                         (pipeline Gpu-Render-Pipeline)
                         (group Gpu-Bind-Group))
      (→ Unit)
      (let ((pass ((● gpu begin-render-pass) encoder
                   (new Render-Pass-Descriptor
                     (colors (list (Some (new Color-Attachment (resolve (None))
                                              (view target)
                                              (load (Clear (new Color
                                                             (red 0.0)
                                                             (green 0.0)
                                                             (blue 0.0)
                                                             (alpha 1.0))))
                                              (store #t)))))
                     (depth (None))))))
        ((● gpu set-pipeline) pass pipeline)
        ((● gpu set-bind-group) pass 0 group)
        ((● gpu draw) pass 3 1 0 0)
        ((● gpu end-pass) pass)))

    (define (screen-pipeline (gpu Gpu)
                             (module Gpu-Shader-Module)
                             (entry String)
                             (format Texture-Format))
      (→ Gpu-Render-Pipeline)
      ((● gpu create-render-pipeline)
       (new Render-Pipeline-Descriptor
         (label (string-append "post/" entry))
         (module module)
         (vertex-entry "post_vertex")
         (buffers (Nil))
         (fragment (Some (new Fragment-State
                           (entry entry)
                           (targets
                            (list (Some (new Color-Target
                                          (format format)
                                          (blend (None)))))))))
         (topology (Triangle-List))
         (cull (Cull-None))
         (depth (None)))))

    (define (screen-target (gpu Gpu)
                           (label String)
                           (width I32)
                           (height I32)
                           (format Texture-Format))
      (→ Gpu-Texture)
      ((● gpu create-texture) (new Texture-Descriptor
                                (label label)
                                (width width)
                                (height height)
                                (layers 1)
                                (mips 1)
                                (format format)
                                (usage
                                 (list (Render-Attachment) (Texture-Binding) (Texture-Copy-Src))))))

    (define (screen-group (gpu Gpu) (label String)
                          (pipeline Gpu-Render-Pipeline)
                          (entries (List Bind-Group-Entry)))
      (→ Gpu-Bind-Group)
      ((● gpu create-bind-group) (new Bind-Group-Descriptor
                                   (label label)
                                   (pipeline (Render-Pipeline pipeline))
                                   (group 0)
                                   (entries entries))))

    ))
