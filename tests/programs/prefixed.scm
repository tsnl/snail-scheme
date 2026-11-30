(import
 (prefix (snail core base) b:)
 (only (snail core io) write-line Standard-Output Io-Error))

;; Methods are named within their class, whatever prefix imports it.
(b:record Pair2
          ((left b:I64)
           (right b:I64)))

(b:instance (b:Repr Pair2)
            (b:define repr
                      (b:lambda (pair)
                                (b:string-append (b:repr (b:● pair left))
                                                 "/"
                                                 (b:repr (b:● pair right))))))

(b:define main
          (b:lambda ((out Standard-Output)) (→ (b:Result b:Unit Io-Error)) (! b:IO b:Suspend)
                    (write-line out (b:repr (b:new Pair2 (left 3) (right 4))))))
