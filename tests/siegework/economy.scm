;; A scripted colony on seed 3, a meadow: an extractor on the starter crystal, ready
;; at once as every colony's first is, then its upgrade and a scavenged
;; pylon. Energy always equals the starting
;; energy plus what was produced minus what was spent, net of refunds.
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

(define (order (world World) (action Action)) (→ World)
  (match (act world action)
    ((Ok world) world)
    ((Err rejection) (panic (rejection-text rejection)))))

(define (report (out Standard-Output) (world World)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((ledger (● world ledger)))
    (write-line out (string-join (list (string-append "tick " (repr (● world tick)))
                                       (string-append "energy " (repr (● world energy)))
                                       (string-append "produced " (repr (● ledger produced)))
                                       (string-append "spent " (repr (● ledger spent)))
                                       (string-append "balanced "
                                                      (repr (= (● world energy)
                                                               (- (+ starting-energy
                                                                     (● ledger produced))
                                                                  (● ledger spent))))))
                                 ", "))))

(define (reserve (world World) (cell Cell)) (→ I64)
  (match (crystal-at world cell)
    ((Some crystal) (● crystal reserve))
    ((None) 0)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ()
                     (define world (new-world 3))
                     (define starter (● (● world land) starter))
                     (result-let* ((_ (report out world))
                                   (_ (write-line out
                                                  (string-append
                                                   "advancing before the first order changes nothing: "
                                                   (repr (= (● (run world 50) tick) 0))))))
                       (define world (order world (Build (Extractor) starter #f)))
                       (result-let* ((_ (write-line out
                                                    (string-append
                                                     "the first extractor is ready at once: "
                                                     (repr (match (building-at world starter)
                                                             ((Some b) (built? b))
                                                             ((None) #f)))))))
                         (define world (run world 100))
                         (result-let* ((_ (report out world))
                                       (_ (write-line out
                                                      (string-append "starter reserve "
                                                                     (repr
                                                                      (reserve world starter))))))
                           (define world (order world (Upgrade starter)))
                           (define world (run world 100))
                           (result-let* ((_ (report out world)))
                             (define world (run world 100))
                             (result-let* ((_ (report out world)))
                               (define world
                                 (order world (Build (Pylon) (new Cell (x 39) (y 46)) #f)))
                               (define world (run world 60))
                               (result-let* ((_ (report out world)))
                                 (define world (order world (Scavenge (new Cell (x 39) (y 46)))))
                                 (result-let* ((_ (report out world))
                                               (_ (write-line out
                                                              (string-append "buildings "
                                                                             (repr (length (● world
                                                                                              buildings)))))))
                                   (define damaged
                                     (World-hub-set world (Hub-health-set (● world hub) 421)))
                                   (define repaired (order damaged (Repair)))
                                   (write-line out
                                               (string-append "repair restores the hub from 421 to "
                                                              (repr (● (● repaired hub) health))
                                                              " for "
                                                              (repr (- (● damaged energy)
                                                                       (● repaired energy)))
                                                              " energy"))))))))))))
    (Ok (unit))))
