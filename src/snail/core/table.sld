;; Immutable tables. An `Int-Table` is a Patricia trie on 64-bit integer
;; keys, after Okasaki and Gill's "Fast Mergeable Integer Maps": a branch
;; splits its keys on the lowest bit where they differ, and an update copies
;; the path to one leaf and shares every other node with the table it came
;; from. A `Table`, from strings to values, is one of those keyed by each
;; string's 64-bit FNV-1a hash, whose leaves hold the strings that collide.
(define-library (snail core table)
  (export
   Int-Table
   empty-int-table
   int-table-ref
   int-table-set
   int-table-remove
   Table
   empty-table
   table-ref
   table-set
   table-remove
   table-contains?
   table-count
   table-keys
   table-values)
  (import
   (snail core base))
  (begin

    ;; ---- Integer keys ----

    ;; A branch's `prefix` is the key bits below `bit` that all its keys
    ;; share; `zero` holds the keys that have `bit` clear.
    (enum (Int-Table V)
      (Empty)
      (Leaf
       ((key I64)
        (value V)))
      (Branch
       ((prefix I64)
        (bit I64)
        (zero (Int-Table V))
        (one (Int-Table V)))))

    (define (empty-int-table) (→ (Int-Table V)) (∀ (V)) (Empty))

    (define (below (key I64) (bit I64)) (→ I64)
      (i64-and key (- bit 1)))

    (define (int-table-ref (table (Int-Table V)) (key I64)) (→ (Option V)) (∀ (V))
      (match table
        ((Empty) (None))
        ((Leaf found value) (if (= found key) (Some value) (None)))
        ((Branch _ bit zero one) (int-table-ref (if (= (i64-and key bit) 0) zero one) key))))

    (define (int-table-set (table (Int-Table V)) (key I64) (value V)) (→ (Int-Table V)) (∀ (V))
      (int-table-update table key (lambda (_) value)))

    ;; The table with `key` holding what `change` makes of what it held.

    (define (int-table-update (table (Int-Table V)) (key I64) (change (Fn (Option V) → V ! Eff)))
      (→ (Int-Table V))
      (∀ (V Eff)) (! Eff)
      (match table
        ((Empty) (Leaf key (change (None))))
        ((Leaf found value)
         (if (= found key)
             (Leaf key (change (Some value)))
             (join key (Leaf key (change (None))) found table)))
        ((Branch prefix bit zero one)
         (cond ((not (= (below key bit) prefix))
                (join key (Leaf key (change (None))) prefix table))
               ((= (i64-and key bit) 0) (Branch prefix bit (int-table-update zero key change) one))
               (else (Branch prefix bit zero (int-table-update one key change)))))))

    ;; The table without `key`. A branch left with one side empty is the
    ;; other side.

    (define (int-table-remove (table (Int-Table V)) (key I64)) (→ (Int-Table V)) (∀ (V))
      (match table
        ((Empty) table)
        ((Leaf found _) (if (= found key) (Empty) table))
        ((Branch prefix bit zero one)
         (if (= (i64-and key bit) 0)
             (branch prefix bit (int-table-remove zero key) one)
             (branch prefix bit zero (int-table-remove one key))))))

    (define (branch (prefix I64) (bit I64) (zero (Int-Table V)) (one (Int-Table V)))
      (→ (Int-Table V))
      (∀ (V))
      (match (Pair zero one)
        ((Pair (Empty) _) one)
        ((Pair _ (Empty)) zero)
        (_ (Branch prefix bit zero one))))

    ;; A branch over two tries whose keys, `a` and `b`, differ. It splits
    ;; on their lowest differing bit.

    (define (join (a I64) (a-table (Int-Table V)) (b I64) (b-table (Int-Table V)))
      (→ (Int-Table V))
      (∀ (V))
      (let* ((difference (i64-xor a b)) (bit (i64-and difference (negate difference))))
        (if (= (i64-and a bit) 0)
            (Branch (below a bit) bit a-table b-table)
            (Branch (below a bit) bit b-table a-table))))

    ;; Values in trie order, which depends only on the keys.

    (define (int-table-fold (f (Fn A V → A ! Eff)) (initial A) (table (Int-Table V)))
      (→ A)
      (∀ (V A Eff))
      (! Eff)
      (match table
        ((Empty) initial)
        ((Leaf _ value) (f initial value))
        ((Branch _ _ zero one) (int-table-fold f (int-table-fold f initial zero) one))))

    ;; ---- String keys ----

    ;; Each leaf holds the entries whose keys share a hash, newest first.
    (enum (Table V)
      (Hashed
       ((buckets (Int-Table (List (Pair String V)))))))

    (define (empty-table) (→ (Table V)) (∀ (V)) (Hashed (Empty)))

    (define (buckets (table (Table V))) (→ (Int-Table (List (Pair String V)))) (∀ (V))
      (match table
        ((Hashed buckets) buckets)))

    ;; FNV-1a over the key's UTF-8, wrapping in 64 bits.

    (define (string-hash (key String)) (→ I64)
      (let loop ((index 0) (hash -3750763034362895579))
        (if (= index (string-length key))
            hash
            (loop (+ index 1)
                  (* (i64-xor hash (i32->i64 (u8->i32 (string-byte key index)))) 1099511628211)))))

    (define (table-ref (table (Table V)) (key String)) (→ (Option V)) (∀ (V))
      (match (int-table-ref (buckets table) (string-hash key))
        ((Some entries) (assoc-ref entries key))
        ((None) (None))))

    (define (table-contains? (table (Table V)) (key String)) (→ Bool) (∀ (V))
      (match (table-ref table key)
        ((Some _) #t)
        ((None) #f)))

    (define (table-set (table (Table V)) (key String) (value V)) (→ (Table V)) (∀ (V))
      (Hashed (int-table-update (buckets table)
                                (string-hash key)
                                (lambda (held)
                                  (Cons (Pair key value)
                                        (match held
                                          ((Some entries) (without key entries))
                                          ((None) (Nil))))))))

    (define (without (key String) (entries (List (Pair String V)))) (→ (List (Pair String V)))
      (∀ (V))
      (filter (lambda (entry) (not (= (● entry first) key))) entries))

    (define (table-remove (table (Table V)) (key String)) (→ (Table V)) (∀ (V))
      (let ((hash (string-hash key)))
        (match (int-table-ref (buckets table) hash)
          ((None) table)
          ((Some entries)
           (Hashed (match (without key entries)
                     ((Nil) (int-table-remove (buckets table) hash))
                     (rest (int-table-set (buckets table) hash rest))))))))

    ;; Entries in trie order, which depends only on the keys.

    (define (table-fold (f (Fn A (Pair String V) → A ! Eff)) (initial A) (table (Table V))) (→ A)
      (∀ (V A Eff)) (! Eff)
      (int-table-fold (lambda (found entries) (fold-left f found entries)) initial (buckets table)))

    (define (table-count (table (Table V))) (→ I64) (∀ (V))
      (table-fold (lambda (count entry) (+ count 1)) 0 table))

    (define (table-keys (table (Table V))) (→ (List String)) (∀ (V))
      (reverse (table-fold (lambda (keys entry) (Cons (● entry first) keys)) (Nil) table)))

    (define (table-values (table (Table V))) (→ (List V)) (∀ (V))
      (reverse (table-fold (lambda (values entry) (Cons (● entry second) values)) (Nil) table)))

    ))
