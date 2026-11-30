;; The seeded land: the biome, hub, fronts, ground and crystal sites for
;; eight seeds, the whole map of the first seed of each biome with the
;; walking distance from its hub to each nest, what holds on every map
;; across 64 seeds, and two straight lines.
(import
 (snail core base)
 (snail core io)
 (apps siegework grid)
 (apps siegework terrain))

(immutable-data)

(define (cell-text (cell Cell)) (→ String)
  (string-append "(" (repr (● cell x)) "," (repr (● cell y)) ")"))

(define (ground-char (ground Ground)) (→ Char)
  (match ground
    ((Open) #\.)
    ((Rock) #\#)
    ((Water) #\~)
    ((Ice) #\=)))

(define (count-ground (land Land) (wanted Ground)) (→ I64)
  (array-fold
   (lambda (total ground) (if (= (ground-char ground) (ground-char wanted)) (+ total 1) total))
   0
   (● land ground)))

(define (describe (out Standard-Output) (seed I64)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((land (new-land seed)))
    (result-let* ((_ (write-line out (string-append "seed "
                                                    (repr seed)
                                                    ", "
                                                    (biome-name (● land biome))
                                                    ": hub "
                                                    (cell-text (● land hub))
                                                    ", fronts "
                                                    (string-join (map cell-text (● land fronts))
                                                                 " ")
                                                    ", open "
                                                    (repr (count-ground land (Open)))
                                                    ", rock "
                                                    (repr (count-ground land (Rock)))
                                                    ", water "
                                                    (repr (count-ground land (Water)))
                                                    ", ice "
                                                    (repr (count-ground land (Ice)))))))
      (write-line out (string-append "  sites "
                                     (string-join (map (lambda (site)
                                                         (string-append (cell-text (● site cell))
                                                                        "x"
                                                                        (repr (● site rate))))
                                                       (● land sites))
                                                  " "))))))

;; Each row of the map: . open, # rock, ~ water, = ice, H the hub, N a
;; nest, * a crystal.
(define (map-row (land Land) (y I64)) (→ String)
  (list->string (map (lambda (x) (cell-char land (new Cell (x x) (y y)))) (iota map-size))))

(define (cell-char (land Land) (cell Cell)) (→ Char)
  (cond ((cell=? cell (● land hub)) #\H)
        ((any? (lambda (front) (cell=? front cell)) (● land fronts)) #\N)
        ((any? (lambda (site) (cell=? (● site cell) cell)) (● land sites)) #\*)
        (else (ground-char (ground-at land cell)))))

(define (steps-from-hub (land Land) (crosses? (Fn Ground → Bool))) (→ (Array I64))
  (distance-field (array-map crosses? (● land ground)) (list (● land hub))))

(define (walkable? (ground Ground)) (→ Bool)
  (match ground ((Open) #t) ((Ice) #t) (_ #f)))

(define (nest-distances (land Land)) (→ String)
  (let ((field (steps-from-hub land walkable?)))
    (string-join
     (map (lambda (front) (repr (array-ref field (cell-index front)))) (● land fronts))
     " ")))

;; Every nest can walk to the hub, and every crystal is on open ground the
;; hub can wire toward without crossing rock.
(define (playable? (land Land)) (→ Bool)
  (let ((walk (steps-from-hub land walkable?))
        (wire (steps-from-hub land (lambda (g) (match g ((Rock) #f) (_ #t))))))
    (and (every? (lambda (front) (>= (array-ref walk (cell-index front)) 0)) (● land fronts))
         (every? (lambda (site)
                   (and (= (ground-char (ground-at land (● site cell))) #\.)
                        (>= (array-ref wire (cell-index (● site cell))) 0)))
                 (● land sites)))))

(define (biome-count (lands (List Land)) (biome Biome)) (→ String)
  (string-append (biome-name biome)
                 " "
                 (repr (length (filter (lambda (land)
                                         (= (biome-name (● land biome))
                                            (biome-name biome)))
                                       lands)))))

(define (show-map (out Standard-Output) (land Land)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out
                               (string-append (biome-name (● land biome))
                                              ", seed "
                                              (repr (● land seed))
                                              ":")))
                (_ (result-for-each (lambda (y)
                                      (write-line out (map-row land y))) (iota map-size))))
    (write-line out
                (string-append "walking steps from the hub to each nest: " (nest-distances land)))))

(define (first-of (biome Biome) (seed I64)) (→ Land)
  (let ((land (new-land seed)))
    (if (= (biome-name (● land biome)) (biome-name biome))
        land
        (first-of biome (+ seed 1)))))

(define (check-paths) (→ Unit)
  (let* ((count (* map-size map-size))
         (open (array-generate count (lambda (i) (or (= i (- map-size 2)) (= i map-size)))))
         (corner (index-cell (- map-size 1))))
    (unless (null? (crossing-path open (Nil) corner)) (panic "a path needs a goal"))
    (let* ((first (distance-field open (list corner corner)))
           (second (distance-field open (list (index-cell 0) corner)))
           (empty (distance-field open (Nil))))
      (unless (and (= (array-ref first (- map-size 1)) 0) (= (array-ref first (- map-size 2)) 1)
                   (= (array-ref first map-size) -1) (= (array-ref second map-size) 1)
                   (= (array-ref empty 0) -1))
        (panic "distance fields lost a closed goal, crossed a row edge or shared their result")))
    (let ((all (distance-field open (Cons corner (map index-cell (iota count))))))
      (unless (array-fold (lambda (ok n) (and ok (= n 0))) #t all)
        (panic "the distance field lost a goal")))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (check-paths)
  (result-let* ((_ (result-for-each (lambda (seed)
                                      (describe out seed)) (list 1 2 3 4 5 6 7 8)))
                (_ (let ((lands (map (lambda (i) (new-land (+ i 1))) (iota 64))))
                     (result-let* ((_ (write-line out (string-append "biomes on seeds 1 to 64: "
                                                                     (string-join (map (lambda (b)
                                                                                         (biome-count
                                                                                          lands
                                                                                          b))
                                                                                       (list
                                                                                        (Meadow)
                                                                                        (Desert)
                                                                                        (Tundra)
                                                                                        (Archipelago)))
                                                                                  ", ")))))
                       (write-line out
                                   (string-append
                                    "seeds where a nest cannot walk in or a crystal cannot be wired: "
                                    (let ((broken
                                           (filter (lambda (land) (not (playable? land))) lands)))
                                      (if (null? broken)
                                          "none"
                                          (string-join
                                           (map (lambda (land) (repr (● land seed))) broken)
                                           " ")))))))) (_ (result-for-each (lambda (biome)
                                                                             (show-map out
                                                                                       (first-of
                                                                                        biome
                                                                                        1)))
                                                                           (list (Meadow)
                                                                                 (Desert)
                                                                                 (Tundra)
                                                                                 (Archipelago))))
                                           (_ (write-line out (string-append "line (0,0)-(3,1): "
                                                                             (string-join
                                                                              (map cell-text
                                                                                   (line-cells
                                                                                    (new Cell
                                                                                      (x 0)
                                                                                      (y 0))
                                                                                    (new Cell
                                                                                      (x 3)
                                                                                      (y 1))))
                                                                              " ")))))
    (write-line out (string-append "line (0,0)-(2,2): "
                                   (string-join (map cell-text
                                                     (line-cells
                                                      (new Cell (x 0) (y 0))
                                                      (new Cell (x 2) (y 2))))
                                                " ")))))
