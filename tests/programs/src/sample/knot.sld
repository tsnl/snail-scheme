;; A generated library whose producer needs the library it generates, by
;; way of (sample knot-helper): an import cycle that passes through a
;; producer.
(generate-library (sample knot)
                  (import
                   (snail core base)
                   (snail shell syntax)
                   (sample knot-helper))
                  (library-syntax (list "sample" "knot")
                                  (list "knot")
                                  (list (list "snail" "core" "base"))
                                  (list (form "define"
                                              (list (form "knot" (Nil))
                                                    (form "→" (list (Symbol-Syntax "I64")))
                                                    (Integer-Syntax (helper)))))))
