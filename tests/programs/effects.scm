(import
 (snail core base)
 (snail core io))

;; ---- Resuming ----

;; A clause resumes in tail position, as many times as the body performs,
;; in constant stack.
(effect Ask ((ask (Fn I64 → I64))))

(define (asked) (→ I64)
  (handle Ask ((ask (lambda (x resume) (resume (* x 2)))))
    (let loop ((i 0) (sum 0))
      (if (= i 100000) sum (loop (+ i 1) (+ sum (ask 1)))))))

;; A clause that works after `resume` returns: every item yielded, in
;; order, since each clause conses its item onto what the rest gives.
(effect Yield ((yield (Fn I64 → Unit))))

(define (yielded) (→ (List I64))
  (handle Yield ((yield (lambda (item resume) (Cons item (resume (unit))))))
    (for-each yield (list 1 2 3))
    (Nil)))

;; ---- State ----

;; State by handler: each clause answers a function of the state, so the
;; `handle` does too.
(effect State ((get (Fn → I64)) (put (Fn I64 → Unit))))

(define (counted) (→ (Fn I64 → (Pair I64 I64)))
  (handle State ((get (lambda (resume) (lambda (state) ((resume state) state))))
                 (put (lambda (state resume) (lambda (old) ((resume (unit)) state)))))
    (put (+ (get) 1))
    (put (* (get) 10))
    (let ((final (get)))
      (lambda (state) (Pair final state)))))

;; ---- Exceptions ----

;; A clause that never resumes abandons the rest of the body.
(define (abandoned) (→ I64)
  (handle Ask ((ask (lambda (x resume) 99)))
    (+ 1 (ask 1))))

;; An operation that answers Never is an exception, which unwinds through
;; frames, a `map` callback, and a `handle` of another effect.
(effect Fail ((fail (Fn String → Never))))

(define (divided (a I64) (b I64)) (→ I64) (! Fail)
  (if (= b 0) (absurd (fail "divide by zero")) (quotient a b)))

(define (deep (n I64)) (→ I64) (! Fail)
  (if (= n 0) (divided 1 0) (+ 1 (deep (- n 1)))))

(define (attempted (work (Fn → I64 ! Fail))) (→ String)
  (handle Fail ((fail (lambda (why resume) why)))
    (repr (work))))

(define (exceptions) (→ String)
  (string-join (list (attempted (lambda () (divided 10 2)))
                     (attempted (lambda () (deep 5)))
                     (attempted (lambda ()
                                  (fold-left + 0 (map (lambda (x) (divided 12 x)) (list 1 2 0 3)))))
                     (attempted (lambda ()
                                  (handle Ask ((ask (lambda (x resume) (resume x))))
                                    (+ (ask 1) (deep 3))))))
               ", "))

;; ---- Nesting ----

;; An operation goes to the nearest `handle` of its label. A clause runs
;; outside its own `handle`, so the same operation from a clause reaches
;; the next one out, and so does another operation of the same effect.
(effect Log ((note (Fn I64 → I64)) (shout (Fn I64 → I64))))

(define (nested) (→ String)
  (handle Log ((note (lambda (x resume) (resume (+ x 1000))))
               (shout (lambda (x resume) (resume (+ x 100)))))
    (handle Log ((note (lambda (x resume) (resume (note (+ x 10)))))
                 (shout (lambda (x resume) (resume (note x)))))
      (string-join (list (repr (note 1)) (repr (shout 2))) " "))))

;; ---- Parameters ----

;; One effect at two instantiations, each reaching its own handler, and a
;; generic function that performs either.
(effect (Emit T) ((emit (Fn T → Unit))))

(define (emit-twice (item T)) (→ Unit) (! (Emit T)) (∀ (T))
  (emit item)
  (emit item))

(define (numbers) (→ (List I64))
  (handle Emit ((emit (lambda (n resume) (Cons n (resume (unit))))))
    (emit-twice 7)
    (Nil)))

(define (words) (→ (List String))
  (handle Emit ((emit (lambda (word resume) (Cons word (resume (unit))))))
    (emit-twice "x")
    (emit (string-join (map repr (numbers)) ","))
    (Nil)))

;; ---- Resuming later ----

;; `resume` outlives its `handle`: kept in a cell and called once the
;; `handle` has returned, the rest of the body runs under the handlers
;; around that call, and under its own `handle` again.
(effect Pause ((pause (Fn → Unit))))

(type Kept (Fn → String ! Ask Mut))

(define (paused! (kept (Ref Kept))) (→ String) (! Ask Mut)
  (handle Pause ((pause (lambda (resume)
                          (ref-set! kept (lambda () (resume (unit))))
                          "paused")))
    (pause)
    (let ((asked (ask 5)))
      (pause)
      (string-append "resumed with " (repr asked)))))

(define (later) (→ String) (! Mut)
  (let* ((kept (make-ref (ann (lambda () "nothing kept") Kept)))
         (first (handle Ask ((ask (lambda (x resume) (resume (* x 100)))))
                  (paused! kept)))
         (second (handle Ask ((ask (lambda (x resume) (resume (+ x 1)))))
                   ((ref-get kept))))
         (third (handle Ask ((ask (lambda (x resume) (resume 0))))
                  ((ref-get kept)))))
    (string-join (list first second third) ", ")))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (repr (asked))))
                (_ (write-line out (string-join (map repr (yielded)) " ")))
                (_ (write-line out (match ((counted) 4)
                                     ((Pair final state) (string-append (repr final)
                                                                        " "
                                                                        (repr state))))))
                (_ (write-line out (repr (abandoned))))
                (_ (write-line out (exceptions)))
                (_ (write-line out (nested)))
                (_ (write-line out (string-join (words) " "))))
    (write-line out (later))))
