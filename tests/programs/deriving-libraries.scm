;; Two libraries derive Serialize and Deserialize, importing only the
;; wire's deriving macros, and the program imports the wire after them.
;; Each library's instances are its own items, and a route round-trips
;; through the wire.
(import
 (snail core base)
 (snail core io)
 (sample shape)
 (sample route)
 (snail shell wire))

(define (route)
  (→ Route)
  (new Route
    (stops (list (new Stop (label "dock") (shape (Square 3)))
                 (new Stop (label "yard") (shape (Rectangle 2 5)))))
    (length 7)))

(define (copy) (→ Route) (! Suspend) (ann (deserialize (serialize (route))) Route))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (result-for-each (lambda (stop)
                                      (result-let* ((_ (write-string out (● stop label)))
                                                    (_ (write-string out " "))
                                                    (_ (write out (shape-area (● stop shape)))))
                                        (newline out))) (● (copy) stops)))
                (_ (write out (● (copy) length))))
    (newline out)))
