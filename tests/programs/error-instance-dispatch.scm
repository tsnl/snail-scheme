(import
 (snail core base))

(typeclass (Describe A) (declare (describe (value A)) (→ String)))
(instance (Describe I64) (dispatch I64))
