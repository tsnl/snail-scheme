;; The hub works on as many orders as it has build slots, in the order
;; they were given. Rushing finishes work at once for four times the share
;; of its cost that remains, and cancelling returns the cost.
(import
 (snail core base)
 (snail core io)
 (apps siegework grid)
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

(define (owner-text (world World) (owner Owner)) (→ String)
  (match owner
    ((Of-Hub) "hub slot")
    ((Of-Building b)
     (string-append (kind-name (● b kind))
                    " "
                    (repr (● (● b cell) x))
                    ","
                    (repr (● (● b cell) y))))))

(define (task-text (world World) (task Task)) (→ String)
  (let ((work (● task work)))
    (string-append (owner-text world (● task owner))
                   " "
                   (repr (● work progress))
                   "/"
                   (repr (● work duration))
                   (if (● task active) " active" ""))))

(define (report (out Standard-Output) (world World)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (write-line out
              (string-append "tick " (repr (● world tick)) ", energy " (repr (● world energy))
                             ", slots " (repr (● (● world hub) slots)) ": "
                             (string-join (map (lambda (task) (task-text world task)) (tasks world))
                                          "; "))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ()
                     (define world (new-world 3))
                     (define world (order out world (Build (Pylon) (new Cell (x 39) (y 46)) #f)))
                     (define world
                       (order out world (Build (Extractor) (new Cell (x 39) (y 43)) #f)))
                     (define world (order out world (Upgrade (new Cell (x 39) (y 39)))))
                     (define world (order out world (Build (Pylon) (new Cell (x 39) (y 46)) #f)))
                     (define world (order out world (Build (Pylon) (new Cell (x 35) (y 39)) #f)))
                     (result-let* ((_ (report out world)))
                       (define world (run world 25))
                       (define world (order out world (Rush (new Cell (x 39) (y 39)))))
                       (result-let* ((_ (report out world)))
                         (define world (run world 25))
                         (result-let* ((_ (report out world)))
                           (define world (run world 450))
                           (define world
                             (order out world (Build (Pylon) (new Cell (x 35) (y 39)) #f)))
                           (define world
                             (order out world (Build (Pylon) (new Cell (x 39) (y 33)) #f)))
                           (result-let* ((_ (report out world)))
                             (define world (run world 10))
                             (define world (order out world (Rush (new Cell (x 35) (y 39)))))
                             (result-let* ((_ (report out world)))
                               (define world (order out world (Cancel (new Cell (x 39) (y 33)))))
                               (result-let* ((_ (report out world)))
                                 (define world
                                   (order out world (Build (Pylon) (new Cell (x 39) (y 33)) #t)))
                                 (report out world))))))))))
    (Ok (unit))))
