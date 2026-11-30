;; Power on seed 3, a meadow. The crystal west across the lake is out of
;; the hub's reach, so its extractor is wired through a pylon; wires cross
;; water. Scavenging that pylon cuts the
;; extractor off: it stops yielding and stops lighting the map. Building the
;; pylon again restores both. Wires run along the shortest links that
;; connect everything, so a second pylon nearer the extractor takes over
;; its wire, and scavenging that one rewires the extractor through the
;; first.
(import
 (snail core base)
 (snail core io)
 (apps siegework grid)
 (only (apps siegework terrain))
 (apps siegework world)
 (apps siegework colony)
 (apps siegework simulation))

(define (run (world World) (ticks I64)) (→ World)
  (if (= ticks 0) world (run (advance world) (- ticks 1))))

(define (order (out Standard-Output) (world World) (action Action)) (→ World) (! IO Suspend)
  (match (act world action)
    ((Ok world) world)
    ((Err rejection)
     (begin
       (ok-or-panic (write-line out (string-append "rejected: " (rejection-text rejection))))
       world))))

(define (visible-count (world World)) (→ I64)
  (array-fold (lambda (n seen) (if seen (+ n 1) n)) 0 (● world visible)))

(define (wire-text (wire Wire)) (→ String)
  (string-append (cell-text (● (● wire from) cell))
                 "-"
                 (cell-text (● (● wire to) cell))))

(define (cell-text (cell Cell)) (→ String)
  (string-append (repr (● cell x)) "," (repr (● cell y))))

(define (report-wires (out Standard-Output) (world World)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (write-line out (string-append "wires "
                                 (string-join (map wire-text (● (● world network) wires))
                                              " "))))

(define (report (out Standard-Output) (world World)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (write-line out (string-append "tick "
                                 (repr (● world tick))
                                 ", produced "
                                 (repr (● (● world ledger) produced))
                                 ", wires " (repr (length (● (● world network) wires)))
                                 ", visible " (repr (visible-count world)) ": "
                                 (string-join (map (lambda (b)
                                                     (string-append (kind-name (● b kind))
                                                                    " "
                                                                    (repr (● (● b cell) x))
                                                                    ","
                                                                    (repr (● (● b cell) y))
                                                                    (cond
                                                                     ((not (built? b))
                                                                      " unfinished")
                                                                     ((powered? world (● b id))
                                                                      " powered")
                                                                     (else " unpowered"))))
                                                   (● world buildings))
                                              "; "))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ()
                     (define west (new Cell (x 30) (y 35)))
                     (define relay (new Cell (x 30) (y 39)))
                     (define world (new-world 3))
                     (define world (order out world (Build (Extractor) west #f)))
                     (define world
                       (order out world (Build (Extractor) (● (● world land) starter) #f)))
                     (define world (order out world (Build (Pylon) relay #f)))
                     (define world (run world 250))
                     (define world (order out world (Build (Extractor) west #f)))
                     (define world (run world 150))
                     (result-let* ((_ (report out world)))
                       (define world (run world 50))
                       (result-let* ((_ (report out world)))
                         (define world (order out world (Scavenge relay)))
                         (result-let* ((_ (report out world)))
                           (define world (run world 50))
                           (result-let* ((_ (report out world)))
                             (define world (order out world (Build (Pylon) relay #t)))
                             (define world (run world 50))
                             (result-let* ((_ (report out world)))
                               (define world (run world 50))
                               (result-let* ((_ (report out world))
                                             (_ (report-wires out world)))
                                 (define world
                                   (run
                                    (order out world (Build (Pylon) (new Cell (x 29) (y 36)) #f))
                                    30))
                                 (result-let* ((_ (report-wires out world)))
                                   (define world
                                     (order out world (Scavenge (new Cell (x 29) (y 36)))))
                                   (result-let* ((_ (report out world)))
                                     (report-wires out world))))))))))))
    (Ok (unit))))
