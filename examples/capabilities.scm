;; Capabilities. A function writes only to the port it is given, so its
;; caller decides where the lines go.
(import
 (snail core base)
 (snail core io))

;; Any port will do: one with a `Write-Port` instance. A write that fails
;; is the answer.
(define (total-cost (log P) (prices (List I64))) (→ (Result I64 Io-Error)) (! IO Suspend)
  (∀ (P))
  (⊨ (Write-Port P))
  (match prices
    ((Nil) (Ok 0))
    ((Cons price rest)
     (result-let* ((_ (write-line log (string-append "adding " (repr price))))
                   (others (total-cost log rest)))
       (Ok (+ price others))))))

;; A port is a value of a type a program gives an instance, so a program
;; makes its own: this one keeps nothing.
(record Nowhere
  ())

(instance (Write-Port Nowhere)
  (define (write-all (port Nowhere) (bytes Bytes)) (→ (Result Unit Io-Error))
    (Ok (unit))))

;; The same function, quiet or verbose, depending only on the port.
(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((quiet (total-cost (new Nowhere) (list 3 4 5)))
                (_ (write out quiet))
                (_ (newline out))
                (verbose (total-cost out (list 1 2)))
                (_ (write out verbose)))
    (newline out)))
