;; A generated library made from files its recipe names, relative to the
;; recipe wherever the build runs it: a PNG's bytes, read by the producer
;; and returned in a byte array literal, which reaches the compiler as the
;; bytes themselves rather than as text, and the length of a file the
;; producer links and reads when it runs.
(generate-library (sample blob)
                  (import
                   (snail core base)
                   (snail shell resource)
                   (snail shell syntax))
                  (lambda ((resources Host-Resources))
                    (library-syntax
                     (list "sample" "blob")
                     (list "pixel" "greeting-length")
                     (list (list "snail" "core" "base"))
                     (list (form "define"
                                 (list (form "pixel" (Nil))
                                       (form "→" (list (Symbol-Syntax "Bytes")))
                                       (Bytes-Syntax
                                        (read-resource resources (link-file "data/pixel.png")))))
                           (form "define"
                                 (list (form "greeting-length" (Nil))
                                       (form "→" (list (Symbol-Syntax "I64")))
                                       (Integer-Syntax
                                        (array-length
                                         (read-resource resources
                                                        (link-file "data/greeting.txt"))))))))))
