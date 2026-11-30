;; Game simulation on the CPU, in metres and seconds: bodies that slide
;; over terrain, roads and the traffic on them, vehicles, and the people who
;; walk to them and ride in them. Rigid bodies and their contacts are
;; (snail shell game rigid-body), and the chassis Rapier simulates
;; (snail shell game chassis).
(define-library (snail shell game)
  (export
   XZ
   xz
   distance
   heading-to
   forward
   offset
   Footprint
   footprint
   clear?
   Body
   body
   Body-velocity-set
   Body-heading-set
   between-bodies
   Sweep-Contact
   first-contact
   sweep-fraction
   travel
   walk
   clear-path?
   ray-box-distance
   trace-distance
   Terrain
   read-terrain
   ground-height
   ground-slope
   Solid-Column
   nearby-columns
   nearby-solids
   fold-solid-spans
   collect-footprint
   Atlas
   Area
   Sector
   Sign
   read-atlas
   open-area
   focus-area!
   focus-sector
   read-atlas-with-meshes
   area-height
   area-slope
   area-solids
   area-trace-distance
   svg-fragment-base64
   nearest-sign
   sector-id
   Roads
   read-roads
   node-at
   nearest-road
   exits
   street-name
   road-route
   route-length
   next-turn
   follow-edge
   edge-fraction
   edge-distance
   Driver-Controls
   neutral-driver
   adjust-driver!
   road-speed
   road-steering
   Car-Dimensions
   parked-footprint
   closing-on-car?
   signed-speed
   bicycle-step
   Bicycle-Contact
   bicycle-contact
   Walker
   walker
   step-walker
   running-weight
   pace
   Activity
   Standing
   Striding
   Bracing
   Riding
   Gait
   Gait-seat-set
   between-gaits
   resting
   animate
   Pose
   pose
   Humanoid
   humanoid-pose
   Pedestrian
   pedestrian
   Pedestrian-body-set
   advance-pedestrian
   Door
   Driver-Door
   Passenger-Door
   Rider
   Ground
   At-Door
   Entering
   Aboard
   Leaving
   seat-point
   door-point
   rider-body
   seat-weight
   crossing?
   aboard?
   stopped?
   door-clear?
   approach-door
   leave-seat
   advance-rider
   walk-around-car
   Motor
   Motor-metres-set
   drive-with-traffic
   seed-motor
   replacement-motor
   motor-body
   advance-motor
   sidewalk-walker
   Chase
   Chase-boom-set
   follow)
  (import
   (snail core base)
   (only (snail core table) Int-Table empty-int-table int-table-ref int-table-set)
   (snail shell math)
   (snail shell wire)
   (snail shell little-endian)
   (only (snail shell base64) base64-text)
   (snail shell zip)
   (snail shell graphics gltf)
   (only (snail shell game rigid-body) V3 v3 v- v+ scaled squared))
  (begin

    ;; ---- Planar kinematics ----

    ;; Planar kinematics, in metres and seconds. Bodies slide along solid,
    ;; axis-aligned footprints. Sweep the whole displacement to first contact so even
    ;; a fast vehicle cannot skip a thin wall between simulation ticks.

    (record XZ
      ((x F64)
       (z F64))
      (deriving Serialize Deserialize))

    (define (xz (x F64) (z F64)) (→ XZ) (new XZ (x x) (z z)))

    (define (distance (a XZ) (b XZ)) (→ F64)
      (let ((x (- (● a x) (● b x))) (z (- (● a z) (● b z))))
        (sqrt (+ (* x x) (* z z)))))

    ;; Heading zero faces north (-z), positive angles turn toward +x.
    (define (heading-to (a XZ) (b XZ)) (→ F64)
      (atan2 (- (● b x) (● a x)) (- (● a z) (● b z))))

    (define (forward (angle F64)) (→ XZ) (xz (sin angle) (negate (cos angle))))

    (define (offset (p XZ) (v XZ) (amount F64)) (→ XZ)
      (xz (+ (● p x) (* amount (● v x))) (+ (● p z) (* amount (● v z)))))

    (record Footprint
      ((west F64)
       (east F64)
       (north F64)
       (south F64)))

    (define (footprint (x F64) (z F64) (width F64) (depth F64)) (→ Footprint)
      (new Footprint (west (- x (* 0.5 width))) (east (+ x (* 0.5 width)))
           (north (- z (* 0.5 depth))) (south (+ z (* 0.5 depth)))))

    (define (overlaps? (at F64) (radius F64) (low F64) (high F64)) (→ Bool)
      (and (> (+ at radius) low) (< (- at radius) high)))

    (define (clear? (p XZ) (radius F64) (walls (List Footprint))) (→ Bool)
      (not (any? (lambda (w) (and (overlaps? (● p x) radius (● w west) (● w east))
                                  (overlaps? (● p z) radius (● w north) (● w south)))) walls)))

    ;; Time is a fraction of this displacement. A parallel path touches
    ;; a face freely and only intersects the open space between the faces.
    (define (interval (at F64) (delta F64) (low F64) (high F64)) (→ (Option (Pair F64 F64)))
      (if (< (abs delta) 0.000000001)
          (if (and (> at (+ low 0.000000001)) (< at (- high 0.000000001)))
              (Some (Pair -1e30 1e30)) (None))
          (let ((a (/ (- low at) delta)) (b (/ (- high at) delta)))
            (Some (Pair (min a b) (max a b))))))

    (record Sweep-Contact
      ((time F64)
       (block-x Bool)
       (block-z Bool)))

    (define free (→ Sweep-Contact) (new Sweep-Contact (time 1.0) (block-x #f) (block-z #f)))

    (define (contact (p XZ) (v XZ) (radius F64) (wall Footprint)) (→ Sweep-Contact)
      (let ((x (interval (● p x) (● v x) (- (● wall west) radius) (+ (● wall east) radius)))
            (z (interval (● p z) (● v z) (- (● wall north) radius) (+ (● wall south) radius))))
        (match (Pair x z)
          ((Pair (Some a) (Some b))
           (let ((entry (max (● a first) (● b first))) (exit (min (● a second) (● b second))))
             (if (and (>= entry -0.000000001) (< entry 1.0) (> exit (max 0.0 entry)))
                 (new Sweep-Contact (time (max 0.0 entry)) (block-x (>= (● a first) (● b first)))
                      (block-z (>= (● b first) (● a first)))) free)))
          (_ free))))

    (define (first-contact (p XZ) (delta XZ) (r F64) (walls (List Footprint))) (→ Sweep-Contact)
      (fold-left (lambda (nearest w)
                   (let ((hit (contact p delta r w)))
                     (if (< (● hit time) (● nearest time)) hit nearest)))
                 free walls))

    (define (sweep-fraction (p XZ) (delta XZ) (radius F64) (walls (List Footprint))) (→ F64)
      (● (first-contact p delta radius walls) time))

    (define (clear-path? (from XZ) (to XZ) (radius F64) (walls (List Footprint))) (→ Bool)
      (and (clear? from radius walls) (clear? to radius walls)
           (= (● (first-contact from
                                (xz (- (● to x) (● from x)) (- (● to z) (● from z)))
                                radius
                                walls)
                 time)
              1.0)))

    (record Body
      ((position XZ)
       (velocity XZ)
       (heading F64))
      (deriving Serialize Deserialize))

    (define (body (p XZ) (angle F64)) (→ Body)
      (new Body (position p) (velocity (xz 0.0 0.0)) (heading angle)))

    ;; Display between two completed simulation ticks; heading takes the short arc.
    (define (between-bodies (a Body) (b Body) (t F64)) (→ Body)
      (let* ((p (● a position)) (q (● b position)) (d (- (● b heading) (● a heading))))
        (new Body (position (xz (+ (● p x) (* t (- (● q x) (● p x))))
                                (+ (● p z) (* t (- (● q z) (● p z))))))
             (velocity (● b velocity))
             (heading (+ (● a heading) (* t (atan2 (sin d) (cos d))))))))

    (define (travel (p XZ) (v XZ) (angle F64) (radius F64) (walls (List Footprint)) (dt F64))
      (→ Body)
      ;; Losing the normal velocity at contact leaves only tangent motion.
      ;; With axis-aligned faces a second contact can stop the other axis.
      (let slide ((at p) (velocity v) (remaining dt) (contacts 0))
        (let* ((hit (first-contact at
                                   (xz (* remaining (● velocity x)) (* remaining (● velocity z)))
                                   radius
                                   walls))
               (t (● hit time)) (end (offset at velocity (* t remaining))))
          (if (= t 1.0) (new Body (position end) (velocity velocity) (heading angle))
              (let ((tangent (xz (if (● hit block-x) 0.0 (● velocity x))
                                 (if (● hit block-z) 0.0 (● velocity z)))))
                (if (= contacts 1) (new Body (position end) (velocity tangent) (heading angle))
                    (slide end tangent (* remaining (- 1.0 t)) (+ contacts 1))))))))

    (define (walk (b Body) (angle F64) (speed F64) (walls (List Footprint)) (dt F64)) (→ Body)
      (travel (● b position) (offset (xz 0.0 0.0) (forward angle) speed) angle 0.36 walls dt))

    ;; The part of the ray inside the x slab is [near, far]. Intersect it
    ;; with z, returning the first hit or the previous distance on a miss.
    (define (clip-ray-z (at F64) (v F64) (low F64) (high F64) (near F64) (far F64) (miss F64))
      (→ F64)
      (if (< (abs v) 0.0000001)
          (if (and (<= low at) (<= at high) (<= near far)) near miss)
          (let* ((a (/ (- low at) v)) (b (/ (- high at) v)) (enter (max near (min a b))))
            (if (<= enter (min far (max a b))) enter miss))))

    (define (ray-box-distance (p XZ) (direction XZ) (reach F64)
                              (west F64) (east F64) (north F64) (south F64))
      (→ F64)
      (let ((x (● p x)) (dx (● direction x)) (z (● p z)) (dz (● direction z)))
        (if (< (abs dx) 0.0000001)
            (if (and (<= west x) (<= x east)) (clip-ray-z z dz north south 0.0 reach reach) reach)
            (let ((a (/ (- west x) dx)) (b (/ (- east x) dx)))
              (clip-ray-z z dz north south (max 0.0 (min a b)) (min reach (max a b)) reach)))))

    (define (trace-distance (p XZ) (direction XZ) (reach F64) (walls (List Footprint))) (→ F64)
      (let scan ((walls walls) (nearest reach))
        (match walls
          ((Nil) nearest)
          ((Cons w rest) (scan rest (ray-box-distance p direction nearest
                                                      (● w west)
                                                      (● w east)
                                                      (● w north)
                                                      (● w south)))))))

    ;; ---- Terrain ----

    ;; A metre-space ground mesh. Each cell indexes its own triangles, so contact
    ;; uses the same plane the renderer draws, including the bevel on a kerb.

    (record Terrain
      ((data Bytes)
       (west I64)
       (north I64)
       (cols I64)
       (rows I64)
       (cell I64)
       (index I64)
       (steps I64)
       (span-size I64)
       (triangles I64)
       (lines I64)
       (spans I64)))

    (define (entry (b Bytes) (base I64) (i I64)) (→ I64) (u32 b (+ base (* 4 i))))

    ;; A final sentinel bounds the last row. Every ground cell must contain
    ;; at least one triangle. An obstacle scanline may be empty.
    (define (check-index (b Bytes) (at I64) (rows I64) (end I64) (nonempty Bool)) (→ Unit)
      (unless (and (= (entry b at 0) 0) (= (entry b at rows) end)) (panic "invalid terrain index"))
      (let loop ((i 0))
        (when (< i rows)
          (let ((delta (- (entry b at (+ i 1)) (entry b at i))))
            (when (< delta (if nonempty 1 0)) (panic "unordered terrain index")))
          (loop (+ i 1)))))

    (define (check-triangles (b Bytes) (base I64) (count I64) (limit I64)) (→ Unit)
      (let loop ((i 0))
        (when (< i count)
          (let* ((at (+ base (* 18 i))) (x (u16 b at)) (z (u16 b (+ at 2)))
                 (u (u16 b (+ at 6)))
                 (v (u16 b (+ at 8)))
                 (s (u16 b (+ at 12)))
                 (t (u16 b (+ at 14))))
            (unless (and (<= (max (max x u) s) limit) (<= (max (max z v) t) limit)
                         (not (= (* (- u x) (- t z)) (* (- v z) (- s x)))))
              (panic "invalid ground triangle")))
          (loop (+ i 1)))))

    (define (check-spans (g Terrain) (line I64)) (→ Unit)
      (let* ((b (● g data))
             (end (entry b (● g lines) (+ line 1)))
             (width (* (● g steps) (* (● g cols) (● g cell)))))
        (let loop ((i (entry b (● g lines) line)) (prior 0))
          (when (< i end)
            (let* ((at (+ (● g spans) (* (● g span-size) i))) (a (u16 b at)) (z (u16 b (+ at 2))))
              (unless (and (<= prior a) (< a z) (<= z width)) (panic "invalid obstacle span"))
              (loop (+ i 1) z))))))

    ;; GRD1: origin, grid dimensions, cell size and triangle count; offsets,
    ;; nine 16-bit centimetre coordinates per triangle, then scanline spans.
    (define (read-terrain (b Bytes)) (→ Terrain)
      (unless (and (>= (array-length b) 28) (or (= (u32 b 0) 826561095)
                                                (and (= (u32 b 0) 843338311)
                                                     (>= (array-length b) 32))))
        (panic "invalid terrain header"))
      (let* ((cols (u32 b 12)) (rows (u32 b 16)) (side (u32 b 20)) (n (u32 b 24))
             (v2 (= (u32 b 0) 843338311)) (index (if v2 32 28))
             (steps (if v2 (u32 b 28) 1)) (stride (if v2 6 4)))
        (unless (and (> steps 0) (<= steps 16) (> cols 0) (<= cols 65535) (> rows 0) (<= rows 65535)
                     (> side 0) (<= side 655) (<= (* steps (* cols side)) 65535))
          (panic "invalid terrain dimensions"))
        (let* ((cells (* cols rows))
               (depth (* steps (* rows side)))
               (tris (+ index (* 4 (+ 1 cells))))
               (lines (+ tris (* n 18))) (spans (+ lines (* 4 (+ 1 depth))))
               (remaining (- (array-length b) spans)))
          (unless (and (>= remaining 0) (= (modulo remaining stride) 0))
            (panic "truncated terrain"))
          (check-index b index cells n #t)
          (check-index b lines depth (quotient remaining stride) #f)
          (check-triangles b tris n (* side 100))
          (let ((g (new Terrain (data b) (west (i32-le b 4)) (north (i32-le b 8))
                        (cols cols)
                        (rows rows)
                        (cell side) (index index) (steps steps) (span-size stride)
                        (triangles tris)
                        (lines lines)
                        (spans spans))))
            (for-each (lambda (j) (check-spans g j)) (iota depth)) g))))

    ;; Barycentric coordinates in the horizontal plane. Return the least
    ;; weight alongside the height: it is nonnegative inside the triangle.
    (define (plane (b Bytes) (i I64) (x F64) (z F64)) (→ (Pair F64 F64))
      (let* ((ax (i64->f64 (u16 b i))) (az (i64->f64 (u16 b (+ i 2))))
             (bx (- (i64->f64 (u16 b (+ i 6))) ax)) (bz (- (i64->f64 (u16 b (+ i 8))) az))
             (cx (- (i64->f64 (u16 b (+ i 12))) ax)) (cz (- (i64->f64 (u16 b (+ i 14))) az))
             (det (- (* bx cz) (* bz cx)))
             (u (/ (- (* (- x ax) cz) (* (- z az) cx)) det))
             (v (/ (- (* bx (- z az)) (* bz (- x ax))) det)) (w (- (- 1.0 u) v)))
        (Pair (min w (min u v)) (* 0.01
                                   (+ (+ (* w (i64->f64 (i16 b (+ i 4))))
                                         (* u (i64->f64 (i16 b (+ i 10)))))
                                      (* v (i64->f64 (i16 b (+ i 16)))))))))

    (define (cell-height (g Terrain) (cell I64) (x F64) (z F64)) (→ F64)
      (let* ((b (● g data)) (last (entry b (● g index) (+ cell 1))))
        (let loop ((i (entry b (● g index) cell)) (nearest -1e30) (height 0.0))
          (if (= i last) height
              (let ((at (plane b (+ (● g triangles) (* i 18)) x z)))
                (cond ((>= (● at first) -0.0000001) (● at second))
                      ((> (● at first) nearest) (loop (+ i 1) (● at first) (● at second)))
                      (else (loop (+ i 1) nearest height))))))))

    (define (ground-height (g Terrain) (p XZ)) (→ F64)
      (let* ((s (i64->f64 (● g cell)))
             (x (max 0.0 (min (* s (i64->f64 (● g cols))) (- (● p x) (i64->f64 (● g west))))))
             (z (max 0.0 (min (* s (i64->f64 (● g rows))) (- (● p z) (i64->f64 (● g north))))))
             (i (min (- (● g cols) 1) (f64->i64 (/ x s))))
             (j (min (- (● g rows) 1) (f64->i64 (/ z s)))))
        (cell-height g (+ i (* j (● g cols))) (* 100.0 (- x (* (i64->f64 i) s)))
                     (* 100.0 (- z (* (i64->f64 j) s))))))

    (define (ground-slope (g Terrain) (p XZ) (axis XZ) (span F64)) (→ F64)
      (/ (- (ground-height g (offset p axis (* 0.5 span)))
            (ground-height g (offset p axis (* -0.5 span)))) span))

    ;; GRD2 adds the number of collision strips per metre and a signed top
    ;; height to each span. GRD1 obstacles extend vertically. Road surfaces
    ;; and sidewalks belong solely to the ground mesh and never block a sweep.
    (record Solid-Column
      ((base Footprint)
       (top F64)))
    (define (scan (g Terrain) (row I64) (low F64) (high F64) (acc A)
                  (visit (Fn A F64 F64 F64 F64 F64 → A))) (→ A) (∀ (A))
                  (let* ((b (● g data)) (end (entry b (● g lines) (+ row 1)))
                         (step (/ 1.0 (i64->f64 (● g steps)))) (west (i64->f64 (● g west)))
                         (z (+ (i64->f64 (● g north)) (* step (i64->f64 row)))))
                    (let loop ((i (entry b (● g lines) row)) (out acc))
                      (if (= i end) out
                          (let* ((at (+ (● g spans) (* i (● g span-size))))
                                 (x (+ west (* step (i64->f64 (u16 b at)))))
                                 (right (+ west (* step (i64->f64 (u16 b (+ at 2))))))
                                 (top (if (= (● g span-size) 6)
                                          (* 0.01 (i64->f64 (i16 b (+ at 4))))
                                          1e20)))
                            (cond ((> x high) out) ((< right low) (loop (+ i 1) out))
                                  (else (loop (+ i 1) (visit out x right z (+ z step) top)))))))))
    (define (fold-columns (g Terrain) (p XZ) (reach F64) (initial A)
                          (visit (Fn A F64 F64 F64 F64 F64 → A))) (→ A) (∀ (A))
                          (let* ((steps (i64->f64 (● g steps)))
                                 (z (- (● p z) (i64->f64 (● g north))))
                                 (last (min (* (● g steps) (* (● g rows) (● g cell)))
                                            (+ 1 (f64->i64 (floor (* steps (+ z reach))))))))
                            (let loop ((j (max 0 (f64->i64 (floor (* steps (- z reach))))))
                                       (out initial))
                              (if (>= j last) out
                                  (loop (+ j 1)
                                        (scan g
                                              j
                                              (- (● p x) reach)
                                              (+ (● p x) reach)
                                              out
                                              visit))))))
    (define (fold-solid-spans (g Terrain) (p XZ) (reach F64) (initial A)
                              (visit (Fn A F64 F64 F64 F64 → A))) (→ A) (∀ (A))
                              (fold-columns g
                                            p
                                            reach
                                            initial
                                            (lambda (out x r z end top) (visit out x r z end))))
    (define (nearby-columns (g Terrain) (p XZ) (reach F64)) (→ (List Solid-Column))
      (fold-columns g p reach (Nil) (lambda (out x r z end top)
                                      (Cons (new Solid-Column
                                              (base (new Footprint
                                                      (west x)
                                                      (east r)
                                                      (north z)
                                                      (south end)))
                                              (top top))
                                            out))))

    (define (collect-footprint (walls (List Footprint))
                               (west F64)
                               (east F64)
                               (north F64)
                               (south F64))
      (→ (List Footprint))
      (Cons (new Footprint (west west) (east east) (north north) (south south)) walls))

    (define (nearby-solids (g Terrain) (p XZ) (reach F64)) (→ (List Footprint))
      (fold-solid-spans g p reach (Nil) collect-footprint))

    ;; ---- The atlas ----

    ;; Decode the directory once. A moving area selects neighboring resident records.

    (record Band
      ((bytes Bytes)
       (lo I64)
       (hi I64)
       (start I64)
       (charts Bool)))
    (record Atlas
      ((west I64)
       (north I64)
       (cols I64)
       (rows I64)
       (side I64)
       (sectors (Array (Option Sector)))))
    (record Sign
      ((position XZ)
       (name String)))
    (record Sector
      ((id I64)
       (ground Terrain)
       (chart-base64 String)
       (signs (List Sign))))
    (record Area
      ((atlas Atlas)
       (center I64)
       (sectors (List Sector))))
    (define (band (data Bytes) (reference Bytes)) (→ Band)
      (unless (and (>= (array-length data) 32)
                   (or (= (u32 data 0) 826426963) (= (u32 data 0) 843204179))
                   (every? (lambda (i) (= (u32 data i) (u32 reference i))) (list 0 4 8 12 16 20)))
        (panic "inconsistent city band"))
      (let* ((lo (u32 data 24)) (hi (u32 data 28)) (n (* (- hi lo) (u32 data 12)))
             (start (+ 36 (* n 4))))
        (unless (and (< lo hi) (<= hi (u32 data 16)) (<= start (array-length data))
                     (= (u32 data 32) 0)
                     (= (+ start (u32 data (+ 32 (* 4 n)))) (array-length data)))
          (panic "invalid city directory"))
        (new Band (bytes data) (lo lo) (hi hi) (start start) (charts (= (u32 data 0) 843204179)))))
    (define (read-atlas (files (List Bytes))) (→ Atlas) (! IO Suspend)
      (read-atlas-with-meshes files (lambda (_sector _mesh _total) (unit))))
    (define (read-atlas-with-meshes (files (List Bytes))
                                    (visit (Fn Sector Bytes I64 → Unit ! IO Suspend)))
      (→ Atlas) (! IO Suspend)
      (let* ((first (list-ref files 0)) (bands (map (lambda (b) (band b first)) files)))
        (unless (and (> (u32 first 20) 0)
                     (= (fold-left (lambda (lo b)
                                     (unless (= lo (● b lo)) (panic "missing city band"))
                                     (● b hi))
                                   0
                                   bands)
                        (u32 first 16))) (panic "incomplete city"))
        (let* ((cols (u32 first 12)) (rows (u32 first 16)) (total (* cols rows))
               (sectors (make-array total (ann (None) (Option Sector)))))
          (for-each
           (lambda (b)
             (let loop ((id (* cols (● b lo))))
               (when (< id (* cols (● b hi)))
                 (match (read-sector b cols id)
                   ((Some pair) (let ((s (● pair first)))
                                  (array-set! sectors id (Some s)) (visit s (● pair second) total)))
                   (_ (unit)))
                 (loop (+ id 1))))) bands)
          (new Atlas (west (i32-le first 4)) (north (i32-le first 8)) (cols cols)
               (rows rows) (side (u32 first 20)) (sectors sectors)))))
    (define (axis (p F64) (origin I64) (side I64)) (→ I64)
      (f64->i64 (floor (/ (- p (i64->f64 origin)) (i64->f64 side)))))
    (define (sector-id (a Atlas) (p XZ)) (→ I64)
      (let ((i (axis (● p x) (● a west) (● a side))) (j (axis (● p z) (● a north) (● a side))))
        (if (and (>= i 0) (< i (● a cols)) (>= j 0) (< j (● a rows))) (+ i (* j (● a cols))) -1)))
    (define (signs (raw Bytes) (at I64) (n I64) (g Terrain)) (→ (List Sign))
      (if (= n 0) (Nil)
          (let* ((end (+ (+ at 6) (u16 raw (+ at 4))))
                 (name (match (utf8->string (subarray raw (+ at 6) end))
                         ((Ok s) s)
                         (_ (panic "invalid storefront name"))))
                 (p (xz (i64->f64 (+ (● g west) (i16 raw at)))
                        (i64->f64 (+ (● g north) (i16 raw (+ at 2)))))))
            (Cons (new Sign (position p) (name name)) (signs raw end (- n 1) g)))))
    ;; Independent base64 blocks concatenate exactly when each input ends on a
    ;; three-byte boundary. XML whitespace between elements supplies the padding.
    (define (svg-fragment-base64 (bytes Bytes)) (→ String)
      (let ((padding (modulo (- 0 (array-length bytes)) 3)))
        (base64-text
         (if (= padding 0) bytes (array-append bytes (make-array padding (i32->u8 32)))))))
    (define (chart-fragment (bytes Bytes)) (→ String)
      (match (utf8->string bytes)
        ((Ok _) (svg-fragment-base64 bytes)) (_ (panic "invalid street chart"))))
    (define (unpack (id I64) (raw Bytes) (charts Bool)) (→ (Pair Sector Bytes))
      (let* ((header (if charts 16 12)) (at (+ header (u32 raw 0))) (end (+ at (u32 raw 4)))
             (labels (if charts (+ end (u32 raw 12)) end))
             (g (read-terrain (subarray raw header at))))
        (Pair (new Sector (id id) (ground g)
                   (chart-base64 (chart-fragment (subarray raw end labels)))
                   (signs (signs raw labels (u32 raw 8) g))) (subarray raw at end))))
    (define (read-sector (b Band) (cols I64) (id I64)) (→ (Option (Pair Sector Bytes))) (! Suspend)
      (let* ((d (● b bytes)) (i (+ 32 (* 4 (- id (* (● b lo) cols)))))
             (p (+ (● b start) (u32 d i))) (q (+ (● b start) (u32 d (+ i 4)))))
        (cond ((= p q) (None))
              ((or (< (- q p) 5) (> q (array-length d)) (> (u32 d p) 16000000))
               (panic "invalid city sector"))
              (else (match (inflate (subarray d (+ p 4) q) 0 (u32 d p))
                      ((Ok raw) (Some (unpack id raw (● b charts))))
                      ((Err why) (panic why)))))))
    (define (neighbors (a Atlas) (id I64)) (→ (List I64))
      (let ((i (modulo id (● a cols))) (j (quotient id (● a cols))))
        (fold-right (lambda (d acc)
                      (let ((x (+ i (- (modulo d 3) 1))) (z (+ j (- (quotient d 3) 1))))
                        (if (and (>= x 0) (< x (● a cols)) (>= z 0) (< z (● a rows)))
                            (Cons (+ x (* z (● a cols))) acc) acc))) (Nil) (iota 9))))
    ;; Both sides of the sector edge are resident. Keep the same drawing
    ;; neighborhood while the car straddles the edge or doubles back.
    (define (inside-focus? (a Atlas) (id I64) (p XZ)) (→ Bool)
      (let* ((side (● a side)) (margin (* 0.125 (i64->f64 side)))
             (x (i64->f64 (+ (● a west) (* (modulo id (● a cols)) side))))
             (z (i64->f64 (+ (● a north) (* (quotient id (● a cols)) side)))))
        (and (>= (● p x) (- x margin)) (< (● p x) (+ (+ x (i64->f64 side)) margin))
             (>= (● p z) (- z margin)) (< (● p z) (+ (+ z (i64->f64 side)) margin)))))
    (define (focus-sector (a Area) (p XZ)) (→ I64)
      (let* ((atlas (● a atlas)) (id (sector-id atlas p)) (current (● a center)))
        (if (or (< id 0) (= id current) (and (>= current 0) (inside-focus? atlas current p)))
            current
            id)))
    (define (focus-area! (a Area) (p XZ)) (→ Unit)
      (let* ((atlas (● a atlas)) (id (focus-sector a p)))
        (when (not (= id (● a center)))
          (set! (● a sectors)
                (fold-right (lambda (k rest) (match (array-ref (● atlas sectors) k)
                                               ((Some s) (Cons s rest)) (_ rest)))
                            (Nil) (neighbors atlas id)))
          (set! (● a center) id))))
    (define (open-area (atlas Atlas) (p XZ)) (→ Area)
      (let ((a (new Area (atlas atlas) (center -1) (sectors (Nil)))))
        (focus-area! a p)
        a))
    (define (area-height (a Area) (p XZ)) (→ F64)
      (let ((id (sector-id (● a atlas) p)))
        (match (find (lambda (s) (= (● s id) id)) (● a sectors))
          ((Some s) (ground-height (● s ground) p)) (_ 0.0))))
    (define (area-slope (g Area) (p XZ) (axis XZ) (span F64)) (→ F64)
      (/ (- (area-height g (offset p axis (* 0.5 span)))
            (area-height g (offset p axis (* -0.5 span))))
         span))
    (define (near-sector? (ground Terrain) (side F64) (p XZ) (reach F64)) (→ Bool)
      (let ((x (- (● p x) (i64->f64 (● ground west)))) (z (- (● p z) (i64->f64 (● ground north)))))
        (and (>= x (- 0.0 reach)) (<= x (+ side reach))
             (>= z (- 0.0 reach)) (<= z (+ side reach)))))

    (define (fold-area-spans (a Area) (p XZ) (radius F64) (initial A)
                             (visit (Fn A F64 F64 F64 F64 → A)))
      (→ A) (∀ (A))
      (let ((side (i64->f64 (● a atlas side))))
        (fold-left (lambda (out s)
                     (let ((g (● s ground)))
                       (if (near-sector? g side p radius)
                           (fold-solid-spans g p radius out visit) out)))
                   initial (● a sectors))))

    (define (area-solids (a Area) (p XZ) (reach F64)) (→ (List Footprint))
      (fold-area-spans a p reach (Nil) collect-footprint))

    ;; The camera needs only the nearest distance. Read the resident spans
    ;; directly, retaining one scalar as the scan moves between sectors.
    (define (area-trace-distance (a Area) (p XZ) (direction XZ) (reach F64)) (→ F64)
      (let ((radius (* reach (max 1.0 (max (abs (● direction x)) (abs (● direction z)))))))
        (fold-area-spans a p radius reach
                         (lambda (nearest west east north south)
                           (ray-box-distance p direction nearest west east north south)))))

    (define (nearest-sign (a Area) (p XZ)) (→ String)
      (let ((near (fold-left (lambda (best s)
                               (fold-left (lambda (v sign) (let ((d (distance p (● sign position))))
                                                             (if (and (< d (● v first))
                                                                      (not
                                                                       (= (● sign name) "")))
                                                                 (Pair d (● sign name))
                                                                 v)))
                                          best (● s signs)))
                             (Pair 19.0 "")
                             (● a sectors))))
        (● near second)))

    ;; ---- Roads ----

    ;; Directed streets, indexed by junction. A* keeps the previous junction for
    ;; the winning route. Traffic follows the same outgoing edges as navigation.

    (record Roads
      ((points (Array XZ))
       (index (Array I64))
       (to (Array I64))
       (streets (Array I64))
       (names (Array String))))
    (define (labels (b Bytes) (base I64)) (→ (Array String))
      (let loop ((i base) (start base) (out (Nil)))
        (if (or (= i (array-length b)) (= (u8->i32 (array-ref b i)) 10))
            (let ((s (match (utf8->string (subarray b start i))
                       ((Ok s) s)
                       (_ (panic "invalid street name")))))
              (if (= i (array-length b))
                  (list->array (reverse (Cons s out)))
                  (loop (+ i 1) (+ i 1) (Cons s out))))
            (loop (+ i 1) start out))))
    (define (read-roads (b Bytes)) (→ Roads)
      (unless (and (>= (array-length b) 20) (= (u32 b 0) 827736398))
        (panic "invalid street network"))
      (let* ((n (u32 b 4)) (e (u32 b 8)) (idx (+ 16 (* 4 n))) (edges (+ idx (* 4 (+ 1 n))))
             (strings (+ edges (* 6 e))))
        (unless (and (> n 0) (= (+ strings (u32 b 12)) (array-length b)) (= (u32 b idx) 0)
                     (= (u32 b (- edges 4)) e)) (panic "truncated street network"))
        (let ((names (labels b strings)))
          (new Roads
            (points (array-generate n
                                    (lambda (i)
                                      (let ((p (+ 16 (* 4 i))))
                                        (xz (i64->f64 (i16 b p)) (i64->f64 (i16 b (+ p 2))))))))
            (index (array-generate (+ n 1)
                                   (lambda (i)
                                     (let ((v (u32 b (+ idx (* 4 i)))))
                                       (when (and (> i 0) (< v (u32 b (+ idx (* 4 (- i 1))))))
                                         (panic "unordered junctions"))
                                       v))))
            (to (array-generate e
                                (lambda (i)
                                  (let ((v (u32 b (+ edges (* 6 i)))))
                                    (when (>= v n) (panic "invalid junction"))
                                    v))))
            (streets (array-generate e
                                     (lambda (i)
                                       (let ((v (u16 b (+ (+ edges 4) (* 6 i)))))
                                         (when (>= v (array-length names)) (panic "invalid street"))
                                         v))))
            (names names)))))
    (define (node-at (r Roads) (n I64)) (→ XZ) (array-ref (● r points) n))
    (define (nearest-road (r Roads) (p XZ)) (→ I64)
      (let loop ((i 0) (best 0) (cost 1e30))
        (if (= i (array-length (● r points))) best
            (let* ((at (node-at r i))
                   (dx (- (● p x) (● at x)))
                   (dz (- (● p z) (● at z)))
                   (c (+ (* dx dx) (* dz dz))))
              (if (and (< c cost) (< (array-ref (● r index) i) (array-ref (● r index) (+ i 1))))
                  (loop (+ i 1) i c) (loop (+ i 1) best cost))))))
    (define (exits (r Roads) (n I64)) (→ (List I64))
      (let loop ((i (array-ref (● r index) (+ n 1))) (out (Nil)))
        (if (= i (array-ref (● r index) n)) out
            (loop (- i 1) (Cons (array-ref (● r to) (- i 1)) out)))))
    (define (street-name (r Roads) (a I64) (b I64)) (→ String)
      (let loop ((i (array-ref (● r index) a)))
        (cond ((= i (array-ref (● r index) (+ a 1))) "")
              ((= (array-ref (● r to) i) b) (array-ref (● r names) (array-ref (● r streets) i)))
              (else (loop (+ 1 i))))))
    ;; A pairing heap: adding a candidate links two roots. Removing the best
    ;; pairs its children once, then merges the pairs back from the right.
    (record Candidate
      ((key F64)
       (node I64)
       (children (List Candidate))))
    (define (merge (a Candidate) (b Candidate)) (→ Candidate)
      (if (<= (● a key) (● b key)) (Candidate-children-set a (Cons b (● a children)))
          (Candidate-children-set b (Cons a (● b children)))))
    (define (heap (items (List Candidate))) (→ (Option Candidate))
      (match items ((Nil) (None)) ((Cons a (Nil)) (Some a))
             ((Cons a (Cons b rest))
              (let ((pair (merge a b)))
                (match (heap rest) ((Some h) (Some (merge pair h))) (_ (Some pair)))))))
    ;; The predecessor, cost and settled flag travel together in the trie.
    ;; A query allocates visits only for junctions it discovers.
    (record Visit
      ((via I64)
       (cost F64)
       (settled Bool)))
    (record Route-Search
      ((visits (Int-Table Visit))
       (open (Option Candidate))))
    (define (visit-at (visits (Int-Table Visit)) (node I64)) (→ Visit)
      (match (int-table-ref visits node)
        ((Some v) v)
        ((None) (panic "missing visit for a queued road junction"))))
    (define (via (visits (Int-Table Visit)) (at I64) (out (List I64))) (→ (List I64))
      (let ((from (● (visit-at visits at) via)))
        (if (= from at) (Cons at out) (via visits from (Cons at out)))))
    (define (relax-road (r Roads) (end XZ) (from I64) (cost F64) (search Route-Search) (to I64))
      (→ Route-Search)
      (let* ((p (node-at r to)) (c (+ cost (distance (node-at r from) p)))
             (old (int-table-ref (● search visits) to)))
        (if (match old ((Some v) (>= c (● v cost))) ((None) #f)) search
            (let* ((v (new Visit (via from) (cost c)
                           (settled (match old ((Some prior) (● prior settled)) (_ #f)))))
                   (h (new Candidate (key (+ c (distance p end))) (node to) (children (Nil))))
                   (open (match (● search open) ((Some other) (merge other h)) (_ h))))
              (new Route-Search
                (visits (int-table-set (● search visits) to v))
                (open (Some open)))))))
    (define (road-route (r Roads) (from I64) (goal I64)) (→ (List I64))
      (let* ((end (node-at r goal)) (start (new Visit (via from) (cost 0.0) (settled #f)))
             (visits (int-table-set (empty-int-table) from start))
             (first (new Candidate (key 0.0) (node from) (children (Nil)))))
        (let loop ((search (new Route-Search (visits visits) (open (Some first)))))
          (match (● search open)
            ((None) (Nil))
            ((Some top)
             (let* ((now (● top node)) (visits (● search visits)) (v (visit-at visits now))
                    (rest (heap (● top children))))
               (cond ((= now goal) (via visits goal (Nil)))
                     ((● v settled) (loop (Route-Search-open-set search rest)))
                     (else
                      (let ((seen (int-table-set visits now (Visit-settled-set v #t))))
                        (loop (fold-left (lambda (s to) (relax-road r end now (● v cost) s to))
                                         (new Route-Search (visits seen) (open rest))
                                         (exits r now))))))))))))
    (define (edge-distance (r Roads) (a I64) (b I64))
      (→ F64)
      (distance (node-at r a) (node-at r b)))
    (define (edge-fraction (p XZ) (a XZ) (b XZ)) (→ F64)
      (let ((dx (- (● b x) (● a x))) (dz (- (● b z) (● a z))))
        (max 0.0
             (min 1.0
                  (/ (+ (* (- (● p x) (● a x)) dx) (* (- (● p z) (● a z)) dz))
                     (max 0.001 (+ (* dx dx) (* dz dz))))))))
    (define (follow-edge (r Roads) (a I64) (b I64) (travel F64) (right F64)) (→ Body)
      (let* ((p (node-at r a)) (q (node-at r b)) (h (heading-to p q)) (dir (forward h))
             (at (offset (offset p dir travel) (xz (- 0.0 (● dir z)) (● dir x)) right)))
        (body at h)))
    (define (route-length (r Roads) (path (List I64))) (→ F64)
      (let loop ((p path) (d 0.0))
        (match p ((Cons a (Cons b bs)) (loop (Cons b bs) (+ d (edge-distance r a b)))) (_ d))))
    (define (next-turn (r Roads) (path (List I64)) (position XZ)) (→ String)
      (match path ((Cons a (Cons b bs))
                   (let ((street (street-name r a b)))
                     (let loop ((last a)
                                (at b)
                                (rest bs)
                                (d (* (edge-distance r a b)
                                      (- 1.0
                                         (edge-fraction position (node-at r a) (node-at r b))))))
                       (match rest ((Cons next tail)
                                    (let ((name (street-name r at next)))
                                      (if (and (not (= street name)) (< d 240.0))
                                          (let ((angle
                                                 (- (heading-to (node-at r at) (node-at r next))
                                                    (heading-to (node-at r last) (node-at r at)))))
                                            (string-append (if (> (sin angle) 0.30)
                                                               "Right on "
                                                               (if (< (sin angle) -0.30)
                                                                   "Left on "
                                                                   "Continue on "))
                                                           name
                                                           " in "
                                                           (repr (f64->i64 d))
                                                           " m"))
                                          (if (> d 240.0)
                                              (string-append "Follow " street)
                                              (loop at
                                                    next
                                                    tail
                                                    (+ d (edge-distance r at next)))))))
                              (_ (string-append "Follow " street))))))
             (_ "Approach the marked curb")))

    ;; ---- Vehicles ----

    ;; Rear-axle kinematic bicycle update from Atsushi Sakai's PythonRobotics,
    ;; PathTracking/stanley_control/stanley_control.py, State.update (MIT).
    ;; Copyright (c) 2016 - now Atsushi Sakai and other contributors.
    ;; The MIT License (MIT)
    ;;
    ;; Copyright (c) 2016 - now Atsushi Sakai and other contributors:
    ;; https://github.com/AtsushiSakai/PythonRobotics/contributors
    ;;
    ;; Permission is hereby granted, free of charge, to any person obtaining a copy
    ;; of this software and associated documentation files (the "Software"), to deal
    ;; in the Software without restriction, including without limitation the rights
    ;; to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
    ;; copies of the Software, and to permit persons to whom the Software is
    ;; furnished to do so, subject to the following conditions:
    ;;
    ;; The above copyright notice and this permission notice shall be included in all
    ;; copies or substantial portions of the Software.
    ;;
    ;; THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
    ;; IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
    ;; FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
    ;; AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
    ;; LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
    ;; OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
    ;; SOFTWARE.
    ;; The game supplies pedals, dimensions, speed limits and street footprints.

    (record Car-Dimensions
      ((wheelbase F64)
       (width F64)
       (length F64)))

    ;; ---- Road handling ----

    ;; Wheel travel and accelerator pressure follow the driver's keys in time.
    ;; The input device owns these values, independently of the saved cab.
    (record Driver-Controls
      ((wheel F64)
       (pedal F64)))
    (define (neutral-driver) (→ Driver-Controls) (new Driver-Controls (wheel 0.0) (pedal 0.0)))
    (define (approach (value F64) (target F64) (step F64)) (→ F64)
      (+ value (max (- 0.0 step) (min step (- target value)))))
    (define (adjust-driver! (c Driver-Controls) (steer F64) (throttle F64) (dt F64)) (→ Unit)
      (set! (● c wheel) (approach (● c wheel) (* 0.59 steer) (* dt (if (= steer 0.0) 3.6 2.9))))
      (set! (● c pedal)
            (approach (● c pedal) throttle (* dt (cond ((< (* (● c pedal) throttle) 0.0) 24.0)
                                                       ((= throttle 0.0) 8.0) (else 4.5))))))
    (define (gravity-along (grade F64)) (→ F64) (/ (* -9.81 grade) (sqrt (+ 1.0 (* grade grade)))))
    (define (road-speed (v F64) (pedal F64) (brake Bool) (grade F64) (dt F64)) (→ F64)
      (let* ((slope (gravity-along grade)) (resistance (+ 0.16 (* 0.00034 (* v v))))
             (braking (or brake (< (* pedal v) -0.012)))
             (force (if (< pedal 0.0) 2.5 (min 4.4 (/ 56.0 (max 1.0 (abs v)))))))
        (cond (braking (approach (+ v (* slope dt))
                                 0.0
                                 (* dt (+ resistance (* 9.6 (if brake 1.0 (abs pedal)))))))
              ((and (= pedal 0.0) (< (abs v) 0.12)) 0.0)
              (else (max -5.5
                         (min 31.0
                              (approach (+ v (* dt (+ slope (* pedal force))))
                                        0.0
                                        (* dt resistance))))))))
    ;; Tyres have one acceleration budget. Braking leaves less lateral grip.
    (define (road-steering (size Car-Dimensions)
                           (wheel F64)
                           (speed F64)
                           (acceleration F64)
                           (grade F64))
      (→ F64)
      (let* ((accel (- acceleration (gravity-along grade)))
             (grip 8.2)
             (lateral (sqrt (max 0.0 (* (* grip grip) (- 1.0 (/ (* accel accel) (* 9.6 9.6)))))))
             (limit (atan2 (* lateral (● size wheelbase)) (max 0.01 (* speed speed)))))
        (max (- 0.0 limit) (min limit wheel))))

    (define (signed-speed (b Body)) (→ F64)
      (let ((axis (forward (● b heading))) (v (● b velocity)))
        (+ (* (● v x) (● axis x)) (* (● v z) (● axis z)))))

    (define (extent (size Car-Dimensions) (yaw F64)) (→ XZ)
      (let ((c (* 0.5 (abs (cos yaw)))) (s (* 0.5 (abs (sin yaw)))))
        (xz (+ (* (● size width) c) (* (● size length) s))
            (+ (* (● size length) c) (* (● size width) s)))))

    (define (parked-footprint (b Body) (size Car-Dimensions)) (→ Footprint)
      (let ((e (extent size (● b heading))) (p (● b position)))
        (footprint (● p x) (● p z) (* 2.0 (● e x)) (* 2.0 (● e z)))))

    ;; Model two moving cars as capsules. Their rounded ends leave room to
    ;; turn past each other. Once in contact they can still move apart.
    (define (point-chassis (p XZ) (b Body) (half F64)) (→ F64)
      (let* ((at (● b position)) (dir (forward (● b heading)))
             (along (+ (* (- (● p x) (● at x)) (● dir x)) (* (- (● p z) (● at z)) (● dir z)))))
        (distance p (offset at dir (max (- 0.0 half) (min half along))))))
    (define (ends-gap (a Body) (b Body) (half F64)) (→ F64)
      (let ((p (● a position)) (axis (forward (● a heading))))
        (min (point-chassis (offset p axis half) b half)
             (point-chassis (offset p axis (- 0.0 half)) b half))))
    (define (chassis-gap (a Body) (b Body) (half F64)) (→ F64)
      (min (ends-gap a b half) (ends-gap b a half)))
    (define (closing-on-car? (before Body) (next Body) (other Body) (size Car-Dimensions)) (→ Bool)
      (and (< (distance (● next position) (● other position)) (+ 1.0 (● size length)))
           (let* ((half (* 0.5 (- (● size length) (● size width))))
                  (gap (chassis-gap next other half)))
             (and (< gap (● size width)) (< gap (chassis-gap before other half))))))

    ;; Compute the rear axle's Euler step in the old heading, then recover
    ;; the chassis center from the new heading. Speed is signed in reverse.
    (define (bicycle-step (b Body) (size Car-Dimensions) (steering F64) (next-speed F64)
                          (walls (List Footprint)) (dt F64)) (→ Body)
                          (let* ((speed (signed-speed b)) (yaw (● b heading)) (axis (forward yaw))
                                 (l (● size wheelbase))
                                 (next (+ yaw (* dt (* (/ speed l) (tan steering)))))
                                 (rear (offset (● b position) axis (* -0.5 l)))
                                 (goal (offset (offset rear axis (* dt speed))
                                               (forward next)
                                               (* 0.5 l))))
                            (if (or (<= dt 0.0) (= speed 0.0))
                                (new Body (position (● b position)) (heading yaw)
                                     (velocity (offset (xz 0.0 0.0) axis next-speed)))
                                (drive-to b size goal next next-speed walls))))

    ;; ---- Bicycle wheel contact ----

    (record Bicycle-Contact
      ((bike Body)
       (lost XZ)))
    (define (wheel-hit (b Body) (goal Body) (axle F64) (radius F64) (walls (List Footprint)))
      (→ Sweep-Contact)
      (let ((a (offset (● b position) (forward (● b heading)) axle))
            (z (offset (● goal position) (forward (● goal heading)) axle)))
        (first-contact a (xz (- (● z x) (● a x)) (- (● z z) (● a z))) radius walls)))
    (define (bicycle-contact (b Body) (size Car-Dimensions) (steer F64) (speed F64)
                             (walls (List Footprint)) (dt F64)) (→ Bicycle-Contact)
                             (let* ((goal (bicycle-step b size steer speed (Nil) dt))
                                    (v (● goal velocity))
                                    (half (* 0.5 (● size wheelbase)))
                                    (radius (* 0.5 (● size width)))
                                    (f (wheel-hit b goal half radius walls))
                                    (r (wheel-hit b goal (negate half) radius walls))
                                    (t (min (● f time) (● r time))))
                               (if (= t 1.0) (new Bicycle-Contact (bike goal) (lost (xz 0.0 0.0)))
                                   (let* ((at (between-bodies b goal (max 0.0 (- t 0.00001))))
                                          (blocked-x (or (and (= t (● f time)) (● f block-x))
                                                         (and (= t (● r time)) (● r block-x))))
                                          (blocked-z (or (and (= t (● f time)) (● f block-z))
                                                         (and (= t (● r time)) (● r block-z))))
                                          (slide (xz (if blocked-x 0.0 (● v x))
                                                     (if blocked-z 0.0 (● v z))))
                                          (end (offset (● at position) slide (* dt (- 1.0 t))))
                                          (axis
                                           (offset (xz 0.0 0.0) slide (if (< speed 0.0) -1.0 1.0)))
                                          (align (- (heading-to (xz 0.0 0.0) axis) (● at heading)))
                                          (yaw (if (> (distance slide (xz 0.0 0.0)) 0.6)
                                                   (+ (● at heading)
                                                      (max -0.24
                                                           (min 0.24
                                                                (atan2 (sin align) (cos align)))))
                                                   (● at heading)))
                                          (candidate
                                           (new Body (position end) (heading yaw) (velocity slide)))
                                          (second
                                           (min (● (wheel-hit at candidate half radius walls) time)
                                                (●
                                                 (wheel-hit at candidate (negate half) radius walls)
                                                 time)))
                                          (bike (if (< second 1.0)
                                                    (body (offset (● at position)
                                                                  slide
                                                                  (* (* dt (- 1.0 t)) second))
                                                          (● at heading))
                                                    candidate)))
                                     (new Bicycle-Contact
                                       (bike bike)
                                       (lost (xz (- (● v x) (● bike velocity x))
                                                 (- (● v z) (● bike velocity z)))))))))

    ;; Expand the street by the chassis before sweeping its center. A car
    ;; that hits a solid stops just before contact and can immediately reverse.
    (define (drive-to (b Body) (size Car-Dimensions) (goal XZ) (yaw F64) (speed F64)
                      (walls (List Footprint))) (→ Body)
                      (let* ((p (● b position)) (e (extent size yaw))
                             (padded (map (lambda (w) (new Footprint (west (- (● w west) (● e x)))
                                                           (east (+ (● w east) (● e x)))
                                                           (north (- (● w north) (● e z)))
                                                           (south (+ (● w south) (● e z))))) walls))
                             (delta (xz (- (● goal x) (● p x)) (- (● goal z) (● p z))))
                             (t (sweep-fraction p delta 0.0 padded)))
                        (cond
                         ((< t 1.0) (body (offset p delta (max 0.0 (- t 0.00001))) (● b heading)))
                         ((not (clear? goal 0.0 padded)) (body p (● b heading)))
                         (else
                          (new Body
                            (position goal)
                            (heading yaw)
                            (velocity (offset (xz 0.0 0.0) (forward yaw) speed)))))))

    ;; ---- Walking ----

    ;; Grounded third-person movement. The body stores actual world velocity and
    ;; heading. A blocked stride advances by only the distance that was swept.

    (record Walker
      ((body Body)
       (phase F64)) (deriving Serialize Deserialize))
    (define (walker (p XZ) (yaw F64)) (→ Walker)
      (new Walker (body (body p yaw)) (phase 0.0)))
    (define (pace (b Body)) (→ F64) (distance (● b velocity) (xz 0.0 0.0)))
    (define (running-weight (speed F64)) (→ F64) (max 0.0 (min 1.0 (/ (- speed 1.85) 1.75))))
    (define (approach-velocity (current XZ) (goal XZ) (amount F64)) (→ XZ)
      (let ((span (distance current goal)))
        (if (<= span amount) goal
            (offset current
                    (xz (- (● goal x) (● current x)) (- (● goal z) (● current z)))
                    (/ amount span)))))
    (define (face-travel (b Body) (yaw F64) (dt F64)) (→ Body)
      (if (< (pace b) 0.06) (Body-heading-set b yaw)
          (let* ((target (heading-to (xz 0.0 0.0) (● b velocity)))
                 (d (- target yaw))
                 (limit (* 9.5 dt)))
            (Body-heading-set b (+ yaw (max (negate limit) (min limit (atan2 (sin d) (cos d)))))))))
    (define (step-walker (ground Terrain) (old Walker) (side F64) (ahead F64) (run Bool)
                         (bearing F64) (walls (List Footprint)) (dt F64)) (→ Walker)
                         (let* ((b (● old body)) (p (● b position)) (zero (xz 0.0 0.0))
                                (stick (offset (offset zero (forward bearing) ahead)
                                               (forward (+ bearing (* 0.5 pi)))
                                               side))
                                (input (distance zero stick))
                                (axis (offset zero stick (/ 1.0 (max 1.0 input))))
                                (grade (if (< input 0.01) 0.0 (ground-slope ground p axis 0.55)))
                                (speed (/ (if run 4.35 1.72) (+ 1.0 (* 0.62 (max 0.0 grade)))))
                                (v (approach-velocity (● b velocity)
                                                      (offset zero axis speed)
                                                      (* dt (if (< input 0.01) 15.5 10.5))))
                                (next (face-travel (travel p v (● b heading) 0.25 walls dt)
                                                   (● b heading)
                                                   dt))
                                (stride (+ 1.32 (* 0.92 (running-weight (pace next))))))
                           (new Walker
                             (body next)
                             (phase
                              (+ (● old phase) (/ (distance p (● next position)) stride))))))

    ;; ---- Gait and pose ----

    ;; A gait is measured in distance travelled. Turning in place and pressing
    ;; forward into a wall leave the feet planted. Aim and sitting ease in
    ;; independently of stride so an actor can raise an arm while walking.

    (enum Activity (Standing) (Striding) (Bracing) (Riding))
    (record Gait
      ((phase F64)
       (stride F64)
       (arm F64)
       (seat F64))
      (deriving Serialize Deserialize))

    (define resting (→ Gait) (new Gait (phase 0.0) (stride 0.0) (arm 0.0) (seat 0.0)))

    (define (between-gaits (a Gait) (b Gait) (t F64)) (→ Gait)
      (let ((mix (lambda ((x F64) (y F64)) (→ F64) (+ x (* t (- y x))))))
        (new Gait (phase (mix (● a phase) (● b phase))) (stride (mix (● a stride) (● b stride)))
             (arm (mix (● a arm) (● b arm))) (seat (mix (● a seat) (● b seat))))))

    (define (animate (g Gait) (activity Activity) (metres F64) (dt F64)) (→ Gait)
      (let ((seated (match activity ((Riding) #t) (_ #f)))
            (moving (and (> metres 0.001) (match activity ((Striding) #t) ((Bracing) #t) (_ #f)))))
        (new Gait (phase (if moving (+ (● g phase) (* metres 4.2)) (● g phase)))
             (stride (approach (● g stride) (if moving 1.0 0.0) (* dt 8.0)))
             (arm (approach (● g arm) (match activity ((Bracing) 1.0) (_ 0.0)) (* dt 11.0)))
             (seat (approach (● g seat) (if seated 1.0 0.0) (* dt 7.0))))))

    ;; Clip names and the spine branch come from the asset's author. The gait
    ;; controls their weights; its stride phase advances in metres, not time.
    (record Humanoid
      ((rig Rig)
       (idle Clip)
       (walk Clip)
       (brace Clip)
       (drive Clip)
       (upper-body (List I64))))
    (define (sample-loop (rig Rig) (clip Clip) (seconds F64)) (→ (Array Transform))
      (sample-pose rig clip (clip-time clip seconds #t)))
    (define (locomotion (h Humanoid) (g Gait) (clock F64)) (→ (Array Transform))
      (let* ((rig (● h rig)) (weight (f64->f32 (● g stride))) (walk (● h walk))
             (phase (* (/ (● g phase) (* 2.0 pi)) (● walk duration))))
        (cond ((<= weight 0.0) (sample-loop rig (● h idle) clock))
              ((>= weight 1.0) (sample-loop rig walk phase))
              (else (blend-poses (sample-loop rig (● h idle) clock)
                                 (sample-loop rig walk phase)
                                 weight)))))
    (define (humanoid-pose (h Humanoid) (g Gait) (clock F64) (action-time F64))
      (→ (Array Transform))
      (let ((rig (● h rig)) (seat (f64->f32 (● g seat))) (arm (f64->f32 (● g arm))))
        (if (>= seat 1.0) (sample-loop rig (● h drive) clock)
            (let* ((feet (locomotion h g clock))
                   (armed (if (<= arm 0.0) feet
                              (blend-branch feet
                                            (sample-pose rig (● h brace) action-time)
                                            arm
                                            (● h upper-body)))))
              (if (<= seat 0.0)
                  armed
                  (blend-poses armed (sample-loop rig (● h drive) clock) seat))))))

    ;; Offsets in metres in the rig's own space. The feet move in
    ;; opposition, the trailing arm balances the leading leg.
    (record Pose
      ((step F64)
       (left-lift F64)
       (right-lift F64)
       (bob F64)
       (reach F64)
       (seat F64)))

    (define (pose (g Gait)) (→ Pose)
      (let ((s (* (sin (● g phase)) (● g stride)))
            (c (* (cos (● g phase)) (● g stride))))
        (new Pose (step (* s 0.29)) (left-lift (* 0.17 (max 0.0 c)))
             (right-lift (* 0.17 (max 0.0 (negate c)))) (bob (* 0.06 (abs c)))
             (reach (● g arm)) (seat (● g seat)))))

    ;; ---- Pedestrians ----

    ;; A pedestrian walks between two points. A nearby disturbance preempts
    ;; that route for a short run, then the pedestrian resumes the same leg.

    (enum Intent
      (Patrol)
      (Flee ((seconds F64) (heading F64)))
      (deriving Serialize Deserialize))
    (record Pedestrian
      ((body Body)
       (next XZ)
       (after XZ)
       (intent Intent)
       (gait Gait))
      (deriving Serialize Deserialize))

    (define (pedestrian (home XZ) (away XZ)) (→ Pedestrian)
      (new Pedestrian (body (body home (heading-to home away))) (next away) (after home)
           (intent (Patrol)) (gait resting)))

    (define (intent (current Intent) (at XZ) (noise (Option XZ)) (dt F64)) (→ Intent)
      (match noise
        ((Some p) (Flee 1.6 (heading-to p at)))
        (_ (match current
             ((Flee t angle) (if (> t dt) (Flee (- t dt) angle) (Patrol)))
             (_ (Patrol))))))

    (define (advance-pedestrian (r Pedestrian)
                                (noise (Option XZ))
                                (walls (List Footprint))
                                (dt F64))
      (→ Pedestrian)
      (let* ((b (● r body)) (at (● b position)) (goal (● r next))
             (plan (intent (● r intent) at noise dt))
             (moved (match plan ((Flee _ angle) (walk b angle 3.7 walls dt))
                           ((Patrol) (walk b (heading-to at goal) 1.15 walls dt))))
             (arrived (< (distance (● moved position) goal) 0.35)))
        (new Pedestrian (body moved) (intent plan)
             (gait (animate (● r gait) (Striding) (distance at (● moved position)) dt))
             (next (if arrived (● r after) goal)) (after (if arrived goal (● r after))))))

    ;; ---- Boarding ----

    ;; Door and seat anchors follow the vehicle's heading. Approaching actors
    ;; can wait while the vehicle repositions. Crossing the sill holds the car
    ;; still; the same saved progress locates the actor for physics and drawing.

    (enum Door (Driver-Door) (Passenger-Door))
    (enum Rider
      (Ground ((body Body)))
      (At-Door ((body Body)))
      (Entering ((tick I64) (heading F64)))
      (Aboard)
      (Leaving ((tick I64)))
      (deriving Serialize Deserialize))
    (define crossing-ticks (→ I64) 12)
    (define (aboard? (r Rider)) (→ Bool) (match r ((Aboard) #t) (_ #f)))
    (define (crossing? (r Rider)) (→ Bool) (match r ((Entering _ _) #t) ((Leaving _) #t) (_ #f)))
    (define (stopped? (b Body)) (→ Bool) (< (abs (signed-speed b)) 0.25))
    (define (side (b Body) (door Door)) (→ XZ)
      (let ((k (match door ((Driver-Door) -1.0) ((Passenger-Door) 1.0))))
        (xz (* k (cos (● b heading))) (* k (sin (● b heading))))))
    (define (seat-point (b Body) (size Car-Dimensions) (door Door)) (→ XZ)
      (offset (● b position) (side b door) (* 0.21 (● size width))))
    ;; The foot collider uses the parked car's axis-aligned footprint. Walk
    ;; far enough along the door's own lateral axis to clear that footprint.
    (define (door-point (b Body) (size Car-Dimensions) (door Door)) (→ XZ)
      (let* ((p (● b position)) (v (side b door)) (box (parked-footprint b size))
             (dx (/ (+ 0.44 (- (● box east) (● p x))) (max 0.00001 (abs (● v x)))))
             (dz (/ (+ 0.44 (- (● box south) (● p z))) (max 0.00001 (abs (● v z))))))
        (offset p v (min dx dz))))
    (define (door-clear? (car Body) (size Car-Dimensions) (door Door) (walls (List Footprint)))
      (→ Bool)
      (clear-path? (seat-point car size door) (door-point car size door) 0.36 walls))

    (define (seat-weight (r Rider)) (→ F64)
      (let* ((tick (match r ((Aboard) crossing-ticks) ((Entering n _) n)
                          ((Leaving n) (- crossing-ticks n)) (_ 0)))
             (t (/ (i64->f64 tick) (i64->f64 crossing-ticks))))
        (* t (* t (- 3.0 (* 2.0 t))))))
    (define (rider-body (r Rider) (car Body) (size Car-Dimensions) (door Door)) (→ Body)
      (match r
        ((Ground b) b) ((At-Door b) b)
        ((Aboard)
         (new Body
           (position (seat-point car size door))
           (heading (● car heading))
           (velocity (● car velocity))))
        (_ (let* ((t (seat-weight r)) (a (door-point car size door)) (b (seat-point car size door))
                  (h (match r ((Entering _ h) h) (_ (● car heading)))) (d (- (● car heading) h)))
             (body (xz (+ (● a x) (* t (- (● b x) (● a x)))) (+ (● a z) (* t (- (● b z) (● a z)))))
                   (+ h (* t (atan2 (sin d) (cos d)))))))))

    ;; ---- Walking around a parked vehicle ----

    ;; A path around a rectangle can turn at its four expanded corners.
    ;; Each candidate leg must also clear the street. Visiting a corner once
    ;; bounds the search and lets an actor choose either end of the sedan.
    (record Route
      ((next XZ)
       (length F64)))
    (define (corners (box Footprint)) (→ (List XZ))
      (let ((w (- (● box west) 0.44)) (e (+ (● box east) 0.44))
            (n (- (● box north) 0.44)) (s (+ (● box south) 0.44)))
        (list (xz w n) (xz e n) (xz e s) (xz w s))))
    (define (route (p XZ) (goal XZ) (via (List XZ)) (walls (List Footprint))) (→ (Option Route))
      (if (clear-path? p goal 0.36 walls)
          (Some (new Route (next goal) (length (distance p goal))))
          (fold-left (lambda (best corner)
                       (let ((leg (distance p corner)))
                         (if (or (< leg 0.001) (not (clear-path? p corner 0.36 walls))) best
                             (match (route corner
                                           goal
                                           (filter (lambda (v) (> (distance v corner) 0.001)) via)
                                           walls)
                               ((None) best)
                               ((Some tail)
                                (let ((n (+ leg (● tail length))))
                                  (if (match best ((Some old) (< (● old length) n)) (_ #f))
                                      best (Some (new Route (next corner) (length n))))))))))
                     (None) via)))
    (define (walk-around-car (b Body) (goal XZ) (car Body) (size Car-Dimensions)
                             (walls (List Footprint)) (dt F64)) (→ Body)
                             (let* ((box (parked-footprint car size))
                                    (solids (Cons box walls))
                                    (p (● b position)))
                               (match (route p goal (corners box) solids)
                                 ((Some path) (let* ((at (● path next)) (d (distance p at)))
                                                (if (< d 0.001) (body p (● b heading))
                                                    (walk b
                                                          (heading-to p at)
                                                          (min 2.5 (/ d dt))
                                                          solids
                                                          dt))))
                                 ((None) (body p (● b heading))))))

    ;; ---- The seat interaction ----

    (define (approach-door (r Rider) (car Body) (reach F64)) (→ Rider)
      (match r
        ((Ground b) (if (and (stopped? car) (<= (distance (● b position) (● car position)) reach))
                        (At-Door b) r)) (_ r)))
    (define (leave-seat (r Rider)
                        (car Body)
                        (size Car-Dimensions)
                        (door Door)
                        (walls (List Footprint)))
      (→ Rider)
      (if (and (aboard? r) (stopped? car) (door-clear? car size door walls)) (Leaving 0) r))
    (define (advance-rider (r Rider) (car Body) (size Car-Dimensions) (door Door)
                           (walls (List Footprint)) (dt F64)) (→ Rider)
                           (match r
                             ((At-Door b)
                              (cond
                               ((not (stopped? car)) (Ground (body (● b position) (● b heading))))
                               ((not (door-clear? car size door walls)) r)
                               (else (let* ((at (door-point car size door))
                                            (walked (walk-around-car b at car size walls dt)))
                                       (if (< (distance (● walked position) at) 0.001)
                                           (Entering 0 (● walked heading))
                                           (At-Door walked))))))
                             ((Entering n h)
                              (if (>= (+ n 1) crossing-ticks) (Aboard) (Entering (+ n 1) h)))
                             ((Leaving n)
                              (if (>= (+ n 1) crossing-ticks)
                                  (Ground (body (door-point car size door) (● car heading)))
                                  (Leaving (+ n 1))))
                             (_ r)))

    ;; ---- Traffic ----

    ;; Vehicles advance along directed road edges. Drivers yield to the car or
    ;; pedestrian ahead of them; sidewalk walkers use the existing gait machine.

    (record Motor
      ((from I64)
       (to I64)
       (metres F64)
       (speed F64)
       (seed I64)) (deriving Serialize Deserialize))
    (define (random-step (s I64)) (→ I64) (modulo (+ (* 48271 s) 1) 2147483647))
    (define (next-road (r Roads) (last I64) (n I64) (seed I64)) (→ I64)
      (let* ((out (exits r n)) (forward (filter (lambda (v) (not (= v last))) out))
             (ways (if (null? forward) out forward)))
        (cond ((null? ways) n)
              ((or (< last 0) (= (modulo seed 5) 0)) (list-ref ways (modulo seed (length ways))))
              (else (let ((incoming (heading-to (node-at r last) (node-at r n))))
                      (fold-left (lambda (best v)
                                   (if
                                    (> (cos (- (heading-to (node-at r n) (node-at r v)) incoming))
                                       (cos
                                        (- (heading-to (node-at r n) (node-at r best)) incoming)))
                                    v
                                    best))
                                 (list-ref ways 0) ways))))))
    (define (local-node (r Roads) (p XZ) (i I64)) (→ I64)
      (let ((a (* 2.39996 (i64->f64 (+ i 1)))) (reach (+ 24.0 (* 13.0 (i64->f64 (modulo i 7))))))
        (nearest-road r (offset p (forward a) reach))))
    (define (seed-motor (r Roads) (p XZ) (i I64)) (→ Motor)
      (let* ((from (local-node r p i))
             (seed (random-step (+ i 37)))
             (to (next-road r -1 from seed)))
        (new Motor
          (from from)
          (to to)
          (metres (* 0.43 (edge-distance r from to)))
          (speed 2.4)
          (seed seed))))
    ;; Recycle at most one car outside the driver's view of the road ahead.
    ;; Check the snapped lane position; a long edge can cross the original target.
    (define (replacement-motor (g Area) (r Roads) (driver Body) (occupied (List XZ)) (seed I64))
      (→ (Option Motor))
      (let* ((p (● driver position)) (v (● driver velocity)) (speed (distance v (xz 0.0 0.0)))
             (heading (if (> speed 1.0) (heading-to (xz 0.0 0.0) v) (● driver heading)))
             (dir (forward heading))
             (angle (+ heading (* 0.12 (- (i64->f64 (modulo seed 15)) 7.0))))
             (target (offset p (forward angle) (negate (+ 105.0 (i64->f64 (modulo seed 48))))))
             (from (nearest-road r target)) (to (next-road r -1 from (random-step seed)))
             (m (new Motor
                  (from from)
                  (to to)
                  (metres (* 0.43 (edge-distance r from to)))
                  (speed 2.4)
                  (seed (random-step seed))))
             (q (● (motor-body r m) position)) (d (distance p q))
             (ahead (+ (* (● dir x) (- (● q x) (● p x))) (* (● dir z) (- (● q z) (● p z)))))
             (id (sector-id (● g atlas) q)))
        (if (and (not (= from to)) (< ahead -12.0) (>= d (max 70.0 (* 3.0 speed))) (< d 180.0)
                 (any? (lambda (s) (= id (● s id))) (● g sectors))
                 (clear? q 2.3 (area-solids g q 4.0))
                 (every? (lambda (other) (> (distance q other) 9.0)) occupied))
            (Some m) (None))))
    (define (motor-body (r Roads) (m Motor)) (→ Body)
      (follow-edge r (● m from) (● m to) (● m metres) 1.7))
    (define (in-lane? (b Body) (p XZ)) (→ Bool)
      (let* ((dir (forward (● b heading)))
             (x (- (● p x) (● b position x)))
             (z (- (● p z) (● b position z)))
             (ahead (+ (* x (● dir x)) (* z (● dir z)))))
        (and (> ahead 0.05) (< ahead 6.5) (< (abs (- (* x (● dir z)) (* z (● dir x)))) 1.5))))
    (define (advance-motor (r Roads) (m Motor) (obstacles (List XZ)) (dt F64)) (→ Motor)
      (let* ((b (motor-body r m)) (yield (any? (lambda (p) (in-lane? b p)) obstacles))
             (v (if yield
                    (max 0.0 (- (● m speed) (* 8.5 dt)))
                    (min (+ 5.0 (i64->f64 (modulo (● m seed) 4))) (+ (● m speed) (* 1.9 dt)))))
             (d (+ (● m metres) (* dt v))) (length (edge-distance r (● m from) (● m to))))
        (if (< d length) (Motor-speed-set (Motor-metres-set m d) v)
            (let* ((seed (random-step (● m seed))) (n (next-road r (● m from) (● m to) seed)))
              (new Motor
                (from (● m to))
                (to n)
                (metres (min (- d length) (edge-distance r (● m to) n)))
                (speed v)
                (seed seed))))))
    ;; Crossing vehicles have a stable right of way by list order. Every
    ;; driver yields to traffic ahead in its lane and respects all car bodies.
    (define (drive-with-traffic (roads Roads) (m Motor) (cab Body) (feet (List XZ))
                                (bodies (List Body)) (i I64) (size Car-Dimensions) (dt F64))
      (→ Motor)
      (let* ((b (list-ref bodies i)) (others (append (take bodies i) (list-drop bodies (+ i 1)))))
        (let* ((ahead (filter (lambda (o) (> (cos (- (● b heading) (● o heading))) 0.80))
                              (list-drop bodies (+ i 1))))
               (leaders (append (take bodies i) ahead))
               (next (advance-motor roads
                                    m
                                    (Cons (● cab position)
                                          (append feet
                                                  (map (lambda (o) (● o position)) leaders)))
                                    dt))
               (target (motor-body roads next)))
          (if (any? (lambda (o) (closing-on-car? b target o size)) (Cons cab others))
              (Motor-speed-set m 0.0) next))))
    (define (sidewalk-leg (g Area) (r Roads) (from I64) (to I64)) (→ (Option Pedestrian))
      (let* ((distance-on-road (edge-distance r from to)) (start (* 0.20 distance-on-road))
             (end (min (* 0.85 distance-on-road) (+ start 12.0))))
        (let loop ((lanes (list 5.8 -5.8 7.0 -7.0 4.7 -4.7)))
          (match lanes ((Nil) (None))
                 ((Cons lane tail)
                  (let* ((a (● (follow-edge r from to start lane) position))
                         (b (● (follow-edge r from to end lane) position))
                         (walls (area-solids g a (+ 1.0 (distance a b)))))
                    (if
                     (and (> (distance a b) 2.0) (clear? a 0.35 walls) (clear-path? a b 0.35 walls))
                     (Some (pedestrian a b)) (loop tail))))))))
    (define (sidewalk-walker (g Area) (r Roads) (p XZ) (i I64)) (→ Pedestrian)
      (let loop ((attempt 0))
        (let* ((from (local-node r p (+ i (* attempt 7)))) (options (exits r from))
               (to (fold-left (lambda (best n)
                                (if (> (edge-distance r from n) (edge-distance r from best))
                                    n
                                    best))
                              from
                              options)))
          (match (sidewalk-leg g r from to)
            ((Some walker) walker)
            (_ (if (< attempt 6) (loop (+ attempt 1))
                   (let ((at (● (follow-edge r from to 1.0 6.2) position)))
                     (pedestrian at at))))))))

    ;; ---- The chase camera ----

    ;; The camera owns a world-space focus, its velocity and an orbit heading.
    ;; Integrate a critically damped spring exactly for each presentation interval.
    (record Chase
      ((focus V3)
       (velocity V3)
       (heading F64)
       (boom F64)))
    (define (follow (rig (Option Chase)) (target V3) (heading F64) (dt F64) (length F64))
      (→ Chase)
      (match rig
        ((Some old)
         (let* ((delta (v- (● old focus) target))
                (rate 9.0) (decay (exp (* (negate rate) dt)))
                (slope (v+ (● old velocity) (scaled delta rate)))
                (angle (- heading (● old heading))))
           (if (< (squared delta) 576.0)
               (new Chase
                 (focus
                  (v+ target (scaled (v+ delta (scaled slope dt)) decay)))
                 (velocity
                  (scaled (v- (● old velocity) (scaled slope (* rate dt))) decay))
                 (heading
                  (+ (● old heading) (* (- 1.0 (exp (* -4.0 dt))) (atan2 (sin angle) (cos angle)))))
                 (boom (● old boom)))
               (follow (None) target heading dt length))))
        (_ (new Chase
             (focus target)
             (velocity (v3 0.0 0.0 0.0))
             (heading heading)
             (boom length)))))

    ))
