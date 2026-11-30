;; The colony's rules: the orders a player can give, the work that raises
;; sites and buildings while they hold a hub slot, and the extractors that
;; turn crystal into energy.
;;
;; `act` is the only way an order changes the world. It either rejects the
;; order with the reason, leaving the world as it was, or returns the world
;; with the order applied and paid for.
(define-library (apps siegework colony)
  (export
   Action
   Build
   Upgrade
   Rush
   Cancel
   Scavenge
   Repair
   Resign
   Rejection
   rejection-text
   later?
   repair-price
   act
   check
   Task
   Owner
   Of-Hub
   Of-Building
   tasks
   work
   produce)
  (import
   (snail core base)
   (snail shell wire)
   (apps siegework grid)
   (apps siegework terrain)
   (apps siegework world))
  (begin

    ;; ---- Orders ----

    ;; Orders name cells rather than ids, so a journal of them still means
    ;; the same places when it is replayed under changed rules.
    (enum Action
      (Build ((kind Kind) (cell Cell) (rush Bool)))
      (Upgrade ((cell Cell)))
      (Rush ((cell Cell)))
      (Cancel ((cell Cell)))
      (Scavenge ((cell Cell)))
      (Repair)
      (Resign)
      (deriving Serialize Deserialize))

    (enum Rejection
      (Finished)
      (Not-Started)
      (Outside-Map)
      (Unseen)
      (Not-Open)
      (Occupied)
      (Needs-Crystal)
      (Crystal-Site)
      (Depleted)
      (Out-Of-Reach)
      (Cannot-Afford)
      (Nothing-There)
      (Hub-Only)
      (Unfinished)
      (Busy)
      (Idle)
      (Maximum-Level)
      (Full-Health))

    (define (rejection-text (rejection Rejection)) (→ String)
      (match rejection
        ((Finished) "The game is over.")
        ((Not-Started) "Start with an extractor on a crystal.")
        ((Outside-Map) "That is outside the map.")
        ((Unseen) "Nothing powered can see there.")
        ((Not-Open) "Only open ground can be built on.")
        ((Occupied) "Something is already there.")
        ((Needs-Crystal) "Extractors go on crystals.")
        ((Crystal-Site) "Crystals take only extractors.")
        ((Depleted) "That crystal is exhausted.")
        ((Out-Of-Reach) "No powered building can wire to it.")
        ((Cannot-Afford) "Not enough energy.")
        ((Nothing-There) "There is nothing to change there.")
        ((Hub-Only) "The hub cannot be scavenged.")
        ((Unfinished) "Finish building it first.")
        ((Busy) "It is already working.")
        ((Idle) "There is no work to change.")
        ((Maximum-Level) "It is fully upgraded.")
        ((Full-Health) "The hub is undamaged.")))

    ;; Whether an order refused for this reason may still succeed on the same
    ;; cell once energy, work in progress or the network catch up, rather
    ;; than never applying there.
    (define (later? (rejection Rejection)) (→ Bool)
      (match rejection
        ((Not-Started) #t)
        ((Unseen) #t)
        ((Out-Of-Reach) #t)
        ((Cannot-Afford) #t)
        ((Unfinished) #t)
        ((Busy) #t)
        (_ #f)))

    ;; Checks the order, then applies it. Every order needs a game in play.
    ;; Until the first extractor is ordered, an order that would otherwise
    ;; be accepted waits, so its rejection still tells whether it could
    ;; apply here at all.
    (define (act (world World) (action Action)) (→ (Result World Rejection))
      (if (playing? world)
          (match (apply-order world action)
            ((Ok next)
             (if (or (● world started) (opening-order? action)) (Ok next) (Err (Not-Started))))
            ((Err rejection) (Err rejection)))
          (Err (Finished))))

    (define (apply-order (world World) (action Action)) (→ (Result World Rejection))
      (match action
        ((Build kind cell rush) (build world kind cell rush))
        ((Upgrade cell) (with-owner world cell upgrade))
        ((Rush cell) (with-owner world cell rush))
        ((Cancel cell) (with-owner world cell cancel))
        ((Scavenge cell) (with-owner world cell scavenge))
        ((Repair) (repair world))
        ((Resign) (Ok (uncover (World-outcome-set world (Resigned)))))))

    (define (opening-order? (action Action)) (→ Bool)
      (match action
        ((Build (Extractor) _ _) #t)
        ((Resign) #t)
        (_ #f)))

    ;; Why an order would be rejected, if it would.
    (define (check (world World) (action Action)) (→ (Option Rejection))
      (match (act world action)
        ((Ok _) (None))
        ((Err rejection) (Some rejection))))

    (define (pay (world World) (price I64) (apply (Fn World → World)))
      (→ (Result World Rejection))
      (if (< (● world energy) price) (Err (Cannot-Afford)) (Ok (apply (spend world price)))))

    ;; ---- Building ----

    ;; A site needs visible open ground that nothing occupies, a crystal exactly
    ;; when it is an extractor, and a powered building that can wire to it.
    (define (build (world World) (kind Kind) (cell Cell) (rush Bool)) (→ (Result World Rejection))
      (let ((extractor? (match kind ((Extractor) #t) (_ #f))) (crystal (crystal-at world cell)))
        (cond ((not (in-bounds? cell)) (Err (Outside-Map)))
              ((not (visible? world cell)) (Err (Unseen)))
              ((match (ground-at (● world land) cell) ((Open) #f) (_ #t)) (Err (Not-Open)))
              ((occupied? world cell) (Err (Occupied)))
              ((and extractor? (null-option? crystal)) (Err (Needs-Crystal)))
              ((and (not extractor?) (not (null-option? crystal))) (Err (Crystal-Site)))
              ((and extractor? (exhausted? crystal)) (Err (Depleted)))
              ((not (in-reach? world kind cell)) (Err (Out-Of-Reach)))
              (else (place world kind cell (and rush (● world started)))))))

    ;; The colony's first extractor is ready at once, so a new game starts
    ;; producing; a rushed order is ready at once for five times its cost;
    ;; any other joins the queue.
    (define (place (world World) (kind Kind) (cell Cell) (rush Bool)) (→ (Result World Rejection))
      (let* ((work (new-work world (raise-cost kind 0) (raise-duration kind 0)))
             (ready (or rush (not (● world started)))))
        (pay world
             (+ (● work cost) (if rush (rush-price work) 0))
             (lambda (world) (place-site world kind cell work ready)))))

    (define (occupied? (world World) (cell Cell)) (→ Bool)
      (or (hub-cell? (● world hub) cell)
          (not (null-option? (building-at world cell)))
          (match (nest-at world cell)
            ((Some nest) (> (● nest health) 0))
            ((None) #f))))

    (define (null-option? (option (Option T))) (→ Bool) (∀ (T))
      (match option
        ((Some _) #f)
        ((None) #t)))

    (define (exhausted? (crystal (Option Crystal))) (→ Bool)
      (match crystal
        ((Some crystal) (= (● crystal reserve) 0))
        ((None) #t)))

    ;; Whether a powered building could wire to a new `kind` at `cell`.
    (define (in-reach? (world World) (kind Kind) (cell Cell)) (→ Bool)
      (any? (lambda (node)
              (wire-reaches? world (● node cell) (● node reach) cell (kind-reach kind 1)))
            (● (● world network) powered)))

    ;; New work joins the end of the queue.
    (define (new-work (world World) (cost I64) (duration I64)) (→ Work)
      (new Work (order (● world next-order)) (cost cost) (duration duration) (progress 0)))

    (define (place-site (world World) (kind Kind) (cell Cell) (work Work) (ready Bool)) (→ World)
      (match (fresh-id world)
        ((Pair id world)
         (if ready
             (rewire (World-started-set (add-building world
                                                      (new Building (id id)
                                                           (kind kind)
                                                           (cell cell)
                                                           (level 1)
                                                           (health (kind-health kind))
                                                           (work (None))
                                                           (aim (None))))
                                        #t))
             (structures-changed (World-next-order-set (add-building world
                                                                     (new Building (id id)
                                                                          (kind kind)
                                                                          (cell cell)
                                                                          (level 0)
                                                                          (health
                                                                           (kind-health kind))
                                                                          (work (Some work))
                                                                          (aim (None))))
                                                       (+ (● world next-order) 1)))))))

    (define (add-building (world World) (building Building)) (→ World)
      (World-buildings-set world (append (● world buildings) (list building))))

    ;; ---- Owners ----

    ;; What an order or a work belongs to: the hub, or a building as found in
    ;; the current world. Upgrades, rushes, cancellations and scavenging name
    ;; any cell of the hub or of a building.
    (enum Owner
      (Of-Hub)
      (Of-Building ((building Building))))

    (define (with-owner (world World)
                        (cell Cell)
                        (order (Fn World Owner → (Result World Rejection))))
      (→ (Result World Rejection))
      (cond ((hub-cell? (● world hub) cell) (order world (Of-Hub)))
            (else (match (building-at world cell)
                    ((Some b) (order world (Of-Building b)))
                    ((None) (Err (Nothing-There)))))))

    (define (owner-work (world World) (owner Owner)) (→ (Option Work))
      (match owner
        ((Of-Hub) (● (● world hub) work))
        ((Of-Building b) (● b work))))

    (define (set-owner-work (world World) (owner Owner) (work (Option Work))) (→ World)
      (match owner
        ((Of-Hub) (World-hub-set world (Hub-work-set (● world hub) work)))
        ((Of-Building b) (put-building world (Building-work-set b work)))))

    ;; ---- Upgrades ----

    ;; The hub's upgrade adds a build slot; a building's adds a level.
    (define (upgrade (world World) (owner Owner)) (→ (Result World Rejection))
      (match (upgrade-work world owner)
        ((Ok work)
         (pay world
              (● work cost)
              (lambda (world) (structures-changed (set-owner-work world owner (Some work))))))
        ((Err rejection) (Err rejection))))

    (define (upgrade-work (world World) (owner Owner)) (→ (Result Work Rejection))
      (match owner
        ((Of-Hub) (let ((slots (● (● world hub) slots)))
                    (cond ((not (null-option? (● (● world hub) work))) (Err (Busy)))
                          ((>= slots maximum-slots) (Err (Maximum-Level)))
                          (else (Ok (new-work world (slot-cost slots) (slot-duration slots)))))))
        ((Of-Building b) (let ((level (● b level)) (kind (● b kind)))
                           (cond ((not (built? b)) (Err (Unfinished)))
                                 ((not (null-option? (● b work))) (Err (Busy)))
                                 ((>= level maximum-level) (Err (Maximum-Level)))
                                 (else (Ok (new-work world
                                                     (raise-cost kind level)
                                                     (raise-duration kind level)))))))))

    ;; ---- Rushing and cancelling ----

    (define (rush (world World) (owner Owner)) (→ (Result World Rejection))
      (match (owner-work world owner)
        ((Some work) (pay world (rush-price work) (lambda (world) (finish world owner))))
        ((None) (Err (Idle)))))

    ;; Cancelling a site removes it; cancelling an upgrade leaves the building
    ;; at its level.
    (define (cancel (world World) (owner Owner)) (→ (Result World Rejection))
      (match (owner-work world owner)
        ((Some work)
         (Ok (structures-changed (drop-work (spend world (- 0 (work-refund work))) owner))))
        ((None) (Err (Idle)))))

    (define (drop-work (world World) (owner Owner)) (→ World)
      (match owner
        ((Of-Building b)
         (if (built? b)
             (set-owner-work world owner (None))
             (remove-building world (● b id))))
        ((Of-Hub) (set-owner-work world owner (None)))))

    ;; ---- Scavenging and repair ----

    ;; Scavenging removes an idle building and returns a fifth of everything
    ;; paid for its levels.
    (define (scavenge (world World) (owner Owner)) (→ (Result World Rejection))
      (match owner
        ((Of-Hub) (Err (Hub-Only)))
        ((Of-Building b) (cond ((not (built? b)) (Err (Unfinished)))
                               ((not (null-option? (● b work))) (Err (Busy)))
                               (else
                                (Ok (remove-building (spend world (- 0 (quotient (invested b) 5)))
                                                     (● b id))))))))

    ;; Repair restores the hub to full health, at one energy for each two
    ;; health it lacks.
    (define (repair (world World)) (→ (Result World Rejection))
      (let* ((hub (● world hub)) (missing (- hub-health (● hub health))))
        (if (= missing 0)
            (Err (Full-Health))
            (pay world
                 (repair-price hub)
                 (lambda (world) (World-hub-set world (Hub-health-set hub hub-health)))))))

    (define (repair-price (hub Hub)) (→ I64)
      (quotient (+ (- hub-health (● hub health)) 1) 2))

    ;; ---- Work ----

    ;; Each queued work with its owner, whether the owner is powered, and
    ;; whether the work holds a slot.
    (record Task
      ((owner Owner)
       (work Work)
       (supplied Bool)
       (active Bool)))

    ;; Works in the order they were given. The first ones whose owner is
    ;; powered hold the hub's slots; a site counts as powered when a powered
    ;; building can wire to it. An unpowered work keeps its progress and
    ;; leaves its slot to the next. A work changes only its own owner, so
    ;; the owners found here stay current while the works progress.
    (define (tasks (world World)) (→ (List Task))
      (let loop ((pending (queued world)) (free (● (● world hub) slots)) (listed (Nil)))
        (match pending
          ((Nil) (reverse listed))
          ((Cons (Pair owner work) rest)
           (let* ((supplied (supplied? world owner)) (active (and (> free 0) supplied)))
             (loop rest
                   (if active (- free 1) free)
                   (Cons (new Task (owner owner) (work work) (supplied supplied) (active active))
                         listed)))))))

    (define (queued (world World)) (→ (List (Pair Owner Work)))
      (insertion-sort (lambda (a b) (< (● (● a second) order) (● (● b second) order)))
                      (append (match (● (● world hub) work)
                                ((Some work) (list (new Pair (first (Of-Hub)) (second work))))
                                ((None) (Nil)))
                              (filter-map (lambda (b)
                                            (match (● b work)
                                              ((Some work)
                                               (Some
                                                (new Pair (first (Of-Building b)) (second work))))
                                              ((None) (None))))
                                          (● world buildings)))))

    (define (supplied? (world World) (owner Owner)) (→ Bool)
      (match owner
        ((Of-Hub) #t)
        ((Of-Building b)
         (if (built? b)
             (powered? world (● b id))
             (in-reach? world (● b kind) (● b cell))))))

    ;; Active works progress, and finished ones raise their owner.
    (define (work (world World)) (→ World)
      (fold-left (lambda (world task) (if (● task active) (progress world task) world))
                 world
                 (tasks world)))

    (define (progress (world World) (task Task)) (→ World)
      (let ((work (Work-progress-set (● task work) (+ (● (● task work) progress) 1))))
        (if (> (remaining-work work) 0)
            (set-owner-work world (● task owner) (Some work))
            (finish world (● task owner)))))

    ;; Finished work raises its owner: the hub gains a build slot, and a
    ;; building a level and its full health.
    (define (finish (world World) (owner Owner)) (→ World)
      (match owner
        ((Of-Hub)
         (let ((hub (● world hub)))
           (World-hub-set world (Hub-work-set (Hub-slots-set hub (+ (● hub slots) 1)) (None)))))
        ((Of-Building b)
         (rewire (put-building world
                               (Building-health-set
                                (Building-work-set (Building-level-set b (+ (● b level) 1))
                                                   (None))
                                (kind-health (● b kind))))))))

    ;; ---- Production ----

    ;; Every second each powered extractor draws its crystal's rate for each
    ;; of its levels, until the reserve runs out.
    (define (produce (world World)) (→ World)
      (if (= (remainder (● world tick) 10) 0)
          (fold-left extract
                     world
                     (filter
                      (lambda (b) (and (built? b) (extractor? b) (powered? world (● b id))))
                      (● world buildings)))
          world))

    (define (extractor? (building Building)) (→ Bool)
      (match (● building kind)
        ((Extractor) #t)
        (_ #f)))

    (define (extract (world World) (extractor Building)) (→ World)
      (match (crystal-at world (● extractor cell))
        ((Some crystal)
         (let ((amount (min (● crystal reserve)
                            (* (● crystal rate) (● extractor level)))))
           (earn
            (put-crystal world (Crystal-reserve-set crystal (- (● crystal reserve) amount)))
            amount)))
        ((None) world)))

    ;; ---- Lists ----

    (define (filter-map (f (Fn A → (Option B))) (items (List A))) (→ (List B)) (∀ (A B))
      (fold-right
       (lambda (item kept) (match (f item) ((Some value) (Cons value kept)) ((None) kept)))
       (Nil)
       items))

    ;; Stable, for the handful of queued works.
    (define (insertion-sort (before? (Fn T T → Bool)) (items (List T)))
      (→ (List T))
      (∀ (T))
      (fold-left (lambda (sorted item) (insert before? item sorted)) (Nil) items))

    (define (insert (before? (Fn T T → Bool)) (item T) (sorted (List T)))
      (→ (List T))
      (∀ (T))
      (match sorted
        ((Nil) (list item))
        ((Cons first rest)
         (if (before? item first) (Cons item sorted) (Cons first (insert before? item rest))))))

    ))
