;; Derives wire instances importing only the wire's deriving macros: what
;; they expand to resolves in the wire, whatever this library imports.
(define-library (sample shape)
  (export
   Shape
   Square
   Rectangle
   shape-area)
  (import
   (snail core base)
   (only (snail shell wire) derive-serialize derive-deserialize))
  (begin

    (enum Shape
      (Square ((side I64)))
      (Rectangle ((width I64) (height I64)))
      (deriving Serialize Deserialize))

    (define (shape-area (shape Shape)) (→ I64)
      (match shape
        ((Square side) (* side side))
        ((Rectangle width height) (* width height))))))
