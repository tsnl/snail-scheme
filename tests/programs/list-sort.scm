(import
 (snail core base)
 (snail core io))

;; Equal keys keep the payloads' input order; sorting leaves the input intact.
(define (entries) (→ (List (Pair I64 String)))
  (list (new Pair (first 2) (second "a"))
        (new Pair (first 1) (second "b"))
        (new Pair (first 2) (second "c"))
        (new Pair (first 1) (second "d"))
        (new Pair (first 2) (second "e"))))

;; A permutation exercises the halves and merges beyond a few elements.

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (define shuffled (→ (List I64)) (map (lambda (index) (remainder (* index 97) 257)) (iota 257)))
  (result-let* ((_ (write-line out (repr (ann (list-sort < (Nil)) (List I64)))))
                (_ (write-line out (repr (list-sort < (list 42)))))
                (_ (write-line out (repr (list-sort > (list 1 3 2 3 0)))))
                (_ (write-line out
                               (repr (map (lambda (record) (● record second))
                                          (list-sort (lambda (a b) (< (● a first) (● b first)))
                                                     (entries))))))
                (_ (write-line out (repr (map (lambda (record) (● record second)) (entries))))))
    (write-line out
                (show (string=? (repr (list-sort < shuffled)) (repr (iota 257)))))))
