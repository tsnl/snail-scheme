(import
 (snail core base)
 (snail core io))

(record (Box T)
  ((value T)))

;; A field of a generic record is read at whatever type the record holds.
(define (contents (b (Box T))) (→ T)
  (∀ (T))
  (● b value))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (write-line out (show (contents (new Box (value 1)))))))
    (write-line out (contents (new Box (value "two"))))))
