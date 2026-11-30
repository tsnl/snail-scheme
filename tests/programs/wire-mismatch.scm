(import
 (snail core base)
 (snail core io)
 (snail shell wire))

(record Old
  ((count I64))
  (deriving Serialize Deserialize))

(record New
  ((count I64)
   (label String))
  (deriving Serialize Deserialize))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out "decoding"))
                (_ (match (ann (deserialize (serialize (new Old (count 3)))) New)
                     ((New count label) (write-line out label)))))
    (Ok (unit))))
