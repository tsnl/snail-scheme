;; SHA-256 digests. The first five are the FIPS 180-2 examples; the expected
;; output was produced once by Node's crypto.createHash('sha256') with
;; digest('hex') for the same bytes, and the five agree with the published
;; values. The lengths around 55, 56 and 64 bytes cross the padding's block
;; boundaries. The last digest frames a file as the project service's
;; generation digest does: its name and length as JSON, then its bytes.
(import
 (snail core base)
 (snail core io)
 (snail shell json)
 (snail shell compiler digest))

(define (digest (out Standard-Output) (bytes Bytes)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (write-line out (string-append (repr (array-length bytes)) " " (bytes->hex (sha256 bytes)))))

(define (main (fs Fs) (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (digest out (string->utf8 "")))
                (_ (digest out (string->utf8 "abc")))
                (_ (digest out
                           (string->utf8
                            "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")))
                (_ (digest out
                           (string->utf8
                            "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu")))
                (_ (digest out (make-array 1000000 (i32->u8 97))))
                (_ (result-for-each (lambda (length)
                                      (digest out (make-array length (i32->u8 120))))
                                    (list 1 55 56 57 63 64 65 119 120 128)))
                (_ (digest out (array-generate 256 (lambda (index) (i32->u8 (i64->i32 index))))))
                (_ (digest out (string->utf8 "λ € 😀")))
                (_ (let ((image (expect-file
                                 (read-binary-file fs "tests/programs/data/pixel.png" any-length)
                                 "tests/programs/data/pixel.png")))
                     (result-let* ((_ (digest out image)))
                       (let ((frame (string->utf8
                                     (json->string (Json-Array (list (Json-String "pixel.png")
                                                                     (Json-Integer
                                                                      (array-length image))))))))
                         (write-line out (bytes->hex (sha256 (array-append frame image)))))))))
    (write-line out (bytes->hex #u8(0 1 15 16 127 128 254 255)))))
