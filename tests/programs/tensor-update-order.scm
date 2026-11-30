;; An update's map runs after every node reading its param, so it writes
;; the param in place: here q's update reads p, and the toposort placed it
;; after p's update, which then took a buffer of its own and a copy into p
;; after every node. Both now write in place: two dispatches, and no
;; scratch.
(import
 (snail core base)
 (snail core io)
 (only (snail shell gpu) with-recorded-gpu)
 (only (snail shell tensor) Float param scalar)
 (snail shell tensor lower))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (let* ((p (param "p" (list 4) (Float)))
         (q (param "q" (list 4) (Float)))
         (program (● (with-recorded-gpu
                      (lambda (gpu)
                        (lower gpu "order" (Nil)
                               (list (Pair p (* p (scalar 2.0)))
                                     (Pair q (+ q p))))))
                     first)))
    (write-line out (string-append (repr (length (● program steps)))
                                   " steps; made: "
                                   (string-join
                                    (map (lambda (m) (● m first)) (program-memory program))
                                    ", ")))))
