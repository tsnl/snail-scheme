(import
 (snail core base)
 (snail core io))

(define failing (→ (Prompt String Never)) (make-prompt))

;; `make` is array-generate, handed over as a value.
(define (build (out Standard-Output)
               (make (Fn I64 (Fn I64 → I64 ! Suspend) → (Array I64) ! Suspend)))
  (→ I64)
  (! IO Suspend)
  (let ((items (make 3 (lambda (i) (if (= i 1) (absurd (suspend failing "element 1")) i)))))
    (ok-or-panic (write-line out "after the array: this line must not print"))
    (array-length items)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (write-line out
              (with-prompt failing
                           (lambda () (repr (build out array-generate)))
                           (lambda (why resume) (string-append "failed: " why)))))
