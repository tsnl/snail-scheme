(import
 (snail core base)
 (snail core io)
 (sample specialization))

(define (third) (→ I64) (+ (second) 4))

;; The library module imports this same function for both its host wrapper
;; and its ordinary call; neither path may enqueue an imported body.
(expose fixed "fixed")

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  ;; Source and emission order do not affect dependency forcing.
  (result-let* ((_ (write-line out (repr (first))))
                (_ (write-line out (repr (second))))
                (_ (write-line out (repr (third))))
                (_ (write-line out (repr (round-trip 17 100))))
                (_ (write-line out (round-trip "again" 99)))
                (_ (write-line out (repr (round-trip 23 2))))
                (_ (write-line out (repr (fixed 41))))
                ;; Generic constructors can use imported stateless templates.
                (_ (match (ann (nested-values) (List (List I64)))
                     ((Cons values _) (write-line out (repr (length values))))
                     ((Nil) (panic "missing integer list") (Ok (unit)))))
                (_ (match (ann (nested-values) (List (List String)))
                     ((Cons values _) (write-line out (repr (length values))))
                     ((Nil) (panic "missing string list") (Ok (unit))))))
    (Ok (unit))))
