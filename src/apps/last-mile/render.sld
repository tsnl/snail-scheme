;; The city and its cast, drawn by the forward renderer in one metre-scale
;; world: the streets nearby, and each vehicle, lamp, mark and person an
;; instance of its mesh, posed each tick.
(define-library (apps last-mile render)
  (export Renderer
          Chase
          follow
          make-renderer
          street-camera
          street-exposure
          draw!
          render-resolution
          reset-view!)
  (import
   (snail core base)
   (apps last-mile lamps)
   (snail shell math)
   (snail shell app)
   (only (snail shell gpu) Gpu)
   (only (snail shell graphics pod) Vec4f Vec3f Vec2f Mat4x4f)
   (only (snail shell graphics animation)
         posed-nodes
         skin-palette
         named-branch
         unit-matrix
         product-column)
   (snail shell graphics gltf animation)
   (snail shell graphics gltf)
   (only (snail shell graphics raster) camera-3d PinholeRange Camera3D Camera3D-scene-time-set)
   (snail shell graphics forward scene)
   (only (snail shell graphics passes) Photographic)
   (snail shell graphics forward environment)
   (snail shell graphics scene)
   (snail shell graphics resources)
   (prefix (snail shell graphics renderer) api:)
   (snail shell game physics)
   (snail shell game atlas)
   (only (snail shell game chassis) chassis-clearance walker-height)
   (snail shell game vehicle)
   (prefix (snail shell game rigid-body) rigid:)
   (snail shell game boarding)
   (snail shell game humanoid)
   (snail shell game pedestrian)
   (snail shell game scenery)
   (only (snail shell graphics mesh) Box)
   (snail shell graphics forward lights)
   (apps last-mile district)
   (apps last-mile city)
   (apps last-mile game))
  (begin
    ;; Where everything the cast draws is this frame: each car's mount, the
    ;; taxi's first; each car's brake lamps; the stand's marks; and each
    ;; person's joints.
    (record Poses
      ((cars (List Mat4x4f))
       (brakes (List Mat4x4f))
       (marks (List Mat4x4f))
       (people (List (List Mat4x4f)))))
    (record Renderer
      ((ground Area)
       (streets Streets)
       (marked-stand I64)
       (marks (List Mat4x4f))
       (sector I64)
       (actor Humanoid)
       (forward-renderer api:Renderer)
       (poses Poses)
       (time F64)
       (rig (Option Chase))))
    (define (rgba (x F32) (y F32) (z F32) (w F32)) (→ Vec4f) (new Vec4f (x x) (y y) (z z) (w w)))
    ;; Equinox sunlight at San Francisco's latitude in the rotated street
    ;; frame. Wind follows elapsed simulation time through midnight and saves.
    (define (solar-angle (minute I64)) (→ F64)
      (* (/ (- (i64->f64 minute) 360.0) 720.0) pi))

    (define (sky-period (minute I64)) (→ I64)
      (cond ((or (< minute 330) (>= minute 1140)) 3)
            ((< minute 550) 0)
            ((< minute 975) 1)
            (else 2)))
    (define (street-sun (minute I64)) (→ rigid:V3)
      (let* ((angle (solar-angle minute)) (s (sin angle)) (east (cos angle))
             (sun (rigid:v3 (- (* 0.9876 east) (* 0.0964 s))
                            (* 0.79 s)
                            (+ (* 0.1573 east) (* 0.6047 s)))))
        (rigid:unit-vector (if (< s 0.0) (rigid:scaled sun -1.0) sun))))

    ;; The moonlit environment already includes ambient light. Lift exposure
    ;; by half a stop through dusk to keep the street and headlights legible.
    (define (street-exposure (minute I64)) (→ F32)
      (let* ((up (* 0.79 (sin (solar-angle minute))))
             (t (max 0.0 (min 1.0 (/ (- 0.20 up) 0.34)))))
        (f64->f32 (* 1.10 (expt 2.0 (* (* 0.5 (* t t)) (- 3.0 (* 2.0 t))))))))

    (define (column (x F64) (y F64) (z F64) (scale F64)) (→ Vec4f)
      (rgba (f64->f32 (* x scale)) (f64->f32 (* y scale)) (f64->f32 (* z scale)) 0.0))

    ;; Local +z is the model's nose. Sample front/back and side-to-side at
    ;; the wheels, then build an orthonormal frame on their contact plane.
    (define (mount (g Area) (b Body) (lean F64) (sx F64) (sy F64) (sz F64)) (→ Mat4x4f)
      (let* ((p (● b position)) (f (forward (● b heading))) (fx (● f x)) (fz (● f z))
             (l (xz fz (- 0.0 fx)))
             (rise (if (= lean 0.0) 0.0 (* lean (area-slope g p f 2.376))))
             (bank (if (= lean 0.0) 0.0 (* lean (area-slope g p l 1.6))))
             (nz (/ 1.0 (sqrt (+ 1.0 (* rise rise)))))
             (ny (/ 1.0 (sqrt (+ (+ 1.0 (* rise rise)) (* bank bank)))))
             (ux (* ny (- 0.0 (+ (* rise fx) (* bank (● l x))))))
             (uz (* ny (- 0.0 (+ (* rise fz) (* bank (● l z))))))
             (height (area-height g p)))
        (new Mat4x4f
          (x (column (* nz (- (* ny fz) (* uz rise))) (* nz (- (* uz fx) (* ux fz)))
                     (* nz (- (* ux rise) (* ny fx))) sx))
          (y (column ux ny uz sy)) (z (column fx rise fz (* nz sz)))
          (w (rgba (f64->f32 (● p x)) (f64->f32 height) (f64->f32 (● p z)) 1.0)))))


    (define (crew (model Rigged)) (→ Humanoid)
      (new Humanoid
        (rig (● model rig))
        (idle (named-clip model "idle"))
        (walk (named-clip model "walk"))
        (brace (named-clip model "shoot"))
        (drive (named-clip model "racingIdle"))
        (upper-body (named-branch (● model rig) "Spine"))))
    (define (display-body (a Body) (b Body) (t F64)) (→ Body)
      (if (> (distance (● a position) (● b position)) 18.0) b (between-bodies a b t)))
    (define (bones (g Area) (h Humanoid) (a Body) (b Body) (ga Gait) (gb Gait) (t F64) (clock F64))
      (→ (List Mat4x4f))
      (let ((gait (between-gaits ga gb t)))
        (skin-palette (● h rig) (posed-nodes (● h rig) (humanoid-pose h gait clock 0.0)
                                             (mount g
                                                    (display-body a b t)
                                                    (● gait seat)
                                                    0.47
                                                    0.47
                                                    0.47)))))
    (define (basis-column (v rigid:V3) (scale F64)) (→ Vec4f)
      (column (● v x) (● v y) (● v z) scale))
    (define (body-mount (a rigid:RigidBody) (b rigid:RigidBody) (t F64) (side F64) (lift F64)
                        (sx F64) (sy F64) (sz F64)) (→ Mat4x4f)
                        (let* ((delta (rigid:v- (● b center) (● a center)))
                               (f (if (> (rigid:squared delta) 324.0) 1.0 t))
                               (q
                                (rigid:between-rotations (● a orientation) (● b orientation) f))
                               (p (rigid:v+ (rigid:v+ (● a center) (rigid:scaled delta f))
                                            (rigid:rotated q
                                                           (rigid:v3 side
                                                                     (negate lift)
                                                                     0.0)))))
                          (new Mat4x4f
                            (x (basis-column (rigid:rotated q (rigid:v3 -1.0 0.0 0.0)) sx))
                            (y (basis-column (rigid:rotated q (rigid:v3 0.0 1.0 0.0)) sy))
                            (z (basis-column (rigid:rotated q (rigid:v3 0.0 0.0 -1.0)) sz))
                            (w (rgba (f64->f32 (● p x))
                                     (f64->f32 (● p y))
                                     (f64->f32 (● p z))
                                     1.0)))))
    (define (actor-bones (g Area) (h Humanoid) (before Shift) (now Shift) (slot I64)
                         (a Body) (b Body) (ga Gait) (gb Gait) (t F64) (clock F64))
      (→ (List Mat4x4f))
      (match (fall-at now slot)
        ((Some k) (let* ((c (● k motion))
                         (prev (match (fall-at before slot) ((Some old) (● old motion)) (_ c)))
                         (rise (min 1.0 (max 0.0 (/ (- (● k rest) 0.28) 0.52))))
                         (upright (rigid:copy-rigid c)) (p (● b position)))
                    (set! (● upright orientation) (rigid:around-y (negate (● b heading))))
                    (set! (● upright center)
                          (rigid:v3 (● p x) (+ (area-height g p) walker-height) (● p z)))
                    (skin-palette (● h rig)
                                  (posed-nodes (● h rig) (humanoid-pose h resting clock 0.0)
                                               (if (> rise 0.0)
                                                   (body-mount c
                                                               upright
                                                               rise
                                                               0.0
                                                               walker-height
                                                               0.47
                                                               0.47
                                                               0.47)
                                                   (body-mount prev
                                                               c
                                                               t
                                                               0.0
                                                               walker-height
                                                               0.47
                                                               0.47
                                                               0.47))))))
        (_ (bones g h a b ga gb t clock))))
    (define (cab-rider (g Area)
                       (h Humanoid)
                       (before Shift)
                       (now Shift)
                       (driver Bool)
                       (t F64)
                       (clock F64))
      (→ (List Mat4x4f))
      (let* ((a (● before game)) (b (● now game))
             (ra (if driver (● a driver) (● a passenger)))
             (rb (if driver (● b driver) (● b passenger)))
             (ga (if driver (● a gait) (● a passenger-gait)))
             (gb (if driver (● b gait) (● b passenger-gait))))
        (if (and (aboard? ra) (aboard? rb))
            (let ((m (body-mount (list-ref (● before cars) 0) (list-ref (● now cars) 0) t
                                 (* (if driver -0.21 0.21) (● sedan width))
                                 chassis-clearance
                                 0.47
                                 0.47
                                 0.47)))
              (skin-palette (● h rig)
                            (posed-nodes (● h rig)
                                         (humanoid-pose h (between-gaits ga gb t) clock 0.0)
                                         m)))
            (actor-bones g
                         h before now (if driver 0 1)
                         (if driver (driver-body a) (passenger-body a))
                         (if driver (driver-body b) (passenger-body b))
                         ga gb t clock))))
    (define blank-model (→ Gltf)
      (new Gltf (buffers (Nil)) (size 0) (images (Nil)) (materials (Nil)) (placed (Nil))))
    (define (xyz (x F32) (y F32) (z F32)) (→ Vec3) (new Vec3 (x x) (y y) (z z)))
    (define (braking? (s Shift) (i I64)) (→ Bool)
      (match (list-drop (● s braking) i) ((Cons b _) b) (_ #f)))
    (define (translated (m Mat4x4f) (x F32) (y F32) (z F32)) (→ Mat4x4f)
      (new Mat4x4f (x (● m x)) (y (● m y)) (z (● m z)) (w (product-column m (rgba x y z 1.0)))))
    ;; Each arc segment rests on its own terrain sample. Its rigid joint moves
    ;; to the next fare with the fleet, so boarding does not rebuild the city.
    (define zone-segments (→ I64) 24)
    (define (zone-stand (w Game)) (→ I64)
      (match (● (objective w) kind)
        ((Collect) (pickup-index (● w dispatch)))
        ((Deliver) (drop-index (● w dispatch)))
        (_ -1)))
    (define (zone-poses (g Area) (id I64)) (→ (List Mat4x4f))
      (if (< id 0) (map (lambda (_) (translated unit-matrix 0.0 -30.0 0.0)) (iota zone-segments))
          (let ((p (● (stand id) stop)))
            (map (lambda (i) (zone-pose g p i)) (iota zone-segments)))))
    (define (zone-pose (g Area) (p XZ) (i I64)) (→ Mat4x4f)
      (let* (
             (angle (* (* 2.0 pi) (/ (i64->f64 i) (i64->f64 zone-segments))))
             (pos (offset p (forward angle) stand-radius))
             (local (any? (lambda (s) (= (● s id) (sector-id (● g atlas) pos))) (● g sectors))))
        (if local (let ((m (mount g (body pos (+ angle (* 0.5 pi))) 1.0 0.27 0.045 1.36)))
                    (translated m 0.0 2.0 0.0))
            (translated unit-matrix 0.0 -30.0 0.0))))
    (define (world-poses (g Area)
                         (h Humanoid)
                         (marks (List Mat4x4f))
                         (before Shift)
                         (now Shift)
                         (t F64)
                         (clock F64))
      (→ Poses)
      (let* ((a (● before game)) (w (● now game))
             (cars (map (lambda (p)
                          (body-mount (● p first)
                                      (● p second)
                                      (if (> (rigid:squared
                                              (rigid:v- (● p second center) (● p first center)))
                                             100.0)
                                          1.0
                                          t)
                                      0.0
                                      chassis-clearance
                                      1.25
                                      1.4
                                      1.8))
                        (zip (● before cars) (● now cars))))
             (walkers (map-indexed (lambda (i p) (let ((u (● p first)) (v (● p second)))
                                                   (actor-bones g
                                                                h before now (+ i 2)
                                                                (● u body)
                                                                (● v body)
                                                                (● u gait)
                                                                (● v gait)
                                                                t
                                                                (+ clock (* (i64->f64 i) 0.37)))))
                                   (zip (● a residents) (● w residents)))))
        (new Poses
          (cars cars)
          (brakes (map-indexed (lambda (i m) (brake-mount m (= i 0) (braking? now i))) cars))
          (marks marks)
          (people (append (list (cab-rider g h before now #t t clock)
                                (cab-rider g h before now #f t (+ clock 0.28)))
                          walkers)))))

    (define (street-samples (g Graphics)) (→ I32) (if (= (● g samples) 4) 4 1))

    ;; The cast's meshes, each drawn as one instance a vehicle, lamp, mark
    ;; or person.
    (define (cast-meshes (m ResourceManager)
                         (read (Fn (List String) → (List Bytes)))
                         (models (List Bytes))
                         (people Rigged))
      (→ (List (Pair String (Counted MeshResource))))
      (list
       (entry "taxi" (gltf-mesh m (lit-car (read-gltf (list-ref models 0) "./") #t) read (None)))
       (entry "car" (gltf-mesh m (lit-car (read-gltf (list-ref models 1) "./") #f) read (None)))
       (entry "brake" (gltf-mesh m (brake-model blank-model) read (None)))
       (entry "marker" (gltf-mesh m (with-shapes blank-model
                                                 (list
                                                  (piece (Box) (new Vec3f (x 0.0) (y 0.0) (z 0.0))
                                                         (new Vec3f (x 1.0) (y 1.0) (z 1.0))
                                                         (rgb 255 187 45) 2.4)))
                                  read (None)))
       (entry "crew"
              (gltf-mesh m (● people model) read (Some (pack-skin (list (● people binding))))))))
    ;; Each kind of car's lamps where the car stands at the origin, brake
    ;; off and on, and the city's fixtures.
    (define (lamp-sets (m ResourceManager) (streets Streets))
      (→ (List (Pair String (Counted LightSet))))
      (let ((lamps (lambda ((taxi Bool) (brake Bool)) (→ (Counted LightSet))
                     (make-light-set m (Moving (car-lights unit-matrix taxi brake))))))
        (list (entry "taxi" (lamps #t #f))
              (entry "taxi-braking" (lamps #t #t))
              (entry "car" (lamps #f #f))
              (entry "car-braking" (lamps #f #t))
              (entry "fixtures" (make-light-set m (Fixtures (● streets lights)))))))
    (define (sky-name (period I64)) (→ String) (string-append "sky-" (show period)))
    ;; The city's one pack: its streets, its cast, their lamps and the
    ;; city's fixtures, the sun, which casts shadows, and the sky of each
    ;; time of day. The renderer holds them all from then on.
    (define (city-renderer (m ResourceManager)
                           (read (Fn (List String) → (List Bytes)))
                           (models (List Bytes))
                           (streets Streets) (people Rigged))
      (→ api:Renderer)
      (let* ((pack
              (resource-pack (append (street-meshes streets) (cast-meshes m read models people))
                             (lamp-sets m streets)
                             (list (entry "sun" (make-directional-light m (Some 1024))))
                             (map (lambda (p)
                                    (entry (sky-name p) (make-sky-resource m (daylight-bytes p))))
                                  (iota 4))
                             (Nil)))
             (r (api:make-renderer m pack 1)))
        (release-pack! pack)
        r))
    (define (make-renderer (m ResourceManager)
                           (read (Fn (List String) → (List Bytes))) (models (List Bytes))
                           (streets Streets) (g Area) (s Shift)) (→ Renderer)
                           (let* ((w (● s game))
                                  (people (read-rigged-gltf (list-ref models 2) "./" read))
                                  (actor (crew people))
                                  (marked (zone-stand w)) (marks (zone-poses g marked)))
                             (new Renderer
                               (ground g)
                               (streets streets)
                               (marks marks)
                               (marked-stand marked)
                               (sector (● g center))
                               (actor actor)
                               (poses (world-poses g actor marks s s 1.0 0.0))
                               (time -1.0)
                               (rig (None))
                               (forward-renderer (city-renderer m read models streets people)))))
    ;; A new stand's marks, or the stand's in a new area, whose sectors are
    ;; the ones it marks.
    (define (refresh! (r Renderer) (w Game)) (→ Unit)
      (unless (= (● r sector) (● r ground center))
        (set! (● r sector) (● r ground center))
        (set! (● r marked-stand) -2))
      (let ((id (zone-stand w)))
        (unless (= id (● r marked-stand))
          (set! (● r marks) (zone-poses (● r ground) id))
          (set! (● r marked-stand) id)
          (set! (● r time) -1.0))))
    ;; The camera owns a world-space focus, its velocity and an orbit heading.
    ;; Integrate a critically damped spring exactly for each presentation interval.
    (record Chase
      ((focus rigid:V3)
       (velocity rigid:V3)
       (heading F64)
       (boom F64)))
    (define (follow (rig (Option Chase)) (target rigid:V3) (heading F64) (dt F64) (length F64))
      (→ Chase)
      (match rig
        ((Some old)
         (let* ((delta (rigid:v- (● old focus) target))
                (rate 9.0) (decay (exp (* (negate rate) dt)))
                (slope (rigid:v+ (● old velocity) (rigid:scaled delta rate)))
                (angle (- heading (● old heading))))
           (if (< (rigid:squared delta) 576.0)
               (new Chase
                 (focus
                  (rigid:v+ target (rigid:scaled (rigid:v+ delta (rigid:scaled slope dt)) decay)))
                 (velocity
                  (rigid:scaled (rigid:v- (● old velocity) (rigid:scaled slope (* rate dt))) decay))
                 (heading
                  (+ (● old heading) (* (- 1.0 (exp (* -4.0 dt))) (atan2 (sin angle) (cos angle)))))
                 (boom (● old boom)))
               (follow (None) target heading dt length))))
        (_ (new Chase
             (focus target)
             (velocity (rigid:v3 0.0 0.0 0.0))
             (heading heading)
             (boom length)))))
    (define (camera! (r Renderer) (b Body) (h F64) (seated Bool) (yaw F64) (pitch F64)
                     (elapsed I32) (aspect F64)) (→ Camera3D)
                     (let* ((g (● r ground)) (p (● b position)) (dt (* 0.001 (i32->f64 elapsed)))
                            (v (● b velocity))
                            (lead (if seated 0.18 0.0))
                            (length (if seated 8.3 5.6))
                            (target
                             (rigid:v3 (+ (● p x) (* lead (● v x))) h (+ (● p z) (* lead (● v z)))))
                            (rig (follow (● r rig) target (● b heading) dt length))
                            (center (xz (● rig focus x) (● rig focus z)))
                            (ahead (forward (+ (if seated (● rig heading) (● b heading)) yaw)))
                            (back (xz (negate (● ahead x)) (negate (● ahead z))))
                            (limit (max 0.20 (- (area-trace-distance g center back (+ length 0.45))
                                                0.45)))
                            (wanted (* length (cos pitch)))
                            (d (min limit
                                    (+ (● rig boom)
                                       (* (- 1.0 (exp (* -5.0 dt))) (- wanted (● rig boom))))))
                            (eye (offset center back d))
                            (at (offset center ahead 2.0))
                            (y (● rig focus y)))
                       (set! (● r rig) (Some (Chase-boom-set rig d)))
                       (camera-3d
                        (new Vec3f (x (f64->f32 (● eye x)))
                             (y (f64->f32 (max (+ 0.45 (area-height g eye))
                                               (+ (+ y 1.5) (* length (sin pitch))))))
                             (z (f64->f32 (● eye z))))
                        (new Vec3f
                          (x (f64->f32 (● at x)))
                          (y (f64->f32 (+ y 1.38)))
                          (z (f64->f32 (● at z))))
                        (PinholeRange 1.0 0.35 32000.0) aspect)))
    (define (reset-view! (r Renderer)) (→ Unit) (set! (● r rig) (None)) (set! (● r time) -1.0))
    (define (render-resolution (r Renderer)) (→ String)
      (let ((size (api:renderer-size (● r forward-renderer))))
        (if (= (● size first) 0)
            "Preparing first frame"
            (string-append (show (● size first)) "×" (show (● size second)) " · "
                           (show (● (api:renderer-forward (● r forward-renderer)) target samples))
                           "× MSAA"))))
    (define (street-camera (r Renderer) (s Shift) (aspect F64)) (→ Camera3D)
      (let* ((b (carrier (● s game))) (h (area-height (● r ground) (● b position))))
        (camera! r b h (aboard? (● s game driver)) 0.0 0.28 0 aspect)))
    ;; What the cast draws: each mesh's instances, a person's bones its root
    ;; then its joints, which are already in the world.
    (define (cast-draws (p Poses)) (→ (List api:Draw))
      (let ((drawn (lambda ((mesh String) (bones (List Mat4x4f)) (k I64)) (→ api:Draw)
                     (new api:Draw
                       (mesh mesh)
                       (bones bones)
                       (frames (map (lambda (_) 0) (iota k)))))))
        (list (drawn "taxi" (take (● p cars) 1) 1)
              (drawn "car" (list-drop (● p cars) 1) (- (length (● p cars)) 1))
              (drawn "brake" (● p brakes) (length (● p brakes)))
              (drawn "marker" (● p marks) (length (● p marks)))
              (drawn "crew"
                     (concatenate (map (lambda (joints) (Cons unit-matrix joints)) (● p people)))
                     (length (● p people))))))
    (define (street-draws (r Renderer)) (→ (List api:Draw))
      (map (lambda (mesh) (new api:Draw (mesh mesh) (bones (list unit-matrix)) (frames (list 0))))
           (Cons "city" (nearby-sectors (● r streets) (● r ground)))))
    ;; The city's fixtures, and each car's lamps where its mount puts them.
    (define (lamp-draws (s Shift) (cars (List Mat4x4f))) (→ (List api:PlacedLights))
      (Cons (new api:PlacedLights (lights "fixtures") (transform unit-matrix))
            (map-indexed (lambda (i m)
                           (new api:PlacedLights
                             (lights (string-append (if (= i 0) "taxi" "car")
                                                    (if (braking? s i) "-braking" "")))
                             (transform m)))
                         cars)))
    ;; The sun of the time of day, where it stands at this minute.
    (define (street-light (minute I64)) (→ api:Shining)
      (let ((d (daylight (sky-period minute))))
        (new api:Shining
          (light "sun")
          (direction (street-sun minute))
          (irradiance (● d color))
          (disc (● d disc)))))
    (define (draw! (r Renderer)
                   (gpu Gpu)
                   (before Shift)
                   (now Shift)
                   (t F64)
                   (yaw F64)
                   (pitch F64)
                   (elapsed I32))
      (→ Unit)
      ;; The last frame's work finishes before this one's is queued, so at
      ;; most one frame waits on the device, and the simulation of this frame
      ;; ran while the device drew the last.
      (refresh! r (● now game))
      (let* ((w (● now game))
             (canvas ((● gpu current-texture)))
             (width (● canvas width))
             (height (● canvas height))
             (settings (● now graphics))
             (time (+ (i64->f64 (● w tick)) t))
             (changed (not (= (● r time) time)))
             (focus (display-body (carrier (● before game)) (carrier w) t))
             (seated (aboard? (● w driver)))
             (h (if seated
                    (let ((y (● (list-ref (● before cars) 0) center y))
                          (next (● (list-ref (● now cars) 0) center y)))
                      (- (+ y (* t (- next y))) chassis-clearance))
                    (area-height (● r ground) (● focus position))))
             (camera (camera! r focus h seated yaw pitch elapsed
                              (/ (i32->f64 width) (i32->f64 (max 1 height))))))
        (when changed
          (set! (● r poses)
                (world-poses (● r ground) (● r actor) (● r marks)
                             before
                             now
                             t
                             (* (* 0.001 (i64->f64 tick-ms)) (max 0.0 (- time 1.0)))))
          (set! (● r time) time))
        (let ((frame (api:renderer-frame (Camera3D-scene-time-set camera (f64->f32 (* time 0.05)))
                                         width
                                         height
                                         (street-samples settings)
                                         (street-exposure (clock-minute w))
                                         (Photographic)
                                         (sky-name (sky-period (clock-minute w)))
                                         (append (street-draws r) (cast-draws (● r poses))))))
          (api:present-render! (● r forward-renderer)
                               (api:RendererFrame-lights-set
                                (api:RendererFrame-shining-set frame
                                                               (list
                                                                (street-light (clock-minute w))))
                                (lamp-draws now (● r poses cars)))
                               canvas))))))
