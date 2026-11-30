(import
 (snail core base)
 (snail core io))

(define (checksum (bytes Bytes)) (→ I64)
  (array-fold (lambda (total byte) (+ total (i32->i64 (u8->i32 byte)))) 0 bytes))

(define (bytes) (→ (Array U8)) (array-generate 300 (lambda (i) (i32->u8 (i64->i32 i)))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write out (array-ref (bytes) 255)))
                (_ (newline out))
                (_ (write out (array-ref (bytes) 256)))
                (_ (newline out))
                (_ (write out (checksum (bytes))))
                (_ (newline out))
                (_ (write out (+ (ann 250 U8) 10))))
    (newline out)))
