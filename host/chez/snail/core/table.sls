;; Persistent Patricia tables on Chez: a trie on integer keys, and tables
;; from strings over it, keyed by each string's hash, whose leaves hold the
;; strings that collide. Hash order is private to this host.
(library (snail core table)
  (export
   empty-int-table
   int-table-ref
   int-table-set
   empty-table
   table-ref
   table-set
   table-contains?
   table-count
   table-keys
   table-values)
  (import
   (chezscheme)
   (only (snail core base) Some None))

  ;; ---- Integer keys ----

  ;; A trie is '(), #(leaf key value) or #(branch prefix bit zero one).

  (define (empty-int-table) '())

  (define (below key bit) (bitwise-and key (- bit 1)))

  (define (leaf? trie) (eq? (vector-ref trie 0) 'leaf))

  ;; The leaf for `key`, or #f.
  (define (leaf-of trie key)
    (let loop ((trie trie))
      (cond ((null? trie) #f)
            ((leaf? trie) (and (= (vector-ref trie 1) key) trie))
            (else (loop (if (zero? (bitwise-and key (vector-ref trie 2)))
                            (vector-ref trie 3)
                            (vector-ref trie 4)))))))

  (define (int-table-ref trie key)
    (let ((leaf (leaf-of trie key)))
      (if leaf (Some (vector-ref leaf 2)) (None))))

  ;; The trie with `key` holding what `change` makes of its leaf, or of #f.
  (define (update trie key change)
    (let insert ((trie trie))
      (cond ((null? trie) (vector 'leaf key (change #f)))
            ((leaf? trie)
             (if (= (vector-ref trie 1) key)
                 (vector 'leaf key (change trie))
                 (join key (vector 'leaf key (change #f)) (vector-ref trie 1) trie)))
            (else
             (let ((prefix (vector-ref trie 1)) (bit (vector-ref trie 2)))
               (cond ((not (= (below key bit) prefix))
                      (join key (vector 'leaf key (change #f)) prefix trie))
                     ((zero? (bitwise-and key bit))
                      (vector 'branch prefix bit (insert (vector-ref trie 3)) (vector-ref trie 4)))
                     (else
                      (vector 'branch
                              prefix
                              bit
                              (vector-ref trie 3)
                              (insert (vector-ref trie 4))))))))))

  (define (int-table-set trie key value)
    (update trie key (lambda (leaf) value)))

  (define (join a a-trie b b-trie)
    (let* ((difference (bitwise-xor a b)) (bit (bitwise-and difference (- difference))))
      (if (zero? (bitwise-and a bit))
          (vector 'branch (below a bit) bit a-trie b-trie)
          (vector 'branch (below a bit) bit b-trie a-trie))))

  (define (fold f initial trie)
    (cond ((null? trie) initial)
          ((leaf? trie) (f initial (vector-ref trie 2)))
          (else (fold f (fold f initial (vector-ref trie 3)) (vector-ref trie 4)))))

  ;; ---- String keys ----

  ;; A table is a trie whose values are the entries that share a hash, each
  ;; a pair of its key and value, newest first.

  (define (empty-table) '())

  ;; The entry for `key`, or #f.
  (define (entry table key)
    (let ((leaf (leaf-of table (string-hash key))))
      (and leaf (assoc key (vector-ref leaf 2)))))

  (define (table-ref table key)
    (let ((found (entry table key)))
      (if found (Some (cdr found)) (None))))

  (define (table-contains? table key)
    (if (entry table key) #t #f))

  (define (table-set table key value)
    (update table
            (string-hash key)
            (lambda (leaf)
              (cons (cons key value) (if leaf (remove-key key (vector-ref leaf 2)) '())))))

  (define (remove-key key entries)
    (cond ((null? entries) '())
          ((string=? (caar entries) key) (cdr entries))
          (else (cons (car entries) (remove-key key (cdr entries))))))

  (define (table-fold f initial table)
    (fold (lambda (found entries) (fold-left f found entries)) initial table))

  (define (table-count table) (table-fold (lambda (count entry) (+ count 1)) 0 table))

  (define (table-keys table)
    (reverse (table-fold (lambda (keys entry) (cons (car entry) keys)) '() table)))

  (define (table-values table)
    (reverse (table-fold (lambda (values entry) (cons (cdr entry) values)) '() table)))

  )
