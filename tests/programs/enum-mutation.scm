(import
 (snail core base)
 (snail core io))

(legacy-mutation)

(record Radius
  ((value I64)))
(enum Shape (Circle ((radius Radius))) (Empty))
(record Link-Data
  ((value I64)
   (next (Option Chain))))
(enum Chain (Link ((data Link-Data))) (End))

(define (cycle) (→ Chain)
  (let* ((data (new Link-Data (value 3) (next (None)))) (link (Link data)))
    (set! (● data next) (Some link))
    link))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let* ((circle (Circle (new Radius (value 4)))) (alias circle))
                     (match alias
                       ((Circle radius) (set! (● radius value) 9))
                       ((Empty) (panic "empty shape")))
                     (result-let* ((_ (match circle
                                        ((Circle radius)
                                         (result-let* ((_ (write-line out (repr (● radius value))))
                                                       (_ (write-line out (repr (● radius value)))))
                                           (set! (● radius value) 12)
                                           (Ok (unit))))
                                        ((Empty) (panic "empty shape") (Ok (unit))))))
                       (match alias
                         ((Circle radius) (write-line out (repr (● radius value))))
                         ((Empty) (panic "empty shape") (Ok (unit)))))))
                (_ (match (cycle)
                     ((Link first)
                      (set! (● first value) 21)
                      (result-let* ((_ (match (● first next)
                                         ((Some (Link same)) (write-line out (repr (● same value))))
                                         (_ (panic "missing cycle") (Ok (unit))))))
                        (match (cycle)
                          ((Link second) (write-line out (repr (● second value))))
                          ((End) (panic "empty chain") (Ok (unit))))))
                     ((End) (panic "empty chain") (Ok (unit))))))
    (Ok (unit))))
