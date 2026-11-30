;; Reads a binary file, a PNG whose bytes are not text, as bytes.
(import
 (snail core base)
 (snail core io))

(define (main (fs Fs) (out Standard-Output)) (→ (Result Unit Io-Error))
  (define image (read-bytes fs "tests/programs/data/pixel.png"))
  (result-let* ((_ (write out (array-length image)))
                (_ (newline out))
                (_ (write-string out (string-join
                                      (map
                                       (lambda (index)
                                         (repr
                                          (u8->i32
                                           (array-ref
                                            image
                                            index))))
                                       (iota 8))
                                      " "))))
    (newline out)))
