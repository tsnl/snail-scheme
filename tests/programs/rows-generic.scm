(import
 (snail core base)
 (snail core io))

;; Row variables of generic functions: instantiated through calls, and
;; with the union of what their callbacks perform.

(effect Ask ((ask (Fn I64 → I64))))

(effect Tell ((tell (Fn I64 → Unit))))

;; A local lambda that calls two callbacks of the enclosing function: its
;; row is theirs, E.
(define (both (f (Fn → I64 ! E)) (g (Fn → I64 ! E))) (→ I64) (! E) (∀ (E))
  (let ((sum (lambda () (+ (f) (g)))))
    (sum)))

;; One that calls a callback and performs a label: E and Tell.
(define (told (f (Fn → I64 ! E))) (→ I64) (! Tell E) (∀ (E))
  (let ((run (lambda ()
               (let ((x (f)))
                 (tell x)
                 x))))
    (run)))

;; E instantiated through two levels of generic functions.
(define (twice (f (Fn → I64 ! E))) (→ I64) (! E) (∀ (E))
  (+ (f) (f)))

(define (four-times (f (Fn → I64 ! E))) (→ I64) (! E) (∀ (E))
  (twice (lambda () (twice f))))

(define (asked) (→ I64) (! Ask) (ask 1))

;; Two callbacks with different rows: E holds both.
(define (mixed) (→ I64) (! Ask Tell)
  (both asked
        (lambda ()
          (tell 5)
          2)))

(define (handled (f (Fn → I64 ! Ask Tell))) (→ I64)
  (handle Tell ((tell (lambda (x resume) (resume (unit)))))
    (handle Ask ((ask (lambda (x resume) (resume (+ x 10)))))
      (f))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (write-line out
              (string-join (map (lambda (f) (repr (handled f)))
                                (list (lambda () (both asked asked))
                                      (lambda () (told asked))
                                      (lambda () (four-times asked))
                                      mixed))
                           " ")))
