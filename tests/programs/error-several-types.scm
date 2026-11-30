(import
 (snail core base)
 (snail core io))

;; Each definition that fails to check is reported, in source order: a
;; definition's users need only its stated type, so one error stops no
;; other, and `uses-helper` checks though `helper` does not.
(define (label (n I64)) (→ String)
  (+ n 1))

(define (helper (flag Bool)) (→ I64)
  (if flag (string-length flag) 0))

(define (uses-helper) (→ I64)
  (+ (helper #t) 1))

(define (shout (text String)) (→ String)
  (string-append text #\!))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (write-line out (repr (uses-helper)))))
    (write-line out (shout (label 2)))))
