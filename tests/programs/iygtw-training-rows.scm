(import
 (snail core base)
 (snail core io)
 (apps iygtw walking training-rows))

;; Independent ROW1 fixture with two filenames of different UTF-8 byte lengths.
(define (main (out Output-Port)) (→ Unit)
  (let* ((octets (list 82 79 87 49 2 0 0 0
                       32 0 0 0 0 0 0 0 37 0 0 0 0 0 0 0 43 0 0 0 0 0 0 0
                       97 46 98 105 110 195 169 46 98 105 110))
         (rows
          (decode-training-rows (list->array (map (lambda (n) (i32->u8 (i64->i32 n))) octets)))))
    (for-each (lambda (i) (write-line out (reference-name rows i))) (list 1 0 1))))
