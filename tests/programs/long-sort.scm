(import
 (snail core base)
 (snail core io))

(record Ranked
  ((key I64)
   (index I64)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ((sorted (list-sort < (reverse (iota 30000)))))
                     (result-let* ((_ (write-line out (repr (length sorted))))
                                   (_ (write-line out (repr (fold-left + 0 sorted)))))
                       (write-line out (repr (list-ref sorted 29999))))))
                (_ (let ((sorted (list-sort (lambda (a b) (< (● a key) (● b key)))
                                            (list (new Ranked (key 1) (index 0))
                                                  (new Ranked (key 0) (index 1))
                                                  (new Ranked (key 1) (index 2))
                                                  (new Ranked (key 0) (index 3))))))
                     (write-line out
                                 (string-join (map (lambda (item) (repr (● item index))) sorted)
                                              ",")))))
    (Ok (unit))))
