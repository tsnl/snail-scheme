;; Constant arrays: tables of scalar literals built once and shared, read
;; and copied as arrays are, and never written. A table is data of any
;; size; a float table is a table of the floats' bits.
(import
 (snail core base)
 (snail core io))

(define (bytes) (→ (Constant-Array U8)) (constant-array U8 (0 1 127 255)))

(define (words) (→ (Constant-Array I32)) (constant-array I32 (-2147483648 -1 0 2147483647)))

(define (longs) (→ (Constant-Array I64))
  (constant-array I64 (-9223372036854775808 -4294967297 -1 4294967296 9223372036854775807)))

(define (floats) (→ (Constant-Array I64))
  (constant-array I64 (4602678819172646912 -4611123068473966592 4613937818241073152)))

(define (flags) (→ (Constant-Array Bool)) (constant-array Bool (#t #f #t)))

(define (letters) (→ (Constant-Array Char)) (constant-array Char (#\a #\λ #\z)))

(define (all (table (Constant-Array A)) (text (Fn A → String))) (→ String) (∀ (A))
  (string-join (map (lambda (index) (text (constant-array-ref table index)))
                    (iota (constant-array-length table)))
               " "))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (write-line out (all (bytes) (lambda (byte) (repr (u8->i32 byte))))))
                (_ (write-line out (all (words) repr)))
                (_ (write-line out (all (longs) repr)))
                (_ (write-line out (all (floats) (lambda (bits) (repr (bits->f64 bits))))))
                (_ (write-line out (all (flags) (lambda (flag) (if flag "yes" "no")))))
                (_ (write-line out (all (letters) (lambda (letter) (list->string (list letter)))))))
    (let ((copy (constant-array->array (bytes))))
      (array-set! copy 0 (i32->u8 42))
      (write-line out (string-append (repr (u8->i32 (array-ref copy 0)))
                                     " "
                                     (repr (u8->i32 (constant-array-ref (bytes) 0))))))))
