;; JSON text read back. What the writer writes reads back as it was, so
;; each value is written again unchanged; whitespace and every escape read
;; as JavaScript's JSON.parse reads them, and the expected output of the
;; valid texts was checked against JSON.stringify(JSON.parse(text)), but
;; for a lone surrogate, which a String, being UTF-8, holds as U+FFFD.
;; Text that is not one JSON value reads as nothing.
(import
 (snail core base)
 (snail core io)
 (snail shell json)
 (snail shell json read))

(define (read-back (text String)) (→ String)
  (match (string->json text)
    ((Some value) (json->string value))
    ((None) "nothing")))

(define (written) (→ (List Json))
  (list (Json-Null)
        (Json-Integer -9223372036854775808)
        (Json-String "quote \" backslash \\ tab\tend λ 😀")
        (Json-String (list->string (list (integer->char 55296) (integer->char 31))))
        (Json-Array (list (Json-Integer 1) (Json-Array (Nil)) (Json-Object (Nil))))
        (Json-Object (list (new Pair (first "a") (second (Json-Bool #t)))
                           (new Pair (first "a") (second (Json-Bool #f)))))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (unless (and (match (string->json-values " {} {\"x\":\"} {\"}[]  ")
                 ((Some xs) (= (length xs) 3))
                 (_ #f))
               (match (string->json-values "  ") ((Some (Nil)) #t) (_ #f))
               (match (string->json-values "{}{") ((None) #t) (_ #f)))
    (panic "reading consecutive JSON values"))
  (result-let* ((_ (result-for-each (lambda (value)
                                      (write-line out (read-back (json->string value)))) (written)))
                (_ (result-for-each (lambda (text)
                                      (write-line out (read-back text))) (list
                                                                          " { \"runtime\" : \"runtime.wasm\" ,\n \"modules\" : [ {\"name\": \"main\", \"file\": \"main.wasm\"} ] } "
                                                                          "\"\\u00e9\\ud83d\\ude00 \\ud800 \\/\\b\\f\\n\\r\\t\""
                                                                          "-0"
                                                                          "[1,]"
                                                                          "{\"a\" 1}"
                                                                          "{\"a\":1,}"
                                                                          "1.5"
                                                                          "2e3"
                                                                          "[-0.25,0.1,1.25e-3,6.02E+23,0.30000000000000004]"
                                                                          "tru"
                                                                          "\"\\x\""
                                                                          "[1] 2"
                                                                          "\"\n\""
                                                                          "99999999999999999999"
                                                                          ""
                                                                          "{1:2}")))
                (_ (match (string->json "{\"a\": 1, \"b\": 2, \"a\": 3}")
                     ((Some value) (result-for-each (lambda (name)
                                                      (write-line out
                                                                  (match (json-member value name)
                                                                    ((Some member)
                                                                     (json->string member))
                                                                    ((None) "no member"))))
                                                    (list "a" "b" "c")))
                     ((None) (write-line out "nothing")))))
    (Ok (unit))))
