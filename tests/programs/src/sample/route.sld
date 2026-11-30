;; A second library that derives with only the wire's deriving macros, and
;; whose instances use those (sample shape) derives.
(define-library (sample route)
  (export
   Stop
   Route)
  (import
   (snail core base)
   (only (snail shell wire) derive-serialize derive-deserialize)
   (sample shape))
  (begin

    (record (Stop T)
      ((label T)
       (shape Shape))
      (deriving Serialize Deserialize))

    (record Route
      ((stops (List (Stop String)))
       (length I64))
      (deriving Serialize Deserialize))))
