(import
 (snail core base)
 (snail core io))

(legacy-mutation)

(record Box
  ((value I64)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let* ((items (array-generate 9 (lambda (index) index))) (alias items))
                     (result-let* ((_ (write out (array->list alias)))
                                   (_ (newline out)))
                       (array-set! alias 0 90)
                       (result-let* ((_ (write out (array-length items)))
                                     (_ (newline out))
                                     (_ (write out
                                               (array->list (array-append (subarray alias 0 2)
                                                                          (make-array 1 99)))))
                                     (_ (newline out))
                                     (_ (let ((copy (array-copy items)))
                                          (array-set! copy 0 10)
                                          (result-let* ((_ (write out (array-ref items 0))))
                                            (newline out)))))
                         (array-copy! alias 2 alias 0 3)
                         (result-let* ((_ (write out (array->list items))))
                           (newline out))))))
                ;; Copying slots preserves the identity of the objects stored in them.
                (_ (let* ((items (make-array 1 (new Box (value 3)))) (copy (array-copy items)))
                     (set! (● (array-ref copy 0) value) 4)
                     (result-let* ((_ (write out (● (array-ref items 0) value))))
                       (newline out))))
                ;; String conversions copy: array mutation cannot change a String.
                (_ (let* ((chars (string->utf32-array "abc")) (text (utf32-array->string chars)))
                     (array-set! chars 0 #\x)
                     (result-let* ((_ (write-line out
                                                  (string-append text
                                                                 (utf32-array->string chars)))))
                       (write-line out "abc")))))
    (let* ((items #u8(1 2 3)) (alias items))
      (array-set! items 0 (ann 7 U8))
      (result-let* ((_ (write out (array->list alias)))
                    (_ (newline out))
                    (_ (write out (array-length alias))))
        (newline out)))))
