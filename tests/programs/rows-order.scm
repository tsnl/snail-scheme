(import
 (snail core base)
 (snail core io))

;; Row inference does not depend on the order of a body's expressions:
;; each pair below differs only in that order.

(effect Ask ((ask (Fn I64 → I64))))

;; A lambda that performs its caller's row E, then IO, and one that
;; performs IO, then E: each row is E and IO.
(define (rigid-first (f (Fn → Unit ! E)) (out Standard-Output)) (→ Unit) (! IO Suspend E) (∀ (E))
  (for-each (lambda (x) (f) (ok-or-panic (write-line out "rigid first"))) (list 1)))

(define (label-first (f (Fn → Unit ! E)) (out Standard-Output)) (→ Unit) (! IO Suspend E) (∀ (E))
  (for-each (lambda (x) (ok-or-panic (write-line out "label first")) (f)) (list 1)))

(define (may-ask (f (Fn I64 → I64 ! Ask))) (→ I64) (! Ask) (f 10))

(define (pure-user (f (Fn I64 → I64))) (→ I64) (f 10))

;; One pure local function, used where Ask is allowed and where nothing
;; is, in either order.
(define (ask-then-pure) (→ I64) (! Ask)
  (let ((inc (lambda (x) (+ x 1))))
    (+ (may-ask inc) (pure-user inc))))

(define (pure-then-ask) (→ I64) (! Ask)
  (let ((inc (lambda (x) (+ x 1))))
    (+ (pure-user inc) (may-ask inc))))

;; A pure top-level function and an asking closure in one list, in either
;; order: the elements' type has a row that holds what each performs.
(define (pure-inc (x I64)) (→ I64) (+ x 1))

(define (pure-first) (→ I64) (! Ask)
  (fold-left + 0 (map (lambda (f) (f 1)) (list pure-inc (lambda (x) (ask x))))))

(define (asking-first) (→ I64) (! Ask)
  (fold-left + 0 (map (lambda (f) (f 1)) (list (lambda (x) (ask x)) pure-inc))))

(define (answered (f (Fn → I64 ! Ask))) (→ I64)
  (handle Ask ((ask (lambda (x resume) (resume (* x 100)))))
    (f)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (rigid-first (lambda () (unit)) out)
  (label-first (lambda () (unit)) out)
  (write-line out
              (string-join (map (lambda (f) (repr (answered f)))
                                (list ask-then-pure pure-then-ask pure-first asking-first))
                           " ")))
