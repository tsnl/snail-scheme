;; A colony rebuilt from its seed and journal is the colony that was
;; played. A defended game on seed 3 is played through `command`, which
;; journals each accepted order; replaying the journal must reproduce the
;; world exactly, even with a rejected order slipped in, and the journal
;; must survive its wire encoding.
(import
 (snail core base)
 (snail core io)
 (snail shell wire)
 (apps siegework grid)
 (only (apps siegework terrain))
 (apps siegework world)
 (apps siegework colony)
 (apps siegework simulation))

;; A game in progress: the world and its journal, newest entry first.
(record Played
  ((world World)
   (journal (List Entry))))

(define (give (played Played) (action Action)) (→ Played)
  (match (command (● played world) action)
    ((Ok (Pair world entry)) (new Played (world world) (journal (Cons entry (● played journal)))))
    ((Err _) played)))

(define (run (played Played) (ticks I64)) (→ Played)
  (if (= ticks 0)
      played
      (run (Played-world-set played (advance (● played world))) (- ticks 1))))

(define (offset (world World) (dx I64) (dy I64)) (→ Cell)
  (let ((hub (● (● world hub) cell)))
    (new Cell (x (+ (● hub x) dx)) (y (+ (● hub y) dy)))))

(define (reinforce (played Played)) (→ Played)
  (let ((world (● played world)))
    (give (fold-left (lambda (played d)
                       (give played
                             (Build (Turret) (offset world (● d first) (● d second)) #f)))
                     played
                     (list (Pair -2 0)
                           (Pair 0 2)
                           (Pair 2 0)
                           (Pair 0 -2)
                           (Pair -2 2)
                           (Pair 2 -2)))
          (Upgrade (offset world 0 0)))))

(define (play (played Played) (rounds I64)) (→ Played)
  (if (= rounds 0) played (play (run (reinforce played) 100) (- rounds 1))))

;; Everything the rules decide, as text.
(define (fingerprint (world World)) (→ String)
  (string-join (list (repr (● world tick))
                     (repr (● world energy))
                     (repr (● (● world ledger) produced))
                     (repr (● (● world ledger) spent))
                     (repr (● (● world ledger) kills))
                     (repr (● (● world hub) health))
                     (repr (● (● world hub) slots))
                     (string-join (map building-text (● world buildings)) ",")
                     (string-join (map (lambda (e)
                                         (string-append (repr (● e id))
                                                        "@"
                                                        (cell-text (● e cell))
                                                        ":"
                                                        (repr (● e health))))
                                       (● world enemies))
                                  ",")
                     (string-join (map (lambda (n) (repr (● n health))) (● world nests)) ",")
                     (string-join
                      (map (lambda (c) (repr (● c reserve))) (● world crystals))
                      ","))
               " "))

(define (building-text (b Building)) (→ String)
  (string-append (repr (● b id))
                 (kind-name (● b kind))
                 (cell-text (● b cell))
                 "L"
                 (repr (● b level))
                 "H"
                 (repr (● b health))
                 (match (● b work)
                   ((Some work) (string-append "W" (repr (● work progress))))
                   ((None) ""))))

(define (cell-text (cell Cell)) (→ String)
  (string-append (repr (● cell x)) "." (repr (● cell y))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (let ()
                     (define start (new Played (world (new-world 3)) (journal (Nil))))
                     (define start
                       (give start (Build (Extractor) (● (● (● start world) land) starter) #f)))
                     (define played (play start 20))
                     (define world (● played world))
                     (define journal (reverse (● played journal)))
                     (result-let* ((_ (write-line out (string-append "played to tick "
                                                                     (repr (● world tick))
                                                                     " with "
                                                                     (repr (length journal))
                                                                     " orders, "
                                                                     (repr
                                                                      (length (● world buildings)))
                                                                     " buildings and "
                                                                     (repr
                                                                      (● (● world ledger) kills))
                                                                     " kills")))
                                   (_ (write-line out (string-append "replay matches: "
                                                                     (repr (string=?
                                                                            (fingerprint
                                                                             (● (replay 3
                                                                                        journal
                                                                                        (● world
                                                                                           tick))
                                                                                first))
                                                                            (fingerprint
                                                                             world)))))))
                       (define stray
                         (Cons (new Entry (tick 0) (action (Build (Turret) (offset world 1 1) #f)))
                               journal))
                       (result-let* ((_ (write-line out
                                                    (string-append
                                                     "replay skipping a rejected order matches: "
                                                     (repr (string=?
                                                            (fingerprint
                                                             (● (replay 3 stray (● world tick))
                                                                first))
                                                            (fingerprint world))))))
                                     (_ (write-line out
                                                    (string-append "and drops it from the journal: "
                                                                   (repr (= (length (● (replay 3
                                                                                               stray
                                                                                               (●
                                                                                                world
                                                                                                tick))
                                                                                       second))
                                                                            (length journal)))))))
                         (define bytes (serialize journal))
                         (define decoded (ann (deserialize bytes) (List Entry)))
                         (result-let* ((_ (write-line out (string-append "decoded journal matches: "
                                                                         (repr (string=?
                                                                                (fingerprint
                                                                                 (● (replay 3
                                                                                            decoded
                                                                                            (● world
                                                                                               tick))
                                                                                    first))
                                                                                (fingerprint
                                                                                 world)))))))
                           (write-line out
                                       (string-append "journal of "
                                                      (repr (array-length bytes))
                                                      " bytes"))))))))
    (Ok (unit))))
