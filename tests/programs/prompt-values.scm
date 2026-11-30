(import
 (snail core base)
 (snail core io))

;; A function left by a suspension returns zero or null for its inactive
;; result, which no caller reads: whatever the type, the value the program
;; sees is the handler's, or the one the body is resumed with.
(define asking (→ (Prompt I64 I64)) (make-prompt))

(define (ask (n I64)) (→ I64) (! Suspend)
  (suspend asking n))

(record Point
  ((x I64)
   (y I64)))

(enum Shape
  (Dot)
  (Box
   ((width I64))))

(define (point) (→ Point) (! Suspend) (new Point (x 1) (y (ask 2))))

(define (shape) (→ Shape) (! Suspend) (Box (ask 3)))

(define (text) (→ String) (! Suspend) (string-append "x" (repr (ask 4))))

(define (adder) (→ (Fn I64 → I64)) (! Suspend) (let ((z (ask 5))) (lambda (y) (* y z))))

(define (ratio) (→ F64) (! Suspend) (/ (i64->f64 (ask 6)) 4.0))

(define (flag) (→ Bool) (! Suspend) (> (ask 7) 100))

;; `body`'s value when each question is answered with ten times itself.
(define (answered (body (Fn → A ! Suspend))) (→ A) (! Suspend) (∀ (A))
  (with-prompt asking body (lambda (n resume) (resume (* n 10)))))

;; Two specializations resume at the same source sites. The first frame keeps
;; a pattern binding, and the second keeps the closure that reads it.
(define (two-reads (item (Option A)) (use (Fn A I64 → String))) (→ String) (! Suspend) (∀ (A))
  (match item
    ((Some saved)
     (let* ((first (ask 1)) (finish (lambda (last) (use saved (+ first last)))))
       (finish (ask 2))))
    ((None) "missing")))

;; A prompt carries whatever its type says: records out, strings back.
(define naming (→ (Prompt Point String)) (make-prompt))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (repr (● (answered point) y))))
                (_ (write-line out (repr (match (answered shape) ((Dot) 0) ((Box width) width)))))
                (_ (write-line out (answered text)))
                (_ (write-line out (repr ((answered adder) 2))))
                (_ (write-line out (repr (answered ratio))))
                (_ (write-line out (repr (answered flag))))
                (_ (write-line out
                               (answered (lambda ()
                                           (two-reads (Some 3)
                                                      (lambda (n sum) (repr (+ n sum))))))))
                (_ (write-line out (answered (lambda ()
                                               (two-reads (Some "kept")
                                                          (lambda (s sum)
                                                            (string-append s " " (repr sum))))))))
                ;; A handler that does not resume answers for the whole body.
                (_ (write-line out
                               (repr (with-prompt asking
                                                  (lambda () (● (point) x))
                                                  (lambda (n resume) (* n 1000)))))))
    (write-line out
                (with-prompt naming
                             (lambda ()
                               (string-append "named "
                                              (suspend naming
                                                       (new Point (x 3) (y 4)))))
                             (lambda (point resume)
                               (resume (string-append (repr (● point x))
                                                      ","
                                                      (repr (● point y)))))))))
