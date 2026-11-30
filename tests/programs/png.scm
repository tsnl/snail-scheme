;; A two-texel PNG, as bytes and as a data URL.
(import
 (snail core base)
 (snail core io)
 (snail shell png))

(define png (→ Bytes) (rgba->png 2 1 (list->array (map i32->u8 (list 255 0 0 255 0 255 0 128)))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out
                               (string-join
                                (map (lambda (byte) (repr (u8->i32 byte))) (array->list png))
                                " "))))
    (write-line out (png-data-url png))))
