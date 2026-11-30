;; Each workload returns a checksum of the state it built. Time only the
;; kernel, warm the same Wasm instance, and print every measured sample.
(import
 (snail core base)
 (snail core io)
 (snail core table))

(record Meter
  ((distance I64)
   (trips I64)
   (cents I64)))

(define (settlements (count I64)) (→ I64)
  (let loop ((i 0) (m (new Meter (distance 0) (trips 0) (cents 0))))
    (if (= i count) (+ (● m distance) (+ (● m trips) (● m cents)))
        (let ((d (i64-and i 255)))
          (loop (+ i 1)
                (new Meter (distance (+ (● m distance) d)) (trips (+ (● m trips) 1))
                     (cents (+ (● m cents) (+ 400 (* 50 (quotient d 16)))))))))))

;; Compare the same dense workload on a flat persistent array and a trie.
(define (histogram (count I64)) (→ I64)
  (let loop ((i 0) (bins (make-array 1024 0)) (sum 0))
    (if (= i count) (+ sum (array-ref bins 17))
        (let* ((slot (i64-and (* 257 i) 1023)) (n (+ (array-ref bins slot) 1)))
          (loop (+ i 1) (array-set bins slot n) (+ sum n))))))

(define (trie-histogram (count I64)) (→ I64)
  (let loop ((i 0) (bins (empty-int-table)) (sum 0))
    (if (= i count) (+ sum (get-count bins 17))
        (let* ((slot (i64-and (* 257 i) 1023)) (n (+ (get-count bins slot) 1)))
          (loop (+ i 1) (int-table-set bins slot n) (+ sum n))))))

;; Both versions of the compiler already use a persistent integer trie.
;; Retaining an old root makes an unsound reuse visible in the checksum.
(define (get-count (table (Int-Table I64)) (key I64)) (→ I64)
  (match (int-table-ref table key) ((Some n) n) (_ 0)))

(define (versions (count I64)) (→ I64)
  (let loop ((i 0) (table (empty-int-table)) (saved (empty-int-table)) (sum 0))
    (if (= i count) (+ sum (get-count saved 17))
        (let* ((key (i64-and (* 257 i) 2047))
               (next (int-table-set table key (+ 1 (get-count table key)))))
          (loop (+ i 1) next (if (= (i64-and i 8191) 0) table saved)
                (+ sum (get-count saved key)))))))

(define (sample (clock Host-Clock) (out Standard-Output) (name String)
                (run (Fn I64 → I64)) (count I64))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (let loop ((i 0))
    (if (= i 12) (Ok (unit))
        (let* ((start (monotonic-nanoseconds clock)) (answer (run count))
               (ns (- (monotonic-nanoseconds clock) start)))
          (result-let* ((_ (if (< i 3) (Ok (unit))
                               (write-line out
                                           (string-join (list name (repr ns) (repr answer)) " ")))))
            (loop (+ i 1)))))))

(define (main (clock Host-Clock) (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (sample clock out "settlements" settlements 2000000))
                (_ (sample clock out "histogram" histogram 65536))
                (_ (sample clock out "trie-histogram" trie-histogram 65536)))
    (sample clock out "versions" versions 65536)))
