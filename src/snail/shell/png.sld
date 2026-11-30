;; PNG files and data URLs of top-to-bottom RGBA texels. Stored zlib blocks
;; make the encoder deterministic and allow a full frame to be copied by row.
(define-library (snail shell png)
  (export rgba->png png-data-url)
  (import
   (snail core base)
   (snail shell base64)
   (only (snail shell zip) crc32))
  (begin
    (define (word (n I64)) (→ Bytes)
      (array-generate 4
                      (lambda (i) (i32->u8 (i64->i32 (i64-shift-right/logical n (* 8 (- 3 i))))))))
    (define (chunk (name String) (data Bytes)) (→ Bytes)
      (let ((typed
             (array-append (string->utf8 name) data)))
        (array-concatenate (list (word (array-length data)) typed (word (crc32 typed))))))
    (define (scanlines (row I64) (height I64) (pixels Bytes)) (→ Bytes)
      (let rows ((y 0) (out (make-array (* (+ row 1) height) (i32->u8 0))))
        (if (= y height) out
            (rows (+ y 1) (array-replace-range out (+ (* y (+ 1 row)) 1) pixels (* y row) row)))))
    (define (adler32 (bytes Bytes)) (→ I64)
      (let loop ((i 0) (a 1) (b 0))
        (if (= i (array-length bytes)) (+ (* b 65536) a)
            (let ((next (modulo (+ a (i32->i64 (u8->i32 (array-ref bytes i)))) 65521)))
              (loop (+ i 1) next (modulo (+ b next) 65521))))))
    ;; Each stored block starts on a byte boundary: BFINAL, LEN and NLEN.
    ;; The two lengths are little endian; the stream checksum is big endian.
    (define (stored-header (final Bool) (n I64)) (→ Bytes)
      (let ((complement (- 65535 n)))
        (list->array (map (lambda (x) (i32->u8 (i64->i32 x)))
                          (list (if final 1 0) n (quotient n 256) complement
                                (quotient complement 256))))))
    (define (stored (data Bytes)) (→ Bytes)
      (let ((size (array-length data)))
        (let blocks ((at 0) (parts (list (list->array (list 120 1)))))
          (let* ((end (min (+ at 65535) size)) (final (= end size))
                 (parts (Cons (subarray data at end)
                              (Cons (stored-header final (- end at)) parts))))
            (if final (array-concatenate (reverse (Cons (word (adler32 data)) parts)))
                (blocks end parts))))))
    (define (rgba->png (width I32) (height I32) (pixels Bytes)) (→ Bytes)
      (let ((row (* 4 (i32->i64 width))) (h (i32->i64 height)))
        (unless (and (> row 0) (> h 0) (= (* row h) (array-length pixels)))
          (panic "invalid PNG dimensions"))
        (array-concatenate
         (list (list->array (list 137 80 78 71 13 10 26 10))
               (chunk "IHDR" (array-concatenate (list (word (i32->i64 width)) (word h)
                                                      (list->array (list 8 6 0 0 0)))))
               (chunk "IDAT" (stored (scanlines row h pixels)))
               (chunk "IEND" (make-array 0 (i32->u8 0)))))))
    (define (png-data-url (png Bytes)) (→ String) (data-url "image/png" png))))
