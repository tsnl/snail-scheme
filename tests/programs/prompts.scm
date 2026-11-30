(import
 (snail core base)
 (snail core io))

;; The examples of the book's chapter on suspension,
;; doc/book/snail-scheme/suspension.md, which includes the parts between
;; each ANCHOR and ANCHOR_END.

;; ANCHOR: exception
;; A prompt whose answer is Never: a suspension to it never comes back.
(define failing (→ (Prompt String Never)) (make-prompt))

(define (fail (why String)) (→ A) (! Suspend) (∀ (A))
  (absurd (suspend failing why)))

(define (digit (c Char)) (→ I64) (! Suspend)
  (if (char-numeric? c)
      (- (char->integer c) (char->integer #\0))
      (fail (string-append "not a digit: " (make-string 1 c)))))

(define (number (text String)) (→ I64) (! Suspend)
  (fold-left (lambda (value c) (+ (* value 10) (digit c))) 0 (string->list text)))

;; `text` as a number, or `default`, after saying why not.
(define (parse-or (out Standard-Output) (default I64) (text String)) (→ I64) (! IO Suspend)
  (with-prompt failing
               (lambda () (number text))
               (lambda (why resume)
                 (ok-or-panic (write-line out why))
                 default)))

;; ANCHOR_END: exception

;; ANCHOR: collect
(define yielding (→ (Prompt I64 Unit)) (make-prompt))

(define (yield (value I64)) (→ Unit) (! Suspend)
  (suspend yielding value))

;; Yields the numbers from `low` to `high`.
(define (range (low I64) (high I64)) (→ Unit) (! Suspend)
  (when (<= low high)
    (yield low)
    (range (+ low 1) high)))

;; Every value `body` yields, in order.
(define (collect (body (Fn → Unit ! Suspend))) (→ (List I64)) (! Suspend)
  (with-prompt yielding
               (lambda ()
                 (body)
                 (Nil))
               (lambda (value resume) (Cons value (resume (unit))))))

;; ANCHOR_END: collect

(define (show-all (out Standard-Output) (values (List I64)))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  (write-line out (string-join (map repr values) " ")))

;; ANCHOR: first-above
;; The first value above `limit` that `body` yields, or -1.
(define (first-above (limit I64) (body (Fn → Unit ! Suspend))) (→ I64) (! Suspend)
  (with-prompt yielding
               (lambda ()
                 (body)
                 -1)
               (lambda (value resume) (if (> value limit) value (resume (unit))))))

;; ANCHOR_END: first-above

;; ANCHOR: step
;; A generator stopped at a value, holding the rest of its body.
(enum Step
  (Done)
  (Yielded
   ((value I64)
    (next (Fn Unit → Step ! Suspend)))))

;; Runs `body` to its first yield, and hands back the rest rather than
;; resuming it.
(define (start (body (Fn → Unit ! Suspend))) (→ Step) (! Suspend)
  (with-prompt yielding
               (lambda ()
                 (body)
                 (Done))
               (lambda (value resume) (Yielded value resume))))

;; Takes turns between two generators until both are done.
(define (interleave (this Step) (other Step)) (→ (List I64)) (! Suspend)
  (match this
    ((Done)
     (match other
       ((Done) (Nil))
       (rest (interleave rest (Done)))))
    ((Yielded value next) (Cons value (interleave other (next (unit)))))))

;; ANCHOR_END: step

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  ;; ANCHOR: run-exception
  (result-let* ((_ (write-line out (repr (parse-or out 0 "123"))))
                (_ (write-line out (repr (parse-or out 0 "12x"))))
                ;; ANCHOR_END: run-exception
                ;; ANCHOR: run-collect
                (_ (show-all out (collect (lambda () (range 1 5)))))
                ;; ANCHOR_END: run-collect
                (_ (write-line out (repr (first-above 3 (lambda () (range 1 5))))))
                (_ (write-line out (repr (first-above 9 (lambda () (range 1 5))))))
                (_ (show-all out
                             (interleave (start (lambda () (range 1 3)))
                                         (start (lambda () (range 10 14)))))))
    (Ok (unit))))
