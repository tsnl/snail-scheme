;; Structs, enums, typeclasses and pattern matching.
(import
 (snail core base)
 (snail core io))

(record (Vec3 T)
  ((x T)
   (y T)
   (z T)))

(enum Primary-Color
  (Red)
  (Green)
  (Blue))

(enum Color
  (Primary ((value Primary-Color)))
  (Rgb ((value (Vec3 I64)))))

(typeclass (To-Hex T)
  (declare (to-hex (value T)) (→ String)))

(define (channel-hex (value I64)) (→ String)
  (let ((digits (string->utf32-array "0123456789abcdef")))
    (string (array-ref digits (quotient value 16)) (array-ref digits (remainder value 16)))))

(instance (To-Hex Primary-Color)
  (define (to-hex (color Primary-Color)) (→ String)
    (match color
      ((Red) "#ff0000")
      ((Green) "#00ff00")
      ((Blue) "#0000ff"))))

(instance (To-Hex (Vec3 I64))
  (define (to-hex (v (Vec3 I64))) (→ String)

    (string-append "#" (channel-hex (● v x)) (channel-hex (● v y)) (channel-hex (● v z)))))

(instance (To-Hex Color)
  (define (to-hex (color Color)) (→ String)
    (match color
      ((Primary value) (to-hex value))
      ((Rgb value) (to-hex value)))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (result-for-each (lambda (color)
                                      (write-line out (to-hex color)))
                                    (list (Primary (Red))
                                          (Rgb (new Vec3 (x 255) (y 160) (z 0)))
                                          (Primary (Blue))))))
    (Ok (unit))))
