;; A class's associated types. Each instance says what they are; a method's
;; signature names them; a function over the class keeps one as a type of
;; its own until its copy for some instance knows what it is.
(import
 (snail core base)
 (snail core io))

;; A container says what it holds.
(typeclass (Container C)
  (type (Item-Of C))
  (declare (first-item (container C)) (→ (Option (Item-Of C))))
  (declare (with-item (container C) (item (Item-Of C))) (→ C)))

(record Numbers
  ((items (List I64))))

(instance (Container Numbers)
  (type (Item-Of Numbers) I64)
  (define (first-item (container Numbers)) (→ (Option I64))
    (match (● container items)
      ((Cons item _) (Some item))
      ((Nil) (None))))
  (define (with-item (container Numbers) (item I64)) (→ Numbers)
    (Numbers (Cons item (● container items)))))

(record Words
  ((items (List String))))

(instance (Container Words)
  (type (Item-Of Words) String)
  (define (first-item (container Words)) (→ (Option String))
    (match (● container items)
      ((Cons item _) (Some item))
      ((Nil) (None))))
  (define (with-item (container Words) (item String)) (→ Words)
    (Words (Cons item (● container items)))))

;; Over any container, its item is `(Item-Of C)` and nothing more.
(define (doubled (container C)) (→ C) (∀ (C)) (⊨ (Container C))
  (match (first-item container)
    ((Some item) (with-item container item))
    ((None) container)))

;; A requirement on an associated type is one on what it turns out to be.
(define (first-text (container C)) (→ String) (∀ (C)) (⊨ (Container C) (Repr (Item-Of C)))
  (match (first-item container)
    ((Some item) (repr item))
    ((None) "nothing")))

;; The result is known before the argument is read: the equation waits for
;; the container's type.
(define (seven) (→ (Option I64))
  (first-item (Numbers (list 7))))

;; An associated type with a parameter of its own: what a container
;; becomes when each item is mapped to a `B`.
(typeclass (Mappable F)
  (type (Mapped F B))
  (declare (map-items (container F) (change (Fn I64 → B))) (→ (Mapped F B)) (∀ (B))))

(instance (Mappable Numbers)
  (type (Mapped Numbers B) (List B))
  (define (map-items (container Numbers) (change (Fn I64 → B))) (→ (List B)) (∀ (B))
    (map change (● container items))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (repr (first-item (Numbers (list 1 2))))))
                (_ (write-line out (repr (● (doubled (Words (list "a" "b"))) items))))
                (_ (write-line out (repr (● (doubled (Numbers (Nil))) items))))
                (_ (write-line out (first-text (Numbers (list 3)))))
                (_ (write-line out (first-text (Words (Nil)))))
                (_ (write-line out (repr (seven)))))
    (write-line out (repr (map-items (Numbers (list 1 2)) (lambda (n) (repr (+ n 1))))))))
