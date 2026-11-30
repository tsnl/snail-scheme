;; The syntax a `generate-library` recipe returns, and the bytes its
;; producer writes for the compiler.
(import
 (snail core base)
 (snail core io)
 (snail shell syntax))

(define (bytes-text (bytes (Array U8))) (→ String)

  (string-join (map (lambda (byte) (repr (u8->i32 byte))) (array->list bytes)) " "))

;; (f "λ" -7 1.5 #\a #t #u8(0 200)): λ is two bytes of UTF-8.
(define (example) (→ Syntax)
  (form "f"
        (list (String-Syntax "λ")
              (Integer-Syntax -7)
              (Float-Syntax "1.5")
              (Char-Syntax #\a)
              (Boolean-Syntax #t)
              (Bytes-Syntax (list->array (list (i32->u8 0) (i32->u8 200)))))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (bytes-text (syntax->bytes (example))))))
    (write-line out (bytes-text (syntax->bytes (Float-Syntax "2.0"))))))
