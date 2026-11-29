;; What the player sees, in the original Siegework's style: sunny ground in
;; its biome's colors on a teal world under a blue sky, warm cream and
;; brass buildings with deep blue trim, violet crystals and crystalline
;; enemies, and glowing wires carrying pulses of energy home.
;;
;; Models are lists of parts given as in the original, with z up and y
;; north, each shape centered on its offset; `part` turns them into items
;; standing on the ground in the host's coordinates, x east, y up and z
;; south. Batches are versioned so the host redraws only what changed;
;; moving things are sent once a tick with where they were, and the host
;; moves them between ticks.
(define-library (apps siegework view)
  (export
   view-game)
  (import
   (snail core base)
   (snail shell app)
   (apps siegework draw)
   (snail shell graphics mesh)
   (snail shell math)
   (apps siegework grid)
   (apps siegework terrain)
   (apps siegework world)
   (apps siegework colony)
   (apps siegework siege)
   (apps siegework game))
  (begin

    ;; ---- Palette ----

    ;; A color, and how much it glows instead of taking the light.
    (record Paint
      ((color I32)
       (glow F32)))

    (define steel (→ Paint) (new Paint (color (rgb 28 62 91)) (glow 0.0)))
    (define cream (→ Paint) (new Paint (color (rgb 255 244 203)) (glow 0.0)))
    (define brass (→ Paint) (new Paint (color (rgb 255 185 49)) (glow 0.05)))
    (define cyan (→ Paint) (new Paint (color (rgb 35 242 195)) (glow 0.25)))
    (define blue (→ Paint) (new Paint (color (rgb 54 126 238)) (glow 0.1)))
    (define rust (→ Paint) (new Paint (color (rgb 245 99 66)) (glow 0.05)))
    (define warning (→ Paint) (new Paint (color (rgb 255 78 96)) (glow 0.35)))
    (define violet (→ Paint) (new Paint (color (rgb 187 109 244)) (glow 0.1)))
    (define gemstone (→ Paint) (new Paint (color (rgb 119 59 229)) (glow 0.35)))
    (define gem-light (→ Paint) (new Paint (color (rgb 188 139 255)) (glow 0.3)))
    (define indigo (→ Paint) (new Paint (color (rgb 68 49 178)) (glow 0.25)))
    (define lamp (→ Paint) (new Paint (color (rgb 255 244 142)) (glow 0.9)))
    (define shadow (→ Paint) (new Paint (color (rgb 70 78 92)) (glow 0.0)))

    (define sky (→ I32) (rgb 28 151 223))

    ;; ---- Parts ----

    ;; A shape centered at (x, y, z) with z up and y north, and size w by d
    ;; by h, as an item standing in the host's coordinates.
    (define (part (mesh Mesh) (paint Paint) (x F32) (y F32) (z F32) (w F32) (d F32) (h F32))
      (→ Item)
      (Item-glow-set
       (item mesh
             (new Vec3 (x x) (y (- z (/ h 2.0))) (z (negate y)))
             (new Vec3 (x w) (y h) (z d))
             0.0
             (● paint color))
       (● paint glow)))

    (define (block (paint Paint) (x F32) (y F32) (z F32) (w F32) (d F32) (h F32)) (→ Item)
      (part (Box) paint x y z w d h))

    ;; A flat w by d square at height z.
    (define (flat (paint Paint) (x F32) (y F32) (z F32) (w F32) (d F32)) (→ Item)
      (Item-glow-set (item (Tile)
                           (new Vec3 (x x) (y z) (z (negate y)))
                           (new Vec3 (x w) (y 1.0) (z d))
                           0.0
                           (● paint color))
                     (● paint glow)))

    ;; Scales the positions and sizes of standing parts.
    (define (resize (parts (List Item)) (kx F32) (ky F32) (kz F32)) (→ (List Item))
      (map (lambda (it)
             (let* ((p (● it position))
                    (s (● it scale))
                    (moved (new Vec3 (x (* kx (● p x))) (y (* ky (● p y))) (z (* kz (● p z))))))
               (Item-from-set (Item-scale-set (Item-position-set it moved)
                                              (new Vec3 (x (* kx (● s x)))
                                                   (y (* ky (● s y)))
                                                   (z (* kz (● s z)))))
                              moved)))
           parts))

    ;; Turns parts by `yaw` about their origin and moves them to `origin`.
    (define (place (parts (List Item)) (origin Vec3) (yaw F32)) (→ (List Item))
      (map (lambda (it)
             (Item-yaw-set
              (Item-from-set (Item-position-set it (turned (● it position) origin yaw))
                             (turned (● it from) origin yaw))
              (+ yaw (● it yaw))))
           parts))

    (define (turned (p Vec3) (origin Vec3) (yaw F32)) (→ Vec3)
      (let ((c (f64->f32 (cos (f32->f64 yaw)))) (s (f64->f32 (sin (f32->f64 yaw)))))
        (new Vec3 (x (+ (● origin x) (+ (* c (● p x)) (* s (● p z)))))
             (y (+ (● origin y) (● p y)))
             (z (+ (● origin z) (- (* c (● p z)) (* s (● p x))))))))

    ;; Parts that move from one place to another over the coming tick.
    (define (travel (parts (List Item)) (from Vec3) (to Vec3) (yaw F32)) (→ (List Item))
      (map (lambda (pair) (Item-from-set (● pair second) (● (● pair first) position)))
           (zip (place parts from yaw) (place parts to yaw))))

    (define (cell-point (cell Cell) (height F32)) (→ Vec3)
      (new Vec3 (x (i64->f32 (● cell x))) (y height) (z (i64->f32 (● cell y)))))

    (define (at-cell (cell Cell) (parts (List Item))) (→ (List Item))
      (place parts (cell-point cell 0.0) 0.0))

    (define (between (a Vec3) (b Vec3) (t F32)) (→ Vec3)
      (new Vec3 (x (+ (● a x) (* t (- (● b x) (● a x)))))
           (y (+ (● a y) (* t (- (● b y) (● a y)))))
           (z (+ (● a z) (* t (- (● b z) (● a z)))))))

    (define (atan2-f32 (y F32) (x F32)) (→ F32)
      (f64->f32 (atan2 (f32->f64 y) (f32->f64 x))))

    ;; ---- Ground ----

    ;; A biome's ground colors: open ground in three sunny tones where
    ;; powered buildings see and a fourth where they no longer do, sand for
    ;; shores where the biome has them, then water, ice, dug rock and rock.
    (record Tileset
      ((light I32)
       (middle I32)
       (deep I32)
       (unseen I32)
       (shore (Option I32))
       (water I32)
       (ice I32)
       (dug I32)
       (rock I32)))

    (define (tileset (biome Biome)) (→ Tileset)
      (match biome
        ((Meadow)
         (new Tileset
           (light (rgb 154 224 74))
           (middle (rgb 121 211 78))
           (deep (rgb 95 190 70))
           (unseen (rgb 67 144 113))
           (shore (None))
           (water (rgb 54 126 238))
           (ice (rgb 190 232 246))
           (dug (rgb 174 139 95))
           (rock (rgb 196 204 179))))
        ((Desert)
         (new Tileset
           (light (rgb 250 222 160))
           (middle (rgb 241 206 136))
           (deep (rgb 230 190 116))
           (unseen (rgb 168 150 110))
           (shore (None))
           (water (rgb 54 126 238))
           (ice (rgb 190 232 246))
           (dug (rgb 196 150 104))
           (rock (rgb 212 120 78))))
        ((Tundra)
         (new Tileset
           (light (rgb 250 252 255))
           (middle (rgb 234 242 248))
           (deep (rgb 220 232 242))
           (unseen (rgb 138 168 186))
           (shore (None))
           (water (rgb 54 126 238))
           (ice (rgb 160 220 242))
           (dug (rgb 150 142 134))
           (rock (rgb 122 136 154))))
        ((Archipelago)
         (new Tileset (light (rgb 142 224 98))
              (middle (rgb 114 208 92))
              (deep (rgb 90 188 86))
              (unseen (rgb 67 144 113))
              (shore (Some (rgb 244 222 158)))
              (water (rgb 36 128 214))
              (ice (rgb 190 232 246))
              (dug (rgb 174 139 95))
              (rock (rgb 116 110 112))))))

    ;; Open ground out of sight is faded. In sight it is a shore beside
    ;; explored water where the biome has shores, and otherwise shaded in a
    ;; fixed pattern.
    (define (open-paint (world World) (tiles Tileset) (cell Cell)) (→ Paint)
      (new Paint (color (if (visible? world cell)
                            (match (● tiles shore)
                              ((Some shore)
                               (if (beside-water? world cell) shore (open-tone tiles cell)))
                              ((None) (open-tone tiles cell)))
                            (● tiles unseen)))
           (glow 0.0)))

    (define (open-tone (tiles Tileset) (cell Cell)) (→ I32)
      (let ((x (● cell x)) (y (● cell y)))
        (cond ((= (remainder (+ (* x 13) (* y 7)) 5) 0) (● tiles light))
              ((= (remainder (+ x (* y 3)) 3) 0) (● tiles deep))
              (else (● tiles middle)))))

    ;; Unexplored water does not count, so a shore never gives it away.
    (define (beside-water? (world World) (cell Cell)) (→ Bool)
      (any? (lambda (n)
              (and (explored? world n)
                   (match (ground-at (● world land) n) ((Water) #t) (_ #f))))
            (neighbors cell)))

    ;; Rock is a grey peak in meadows and on islands, a flat-topped mesa in
    ;; the desert, and a snow-capped peak in the tundra. Dug rock is a floor.
    (define (ground-parts (world World) (cell Cell)) (→ (List Item))
      (let* ((biome (● (● world land) biome))
             (tiles (tileset biome))
             (floor (flat (open-paint world tiles cell) 0.0 0.0 0.0 0.99 0.99)))
        (match (ground-at (● world land) cell)
          ((Open) (list floor))
          ((Water)
           (list (flat (new Paint (color (● tiles water)) (glow 0.1)) 0.0 0.0 0.012 0.99 0.99)))
          ((Ice) (list (flat (new Paint (color (● tiles ice)) (glow 0.2)) 0.0 0.0 0.008 0.99 0.99)))
          ((Rock) (if (opened? world cell)
                      (list
                       (flat (new Paint (color (● tiles dug)) (glow 0.0)) 0.0 0.0 0.0 0.99 0.99))
                      (Cons floor
                            (rock-parts biome (new Paint (color (● tiles rock)) (glow 0.0)))))))))

    (define (rock-parts (biome Biome) (paint Paint)) (→ (List Item))
      (match biome
        ((Desert) (list (block paint 0.0 0.0 0.3 0.98 0.98 0.6)))
        ((Tundra)
         (list (part (Pyramid) paint 0.0 0.0 0.425 1.0 0.94 0.85)
               (part (Pyramid)
                     (new Paint (color (rgb 250 252 255)) (glow 0.1))
                     0.0
                     0.0
                     0.7
                     0.42
                     0.4
                     0.3)))
        (_ (list (part (Pyramid) paint 0.0 0.0 0.425 1.0 0.94 0.85)))))

    ;; The world's base beneath the map, with a cream rim.
    (define base-items (→ (List Item))
      (let* ((size (i64->f32 map-size)) (middle (- (/ size 2.0) 0.5)))
        (list (Item-glow-set
               (item (Box)
                     (new Vec3 (x middle) (y -0.7) (z middle))
                     (new Vec3 (x size) (y 0.69) (z size))
                     0.0
                     (rgb 31 96 119))
               0.7)
              (block cream -0.5 (negate middle) 0.02 0.12 size 0.06)
              (block cream (- size 0.5) (negate middle) 0.02 0.12 size 0.06)
              (block cream middle 0.5 0.02 size 0.12 0.06)
              (block cream middle (- 0.5 size) 0.02 size 0.12 0.06))))

    ;; Explored cells that `include?` picks.
    (define (terrain-items (world World) (include? (Fn I64 → Bool))) (→ (List Item))
      (concatenate
       (map (lambda (index) (at-cell (index-cell index) (ground-parts world (index-cell index))))
            (filter
             (lambda (index) (and (array-ref (● world explored) index) (include? index)))
             (iota (* map-size map-size))))))

    ;; ---- Buildings ----

    ;; The hub's low roof leaves the wires' junction showing at their height.
    (define hub-parts (→ (List Item))
      (resize
       (list (block steel 0.0 0.0 0.12 3.0 3.0 0.24) (block cream 0.0 0.0 0.51 2.6 2.6 0.78)
             (block brass -0.93 0.0 0.96 1.04 2.9 0.12)
             (block brass 0.93 0.0 0.96 1.04 2.9 0.12)
             (block brass 0.0 -0.93 0.96 0.82 1.04 0.12)
             (block brass 0.0 0.93 0.96 0.82 1.04 0.12)
             (block steel 0.0 0.0 1.08 0.18 0.18 0.36)
             (block cyan 0.0 0.0 1.3846 0.34 0.34 0.12)
             (block cyan 0.0 -1.31 0.55 1.5 0.04 0.32))
       1.0 0.65 1.0))

    (define (extractor-parts (level I64)) (→ (List Item))
      (resize (list (block steel 0.0 0.0 0.1 0.9 0.9 0.2)
                    (part (Tetrahedron) gemstone 0.0 -0.05 0.4 0.7 0.7 0.7)
                    (block cream -0.36 0.08 0.52 0.12 0.16 0.84)
                    (block cream 0.36 0.08 0.52 0.12 0.16 0.84)
                    (block brass 0.0 0.08 0.94 0.84 0.2 0.16)
                    (block cyan 0.0 0.0 1.125 0.24 0.24 0.12)
                    (part (Octahedron) steel 0.0 0.08 0.76 0.18 0.18 0.36)
                    (block (if (>= level 3) brass steel) -0.56 -0.15 0.12 0.2 0.42 0.24)
                    (block (if (>= level 2) brass steel) 0.56 -0.15 0.12 0.2 0.42 0.24))
              1.15 0.8 1.15))

    (define (pylon-parts (level I64)) (→ (List Item))
      (resize (concatenate
               (list (list (block steel 0.0 0.0 0.12 0.9 0.9 0.24)
                           (block blue -0.18 0.0 0.61 0.12 0.12 1.0)
                           (block blue 0.18 0.0 0.61 0.12 0.12 1.0)
                           (block cream 0.0 0.0 1.06 0.7 0.22 0.13)
                           (part (Pyramid) blue 0.0 0.0 1.35 0.46 0.46 0.5)
                           (block lamp 0.0 0.0 1.6 0.13 0.13 0.13)
                           (block brass 0.0 -0.33 0.39 0.28 0.22 0.3))
                     (if (>= level 2) (list (block cyan 0.0 0.0 1.06 0.88 0.35 0.08)) (Nil))
                     (if (>= level 3)
                         (list (block cream -0.36 0.0 0.675 0.12 0.76 0.87)
                               (block cream 0.36 0.0 0.675 0.12 0.76 0.87)
                               (block brass 0.0 0.0 1.185 0.94 0.84 0.15)
                               (block blue 0.0 -0.44 1.16 0.35 0.04 0.2))
                         (Nil))))
              1.0 0.55 1.0))

    ;; A mast at the back holds the turret's wire junction over its middle,
    ;; above the guns, at the height every wire meets.
    (define (turret-parts (level I64)) (→ (List Item))
      (append (resize (list (block steel 0.0 0.0 0.1 0.94 0.94 0.2)
                            (block steel -0.36 0.0 0.26 0.18 0.86 0.32)
                            (block steel 0.36 0.0 0.26 0.18 0.86 0.32)
                            (block rust 0.0 0.0 0.3 0.56 0.66 0.3)
                            (block cream 0.0 0.0 0.5 0.68 0.58 0.12)
                            (block (if (>= level 2) brass steel) -0.4 -0.26 0.46 0.18 0.26 0.2)
                            (block (if (>= level 3) brass steel) 0.4 -0.26 0.46 0.18 0.26 0.2))
                      1.0 0.55 1.0)
              (list (block steel 0.0 -0.42 0.56 0.08 0.08 0.72)
                    (block steel 0.0 -0.21 0.9 0.06 0.42 0.06)
                    (block cyan 0.0 0.0 0.9 0.2 0.2 0.12))))

    ;; One gun per level, stacked below the junction; each points north
    ;; until it is aimed.
    (define (cannon-parts (level I64)) (→ (List Item))
      (concatenate (map (lambda (index)
                          (place (resize (list (block rust 0.0 -0.1 0.0 0.58 0.5 0.32)
                                               (block cream 0.0 0.35 0.09 0.22 0.72 0.22)
                                               (block steel 0.0 0.75 0.09 0.15 0.42 0.15)
                                               (block brass 0.0 0.97 0.09 0.27 0.12 0.27))
                                         1.0 0.55 1.0)
                                 (new Vec3 (x 0.0) (y (+ 0.3 (* 0.22 (i64->f32 index)))) (z 0.0))
                                 0.0))
                        (iota level))))

    (define construction-parts (→ (List Item))
      (list (block steel 0.0 0.0 0.06 0.9 0.9 0.12) (block brass 0.0 0.0 0.22 0.43 0.43 0.32)
            (block lamp -0.4 -0.4 0.18 0.07 0.07 0.36)
            (block lamp 0.4 0.4 0.18 0.07 0.07 0.36)))

    (define (building-parts (kind Kind) (level I64)) (→ (List Item))
      (if (= level 0)
          construction-parts
          (match kind
            ((Extractor) (extractor-parts level))
            ((Pylon) (pylon-parts level))
            ((Turret) (turret-parts level)))))

    ;; An unpowered building loses its color and glow.
    (define (unpowered (parts (List Item))) (→ (List Item))
      (map (lambda (it) (Item-glow-set (Item-color-set it (● shadow color)) 0.0)) parts))

    (define (building-items (world World) (building Building)) (→ (List Item))
      (let ((parts (building-parts (● building kind) (● building level))))
        (at-cell (● building cell)
                 (if (or (not (built? building)) (powered? world (● building id)))
                     parts
                     (unpowered parts)))))

    ;; ---- Crystals and nests ----

    (define crystal-parts (→ (List Item))
      (list (part (Tetrahedron) gemstone -0.16 -0.04 0.217 0.62 0.62 0.686)
            (part (Tetrahedron) gem-light 0.23 0.16 0.178 0.44 0.44 0.564)
            (part (Tetrahedron) indigo 0.12 -0.28 0.124 0.32 0.32 0.392)))

    (define shimmer-parts (→ (List Item))
      (list (flat gemstone 0.0 0.0 0.025 1.1 1.1)
            (part (Octahedron)
                  (new Paint (color (rgb 232 208 255)) (glow 0.9))
                  -0.16
                  -0.04
                  0.58
                  0.08
                  0.08
                  0.2)
            (part (Octahedron) gem-light 0.23 0.16 0.48 0.06 0.06 0.14)))

    ;; Crystals in explored ground with energy left, not under a building or
    ;; a living nest.
    (define (open-crystals (world World)) (→ (List Crystal))
      (filter (lambda (c) (let ((cell (● c cell)))
                            (and (explored? world cell) (> (● c reserve) 0)
                                 (match (building-at world cell) ((Some _) #f) ((None) #t))
                                 (match (nest-at world cell)
                                   ((Some nest) (= (● nest health) 0))
                                   ((None) #t)))))
              (● world crystals)))

    (define nest-parts (→ (List Item))
      (list (block steel 0.0 0.0 0.2 2.8 2.8 0.4)
            (part (Pyramid) violet 0.0 0.0 1.1 2.5 2.5 2.0)
            (part (Pyramid) cream -1.0 -1.0 1.4 0.55 0.55 2.8)
            (part (Pyramid) cream 1.0 1.0 1.4 0.55 0.55 2.8)
            (block warning 0.0 -1.24 0.6 1.1 0.08 0.7)))

    (define (nest-items (world World)) (→ (List Item))
      (concatenate (map (lambda (nest) (at-cell (● nest cell) nest-parts))
                        (filter (lambda (nest)
                                  (and (> (● nest health) 0) (explored? world (● nest cell))))
                                (● world nests)))))

    ;; ---- Wires and outlines ----

    (define wire-height (→ F32) 0.9)

    ;; A thin beam at wire height from one cell to another.
    (define (beam (from Cell) (to Cell) (thickness F32) (paint Paint)) (→ Item)
      (let* ((a (cell-point from (- wire-height (/ thickness 2.0))))
             (b (cell-point to (- wire-height (/ thickness 2.0))))
             (dx (- (● b x) (● a x))) (dz (- (● b z) (● a z))))
        (Item-glow-set (item (Box)
                             (between a b 0.5)
                             (new Vec3
                               (x (sqrt (+ (* dx dx) (* dz dz))))
                               (y thickness)
                               (z thickness))
                             (atan2-f32 (negate dz) dx)
                             (● paint color))
                       (● paint glow))))

    ;; Wires are thin glassy turquoise beams between powered buildings, and
    ;; grey among unpowered ones.
    (define (link-items (world World)) (→ (List Item))
      (map (lambda (wire)
             (beam (● (● wire from) cell) (● (● wire to) cell) 0.07
                   (if (powered? world (● (● wire from) id))
                       (new Paint (color (rgb 35 242 195)) (glow 0.7))
                       (new Paint (color (rgb 120 128 140)) (glow 0.2)))))
           (● (● world network) wires)))

    ;; Thin strokes along the edges of a set of cells, shifted by `lane` so
    ;; two outlines on one edge lie side by side.
    (define (outline-items (cells (Array Bool)) (paint Paint) (lane F32)) (→ (List Item))
      (concatenate (map (lambda (index) (edge-strokes cells (index-cell index) paint lane))
                        (filter (lambda (index) (array-ref cells index))
                                (iota (* map-size map-size))))))

    (define (edge-strokes (cells (Array Bool)) (cell Cell) (paint Paint) (lane F32))
      (→ (List Item))
      (filter-map
       (lambda (side) (edge-stroke cells cell (● side first) (● side second) paint lane))
       (list (new Pair (first 1) (second 0))
             (new Pair (first -1) (second 0))
             (new Pair (first 0) (second 1))
             (new Pair (first 0) (second -1)))))

    (define (edge-stroke (cells (Array Bool))
                         (cell Cell)
                         (dx I64)
                         (dy I64)
                         (paint Paint)
                         (lane F32))
      (→ (Option Item))
      (let ((other (new Cell (x (+ (● cell x) dx)) (y (+ (● cell y) dy)))))
        (if (and (in-bounds? other) (array-ref cells (cell-index other)))
            (None)
            (Some (Item-glow-set (item (Tile)
                                       (new Vec3 (x (+ (i64->f32 (● cell x))
                                                       (+ (* 0.5 (i64->f32 dx))
                                                          (if (= dx 0) 0.0 lane))))
                                            (y 0.075)
                                            (z (+ (i64->f32 (● cell y))
                                                  (+ (* 0.5 (i64->f32 dy))
                                                     (if (= dy 0) 0.0 lane)))))
                                       (new Vec3
                                         (x (if (= dx 0) 1.06 0.06))
                                         (y 1.0)
                                         (z (if (= dy 0) 1.06 0.06)))
                                       0.0
                                       (● paint color))
                                 0.8)))))

    ;; Cyan bounds what powered buildings see; brass bounds what powered
    ;; turrets can shoot.
    (define (coverage-items (world World)) (→ (List Item))
      (append (outline-items (● world visible) cyan 0.03)
              (outline-items (lit-cells (filter (lambda (node) (turret-node? world node))
                                                (● (● world network) powered)))
                             brass
                             -0.03)))

    (define (turret-node? (world World) (node Node)) (→ Bool)
      (match (building world (● node id))
        ((Some b) (turret? b))
        ((None) #f)))

    (define (turret? (b Building)) (→ Bool)
      (match (● b kind)
        ((Turret) #t)
        (_ #f)))

    (define (structure-items (world World)) (→ (List Item))
      (concatenate
       (list base-items (place hub-parts (cell-point (● (● world hub) cell) 0.0) 0.0)
             (concatenate (map (lambda (b) (building-items world b)) (● world buildings)))
             (concatenate
              (map (lambda (c) (at-cell (● c cell) crystal-parts)) (open-crystals world)))
             (nest-items world) (coverage-items world))))

    ;; ---- Energy ----

    ;; The node a powered node was reached from, toward the hub: each wire
    ;; runs from the node it was reached from.
    (define (parent (world World) (node Node)) (→ (Option Node))
      (match (find (lambda (wire) (= (● (● wire to) id) (● node id)))
                   (● (● world network) wires))
        ((Some wire) (Some (● wire from)))
        ((None) (None))))

    ;; Every wire energy crosses on its way from a working extractor to the
    ;; hub, as (from, toward) pairs.
    (define (flows (world World)) (→ (List (Pair Node Node)))
      (delete-duplicates (lambda (a b) (= (● (● a first) id) (● (● b first) id)))
                         (concatenate (map (lambda (node) (route-home world node))
                                           (filter (lambda (node) (working-extractor? world node))
                                                   (● (● world network) powered))))))

    (define (route-home (world World) (node Node)) (→ (List (Pair Node Node)))
      (match (parent world node)
        ((Some up) (Cons (new Pair (first node) (second up)) (route-home world up)))
        ((None) (Nil))))

    (define (working-extractor? (world World) (node Node)) (→ Bool)
      (match (building world (● node id))
        ((Some b) (and (match (● b kind) ((Extractor) #t) (_ #f))
                       (match (crystal-at world (● b cell))
                         ((Some c) (> (● c reserve) 0))
                         ((None) #f))))
        ((None) #f)))

    ;; Pulses two cells apart travel a quarter of a cell a tick. One that
    ;; reaches the end starts again from the beginning without travelling
    ;; back.
    (define (pulse-items (world World)) (→ (List Item))
      (concatenate (map (lambda (flow)
                          (flow-pulses (● world tick)
                                       (● (● flow first) cell)
                                       (● (● flow second) cell)))
                        (flows world))))

    (define (flow-pulses (tick I64) (from Cell) (to Cell)) (→ (List Item))
      (let* ((length (sqrt (i64->f32 (distance-squared from to))))
             (a (cell-point from (- wire-height 0.08)))
             (b (cell-point to (- wire-height 0.08))))
        (map (lambda (index)
               (let ((now (pulse-fraction tick index length))
                     (next (pulse-fraction (+ tick 1) index length)))
                 (Item-from-set (Item-glow-set (item (Octahedron)
                                                     (between a b next)
                                                     (new Vec3 (x 0.16) (y 0.16) (z 0.16))
                                                     0.0
                                                     (rgb 210 255 244))
                                               1.0)
                                (between a b (if (< next now) next now)))))
             (iota (max 1 (f32->i64 (/ length 2.0)))))))

    (define (pulse-fraction (tick I64) (index I64) (length F32)) (→ F32)
      (let ((travelled (+ (* 0.25 (i64->f32 tick)) (* 2.0 (i64->f32 index)))))
        (/ (- travelled (* length (floor (/ travelled length)))) length)))

    ;; ---- Enemies ----

    ;; Floating crystals: octahedral minions, tetrahedral raiders, boxy
    ;; burrowers and a great beast, crowned with more crystals as they rank.
    (define (enemy-parts (enemy Enemy)) (→ (List Item))
      (let* ((rank (● enemy rank))
             (size
              (match (● enemy behavior) ((Beast) 2.8) (_ (+ 0.85 (* 0.2 (i64->f32 rank))))))
             (mesh (cond ((● enemy burrower) (Box))
                         ((match (● enemy behavior) ((Raider) #t) (_ #f)) (Tetrahedron))
                         (else (Octahedron)))))
        (resize (append (list (part mesh
                                    (if (● enemy burrower) indigo gemstone)
                                    0.0
                                    0.0
                                    0.48
                                    0.62
                                    0.62
                                    0.62))
                        (append (if (< rank 2)
                                    (Nil)
                                    (list
                                     (part (Tetrahedron) gem-light -0.34 0.0 0.61 0.25 0.25 0.36)
                                     (part (Tetrahedron) gemstone 0.34 0.0 0.61 0.25 0.25 0.36)))
                                (if (< rank 4)
                                    (Nil)
                                    (list
                                     (part (Octahedron) gem-light 0.0 0.0 0.96 0.28 0.28 0.28)))))
                size size size)))

    ;; An enemy steps from its previous cell on multiples of its period; over
    ;; this tick it covers one period's share of the step.
    (define (enemy-span (world World) (enemy Enemy)) (→ (Pair Vec3 Vec3))
      (let* ((period (i64->f32 (enemy-period (● enemy behavior))))
             (phase (i64->f32 (remainder (+ (● world tick) (● enemy id))
                                         (enemy-period (● enemy behavior)))))
             (a (cell-point (● enemy previous) 0.0)) (b (cell-point (● enemy cell) 0.0)))
        (new Pair
          (first (between a b (/ phase period)))
          (second (between a b (/ (+ phase 1.0) period))))))

    (define (enemy-items (world World) (enemy Enemy)) (→ (List Item))
      (let ((span (enemy-span world enemy)))
        (travel (enemy-parts enemy) (● span first) (● span second) 0.0)))

    (define (enemy-bar (yaw F32) (world World) (enemy Enemy)) (→ (List Item))
      (let ((span (enemy-span world enemy)))
        (bar-items yaw
                   (● span first)
                   (● span second)
                   1.0
                   (+ 0.9 (* 0.25 (i64->f32 (● enemy rank))))
                   (● enemy health)
                   (● enemy maximum)
                   health-paint)))

    ;; ---- Bars ----

    (define health-paint (→ Paint) (new Paint (color (rgb 118 249 143)) (glow 1.0)))
    (define reserve-paint (→ Paint) (new Paint (color (rgb 214 151 255)) (glow 1.0)))
    (define progress-paint (→ Paint) (new Paint (color (rgb 120 210 255)) (glow 1.0)))

    ;; How a bar turns to face a camera at `angle`: its long side along the
    ;; screen, as an angle within one turn.
    (define (bar-yaw (angle F32)) (→ F32)
      (let ((turn (+ 0.7853982 angle)) (full 6.2831855))
        (- turn (* full (floor (/ turn full))))))

    ;; A dark frame `width` wide with a fill for `amount` of `capacity`,
    ;; `height` above a point moving from `from` to `to`, turned by `yaw` to
    ;; face the camera. A still bar moves from its cell to the same cell.
    (define (bar-items (yaw F32)
                       (from Vec3)
                       (to Vec3)
                       (width F32)
                       (height F32)
                       (amount I64)
                       (capacity I64)
                       (paint Paint))
      (→ (List Item))
      (let ((fill (* (* 0.9 width) (/ (i64->f32 (max 0 amount)) (i64->f32 (max 1 capacity))))))
        (travel
         (list (block (new Paint (color (rgb 13 20 32)) (glow 1.0)) 0.0 0.0 height width 0.03 0.18)
               (block paint (- (/ fill 2.0) (* 0.45 width)) -0.02 height fill 0.03 0.1))
         from to yaw)))

    (define (still-bar (yaw F32)
                       (cell Cell)
                       (width F32)
                       (height F32)
                       (amount I64)
                       (capacity I64)
                       (paint Paint))
      (→ (List Item))
      (bar-items yaw
                 (cell-point cell 0.0)
                 (cell-point cell 0.0)
                 width
                 height
                 amount
                 capacity
                 paint))

    ;; Damaged buildings show their health, unfinished work its progress, and
    ;; mined crystals what they have left.
    (define (building-bars (yaw F32) (world World) (b Building)) (→ (List Item))
      (append (if (< (● b health) (kind-health (● b kind)))
                  (still-bar yaw
                             (● b cell)
                             1.0
                             1.2
                             (● b health)
                             (kind-health (● b kind))
                             health-paint)
                  (Nil))
              (match (● b work)
                ((Some work)
                 (still-bar yaw
                            (● b cell)
                            1.0
                            1.0
                            (● work progress)
                            (● work duration)
                            progress-paint))
                ((None) (Nil)))))

    (define (crystal-bars (yaw F32) (world World)) (→ (List Item))
      (concatenate (map (lambda (c)
                          (still-bar yaw
                                     (● c cell)
                                     1.0
                                     0.75
                                     (● c reserve)
                                     (* reserve-per-rate (● c rate))
                                     reserve-paint))
                        (filter (lambda (c)
                                  (match (building-at world (● c cell))
                                    ((Some _) #t)
                                    ((None) #f)))
                                (● world crystals)))))

    (define (hub-bars (yaw F32) (world World)) (→ (List Item))
      (let ((hub (● world hub)))
        (append (still-bar yaw (● hub cell) 1.0 1.25 (● hub health) hub-health health-paint)
                (match (● hub work)
                  ((Some work)
                   (still-bar yaw
                              (● hub cell)
                              1.0
                              1.05
                              (● work progress)
                              (● work duration)
                              progress-paint))
                  ((None) (Nil))))))

    ;; Each living nest that has been found shows its health in a wide bar
    ;; above its spire.
    (define (nest-bars (yaw F32) (world World)) (→ (List Item))
      (concatenate (map (lambda (nest)
                          (still-bar yaw
                                     (● nest cell)
                                     2.4
                                     3.2
                                     (● nest health)
                                     nest-health
                                     health-paint))
                        (filter (lambda (nest)
                                  (and (> (● nest health) 0) (explored? world (● nest cell))))
                                (● world nests)))))

    ;; ---- Combat ----

    ;; A turret's guns stay pointed where it last fired.
    (define (cannon-items (world World) (b Building)) (→ (List Item))
      (let ((cell (● b cell)))
        (match (● b aim)
          ((Some to) (place (cannon-parts (● b level)) (cell-point cell 0.0)
                            (atan2-f32 (negate (i64->f32 (- (● to x) (● cell x))))
                                       (negate (i64->f32 (- (● to y) (● cell y)))))))
          ((None) (at-cell cell (cannon-parts (● b level)))))))

    ;; A tracer crosses to its target over two ticks, then flashes.
    (define (shot-items (world World) (shot Shot)) (→ (List Item))
      (let ((age (- (● world tick) (● shot tick)))
            (from (cell-point (● shot from) 0.6))
            (to (cell-point (● shot to) 0.35)))
        (cond ((< age 2) (travel (list (block lamp 0.0 0.0 0.0 0.3 0.075 0.075))
                                 (between from to (/ (i64->f32 age) 2.0))
                                 (between from to (/ (i64->f32 (+ age 1)) 2.0))
                                 (atan2-f32 (negate (- (● to z) (● from z)))
                                            (- (● to x) (● from x)))))
              ((= age 2)
               (place
                (list (block lamp 0.0 0.0 0.0 0.4 0.07 0.07)
                      (block lamp 0.0 0.0 0.0 0.07 0.4 0.07))
                to
                0.0))
              (else (Nil)))))

    ;; Smoke rises where the colony was struck in the last two seconds.
    (define (smoke-items (world World) (alert Alert)) (→ (List Item))
      (if (< (- (● world tick) (● alert tick)) 20)
          (concatenate
           (map (lambda (index) (puff (● world tick) (● alert cell) index)) (iota 4)))
          (Nil)))

    (define (puff (tick I64) (cell Cell) (index I64)) (→ (List Item))
      (let* ((phase (remainder (+ tick (* index 7)) 24)) (x (* (- (i64->f32 index) 1.5) 0.16))
             (rise (lambda (p) (cell-point cell (+ 0.3 (* (i64->f32 p) 0.055))))))
        (travel
         (list (block (if (= (remainder index 2) 0) cream steel) x 0.0 0.0 0.18 0.18 0.18))
         (rise phase) (rise (if (= phase 23) 0 (+ phase 1))) 0.0)))

    ;; Dust flies from rock being dug.
    (define (dig-items (world World) (dig Dig)) (→ (List Item))
      (let ((phase (* (i64->f32 (remainder (● world tick) 8)) 0.045)))
        (at-cell (● dig cell)
                 (list (block cream -0.35 0.1 (+ 0.4 phase) 0.22 0.22 0.22)
                       (block brass 0.2 -0.1 (- 0.8 phase) 0.16 0.16 0.16)
                       (block lamp 0.0 -0.2 0.12 0.45 0.08 0.08)))))

    (define (moving-items (world World)) (→ (List Item))
      (concatenate (list (concatenate (map (lambda (e) (enemy-items world e)) (seen-enemies world)))
                         (concatenate (map (lambda (b) (cannon-items world b))
                                           (filter (lambda (b) (and (built? b) (turret? b)))
                                                   (● world buildings))))
                         (concatenate (map (lambda (s) (shot-items world s)) (● world shots)))
                         (concatenate (map (lambda (a) (smoke-items world a)) (● world alerts)))
                         (concatenate (map (lambda (d) (dig-items world d))
                                           (filter (lambda (d) (explored? world (● d cell)))
                                                   (● world digs))))
                         (pulse-items world))))

    (define (seen-enemies (world World)) (→ (List Enemy))
      (filter (lambda (e) (visible? world (● e cell))) (● world enemies)))

    ;; Every bar, turned by `yaw` to face the camera.
    (define (bar-batch-items (world World) (yaw F32)) (→ (List Item))
      (concatenate
       (list (concatenate (map (lambda (e) (enemy-bar yaw world e)) (seen-enemies world)))
             (hub-bars yaw world)
             (crystal-bars yaw world)
             (concatenate (map (lambda (b) (building-bars yaw world b)) (● world buildings)))
             (nest-bars yaw world))))

    ;; ---- Cursor and previews ----

    ;; The hovered and selected cells glow in place of their ground, just
    ;; above water, which lies highest.
    (define (cursor-items (game Game)) (→ (List Item))
      (let ((glowing (lambda (option paint)
                       (match option
                         ((Some cell) (at-cell cell (list (flat paint 0.0 0.0 0.015 0.99 0.99))))
                         ((None) (Nil))))))
        (append
         (glowing (if (same-cell? (● game hover) (● game selected)) (None) (● game hover))
                  (new Paint (color (rgb 214 250 190)) (glow 0.55)))
         (glowing (● game selected) (new Paint (color (rgb 255 236 140)) (glow 0.85))))))

    ;; The selection's glow covers the hover's on the same cell, rather than
    ;; fighting it at the same height.
    (define (same-cell? (a (Option Cell)) (b (Option Cell))) (→ Bool)
      (match a
        ((Some x) (match b ((Some y) (cell=? x y)) ((None) #f)))
        ((None) #f)))

    (define (cursor-version (game Game)) (→ I64)
      (+ (* (cell-code (● game hover)) 6401) (cell-code (● game selected))))

    (define (cell-code (option (Option Cell))) (→ I64)
      (match option
        ((Some cell) (+ 1 (cell-index cell)))
        ((None) 0)))

    ;; On the selected cell, a ghost of the building whose button the
    ;; pointer is over.
    (define (preview-items (game Game)) (→ (List Item))
      (match (● game selected)
        ((Some cell)
         (match (● game preview)
           ((Some kind) (at-cell cell (building-parts kind 1)))
           ((None) (Nil))))
        ((None) (Nil))))

    (define (preview-version (game Game)) (→ I64)
      (+ (* 4 (cell-code (● game selected)))
         (match (● game preview) ((Some kind) (+ 1 (kind-code kind))) ((None) 0))))

    (define (kind-code (kind Kind)) (→ I64)
      (match kind
        ((Extractor) 0)
        ((Pylon) 1)
        ((Turret) 2)))

    ;; ---- Light ----

    ;; The sun keeps its place relative to the camera, so every heading is
    ;; lit alike: from the left, above and behind the viewer.
    (define (camera-light (view Camera)) (→ Light)
      (let* ((eye (● view eye)) (target (● view target))
             (forward (unit (new Vec3 (x (- (● target x) (● eye x)))
                                 (y (- (● target y) (● eye y)))
                                 (z (- (● target z) (● eye z))))))
             (right (unit (new Vec3 (x (negate (● forward z))) (y 0.0) (z (● forward x)))))
             (up (new Vec3 (x (- (* (● right y) (● forward z)) (* (● right z) (● forward y))))
                      (y (- (* (● right z) (● forward x)) (* (● right x) (● forward z))))
                      (z (- (* (● right x) (● forward y))
                            (* (● right y) (● forward x)))))))
        (new Light
          (direction (new Vec3 (x (- (+ (* -0.5 (● right x)) (* 0.6 (● up x))) (● forward x)))
                          (y (- (+ (* -0.5 (● right y)) (* 0.6 (● up y))) (● forward y)))
                          (z (- (+ (* -0.5 (● right z)) (* 0.6 (● up z))) (● forward z)))))
          (sun 0.65) (ambient 0.5))))

    (define (unit (v Vec3)) (→ Vec3)
      (let ((length (sqrt (+ (* (● v x) (● v x))
                             (+ (* (● v y) (● v y)) (* (● v z) (● v z)))))))
        (new Vec3 (x (/ (● v x) length)) (y (/ (● v y) length)) (z (/ (● v z) length)))))

    ;; ---- Frames ----

    ;; A batch version: the game's epoch with a count that changes exactly
    ;; when the batch's items would, so a new game never reuses old items.
    (define (stamp (game Game) (count I64)) (→ I32)
      (i64->i32 (+ (* (remainder (● game epoch) 64) 16777216) (remainder count 16777216))))

    ;; Newly explored ground unveils from the middle outward over three
    ;; seconds, a tile at a time; until then it is drawn apart from the rest.
    (define (unveiling? (world World)) (→ Bool)
      (< (- (● world tick) (● (● world reveal) tick)) 30))

    (define (fresh? (world World) (index I64)) (→ Bool)
      (not (array-ref (● (● world reveal) before) index)))

    (define (terrain-batches (game Game)) (→ (List Batch))
      (let* ((world (● game world)) (reveal (● world reveal)) (unveiling (unveiling? world))
             (progress (min 1.0
                            (/ (+ (i64->f32 (- (● world tick) (● reveal tick)))
                                  (world-motion game))
                               30.0))))
        (Cons
         (new Batch
           (key 1)
           (version (stamp game (+ (* 2 (● world structure-version)) (if unveiling 0 1))))
           (style (Solid))
           (items (lambda ()
                    (terrain-items world
                                   (lambda (index)
                                     (or (not unveiling) (not (fresh? world index))))))))
         (if unveiling
             (let ((center (cell-point (● reveal center) 0.0))
                   (radius (* (i64->f32 (● reveal radius)) (* progress (- 2.0 progress)))))
               (list (new Batch (key 2)
                          (version (stamp game (+ (* 1024 (● world explored-version))
                                                  (f32->i64 (floor (* 4.0 radius))))))
                          (style (Solid))
                          (items (lambda ()
                                   (terrain-items world (lambda (index)
                                                          (and (fresh? world index)
                                                               (within? (index-cell index)
                                                                        center
                                                                        radius)))))))))
             (Nil)))))

    ;; Whether a cell's middle lies within `radius` of `center` on the ground.
    (define (within? (cell Cell) (center Vec3) (radius F32)) (→ Bool)
      (let* ((p (cell-point cell 0.0)) (dx (- (● p x) (● center x))) (dz (- (● p z) (● center z))))
        (<= (+ (* dx dx) (* dz dz)) (* radius radius))))

    ;; Crystals shimmer, pulsing in strength.
    (define (shimmer-batch (game Game)) (→ Batch)
      (let* ((world (● game world)) (time (/ (i64->f32 (● game shown)) 1000.0)))
        (new Batch (key 4) (version (stamp game (● world structure-version)))
             (style (Translucent (+ 0.45 (* 0.25 (f64->f32 (sin (f32->f64 (* 2.5 time))))))))
             (items (lambda ()
                      (concatenate (map (lambda (c) (at-cell (● c cell) shimmer-parts))
                                        (open-crystals world))))))))

    ;; During the opening, the crystals in sight pulse white to show where
    ;; the first extractor goes.
    (define (beacon-batches (game Game)) (→ (List Batch))
      (let* ((world (● game world)) (time (/ (i64->f32 (● game shown)) 1000.0)))
        (if (opening? world)
            (list (new Batch (key 10)
                       (version (stamp game
                                       (+ (● world structure-version) (● world explored-version))))
                       (style (Translucent
                               (+ 0.5 (* 0.3 (f64->f32 (sin (f32->f64 (* 5.0 time))))))))
                       (items (lambda ()
                                (concatenate (map (lambda (c)
                                                    (at-cell (● c cell)
                                                             (list (flat (new Paint
                                                                           (color (rgb 255 255 255))
                                                                           (glow 1.0))
                                                                         0.0
                                                                         0.0
                                                                         0.02
                                                                         0.99
                                                                         0.99))))
                                                  (open-crystals world)))))))
            (Nil))))

    ;; Bars follow the camera through every turn: their batch changes with
    ;; the eased heading, in steps too small to see. The tick and the
    ;; explored version only grow, so their sum changes whenever either
    ;; does, and a nest uncovered at the end shows its bar.
    (define (bar-batch (game Game)) (→ Batch)
      (let* ((world (● game world))
             (yaw (bar-yaw (heading-angle game)))
             (step (f32->i64 (round (* yaw 256.0)))))
        (new Batch (key 8)
             (version (stamp game (+ (* 2048 (+ (● world tick) (● world explored-version))) step)))
             (style (Solid))
             (items (lambda () (bar-batch-items world yaw))))))

    (define (link-batch (game Game)) (→ Batch)
      (new Batch (key 9)
           (version (stamp game (● (● game world) structure-version)))
           (style (Translucent 0.8))
           (items (lambda () (link-items (● game world))))))

    (define (cursor-batch (game Game)) (→ Batch)
      (new Batch
        (key 6)
        (version (stamp game (cursor-version game)))
        (style (Solid))
        (items (lambda () (cursor-items game)))))

    (define (preview-batch (game Game)) (→ Batch)
      (let ((time (/ (i64->f32 (● game clock)) 1000.0)))
        (new Batch (key 7)
             (version (stamp game (preview-version game)))
             (style (Translucent (+ 0.45 (* 0.15 (f64->f32 (sin (f32->f64 (* 4.0 time))))))))
             (items (lambda () (preview-items game))))))

    (define (view-game (game Game)) (→ Frame)
      (let* ((world (● game world)) (camera (game-camera game)))
        (new Frame
          (camera camera)
          (light (camera-light camera))
          (background sky)
          (motion (world-motion game))
          (batches (concatenate (list (terrain-batches game)
                                      (list (new Batch (key 3)
                                                 (version (stamp game (● world structure-version)))
                                                 (style (Solid))
                                                 (items (lambda () (structure-items world))))
                                            (new Batch (key 5)
                                                 (version (stamp game (● world tick)))
                                                 (style (Solid))
                                                 (items (lambda () (moving-items world))))
                                            (bar-batch game) (link-batch game)
                                            (cursor-batch game) (shimmer-batch game))
                                      (beacon-batches game)
                                      (list (preview-batch game))))))))

    (define (filter-map (f (Fn A → (Option B))) (items (List A))) (→ (List B)) (∀ (A B))
      (fold-right
       (lambda (item kept) (match (f item) ((Some value) (Cons value kept)) ((None) kept)))
       (Nil)
       items))

    ))
