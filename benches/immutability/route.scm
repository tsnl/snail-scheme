;; A commute from the first cab stand to each of the sixteen dispatch
;; destinations and back. Hash the complete sequence of junctions.
(import
 (snail core base)
 (snail core io)
 (snail shell resource)
 (snail shell game)
 (apps last-mile assets)
 (apps last-mile district))

(immutable-data)

(define (path-hash (seed I64) (path (List I64))) (→ I64)
  (fold-left (lambda (hash node) (i64-and (+ (* hash 31) node) 2147483647)) seed path))

(define (routes (roads Roads) (home I64) (stops (List I64))) (→ I64)
  (fold-left (lambda (hash stop)
               (path-hash (path-hash hash (road-route roads home stop))
                          (road-route roads stop home)))
             1 stops))

(define (main (clock Host-Clock) (resources Host-Resources) (out Standard-Output))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (let* ((roads (read-roads (read-resource resources streets-model)))
         (home (nearest-road roads (● (stand 0) stop)))
         (stops (map (lambda (i) (nearest-road roads (● (stand (pickup-index i)) stop)))
                     (iota 16))))
    (let loop ((i 0))
      (if (= i 12) (Ok (unit))
          (let* ((start (monotonic-nanoseconds clock)) (hash (routes roads home stops))
                 (elapsed (- (monotonic-nanoseconds clock) start)))
            (result-let* ((_ (write-line out (string-append (repr elapsed) " " (repr hash)))))
              (loop (+ i 1))))))))
