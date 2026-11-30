;; JSON text for each kind of value. The expected output was produced once
;; by Node's JSON.stringify for the same values, except the last three
;; lines, which JavaScript cannot express: a name given twice, which no
;; JavaScript object has, and the I64 extremes, which are beyond its exact
;; integers and were written by BigInt's toString.
(import
 (snail core base)
 (snail core io)
 (snail shell json))

(define (chars (codes (List I64))) (→ String)
  (list->string (map integer->char codes)))

(define (controls) (→ String) (chars (append (iota 32) (list 127))))

;; A mebibyte of text in lines, as a file's contents would be sent.
(define (long-text) (→ String)
  (string-concatenate (map (lambda (line)
                             (string-append (make-string 63 (integer->char (+ 97 (modulo line 26))))
                                            "\n"))
                           (iota 16384))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (result-for-each (lambda (value)
                                      (write-line out (json->string value))) (list (Json-Null)
                                                                                   (Json-Bool #t)
                                                                                   (Json-Bool #f)
                                                                                   (Json-Integer 0)
                                                                                   (Json-Integer -1)
                                                                                   (Json-Integer 42)
                                                                                   (Json-Integer
                                                                                    9007199254740991)
                                                                                   (Json-Integer
                                                                                    -9007199254740991)
                                                                                   (Json-String "")
                                                                                   (Json-String
                                                                                    "plain")
                                                                                   (Json-String
                                                                                    "quote \" backslash \\ slash / tab\tend")
                                                                                   (Json-String
                                                                                    (controls))
                                                                                   (Json-String
                                                                                    "λ € 😀 \x2028; \x2029; \xfeff;")
                                                                                   (Json-String
                                                                                    (string-append
                                                                                     "a"
                                                                                     (chars
                                                                                      (list 55296))
                                                                                     "b"))
                                                                                   (Json-Array
                                                                                    (Nil))
                                                                                   (Json-Object
                                                                                    (Nil))
                                                                                   (Json-Array
                                                                                    (list
                                                                                     (Json-Integer
                                                                                      1)
                                                                                     (Json-Array
                                                                                      (list
                                                                                       (Json-Integer
                                                                                        2)
                                                                                       (Json-Array
                                                                                        (Nil))))
                                                                                     (Json-Object
                                                                                      (Nil))))
                                                                                   (Json-Object
                                                                                    (list (new Pair
                                                                                            (first
                                                                                             "b")
                                                                                            (second
                                                                                             (Json-Integer
                                                                                              1)))
                                                                                          (new Pair
                                                                                            (first
                                                                                             "a")
                                                                                            (second
                                                                                             (Json-Array
                                                                                              (list
                                                                                               (Json-Bool
                                                                                                #t)
                                                                                               (Json-Null)))))))
                                                                                   (Json-Object
                                                                                    (list (new Pair
                                                                                            (first
                                                                                             "k\"\n")
                                                                                            (second
                                                                                             (Json-String
                                                                                              "v")))
                                                                                          (new Pair
                                                                                            (first
                                                                                             "")
                                                                                            (second
                                                                                             (Json-String
                                                                                              "empty name")))))
                                                                                   (Json-Object
                                                                                    (list (new Pair
                                                                                            (first
                                                                                             "phase")
                                                                                            (second
                                                                                             (Json-String
                                                                                              "failed")))
                                                                                          (new Pair
                                                                                            (first
                                                                                             "id")
                                                                                            (second
                                                                                             (Json-Integer
                                                                                              3)))
                                                                                          (new Pair
                                                                                            (first
                                                                                             "diagnostics")
                                                                                            (second
                                                                                             (Json-Array
                                                                                              (list
                                                                                               (Json-Object
                                                                                                (list
                                                                                                 (new Pair
                                                                                                   (first
                                                                                                    "message")
                                                                                                   (second
                                                                                                    (Json-String
                                                                                                     "unbound name: x")))
                                                                                                 (new Pair
                                                                                                   (first
                                                                                                    "line")
                                                                                                   (second
                                                                                                    (Json-Integer
                                                                                                     12)))))))))
                                                                                          (new Pair
                                                                                            (first
                                                                                             "published")
                                                                                            (second
                                                                                             (Json-Null)))
                                                                                          (new Pair
                                                                                            (first
                                                                                             "runs")
                                                                                            (second
                                                                                             (Json-Array
                                                                                              (Nil)))))))))
                (_ (let ((text (json->string (Json-String (long-text)))))
                     (result-let* ((_ (write-line out (show (string-length text)))))
                       (write-line out (substring text 0 70))))) (_ (write-line out
                                                                                (json->string
                                                                                 (Json-Object
                                                                                  (list (new Pair
                                                                                          (first
                                                                                           "a")
                                                                                          (second
                                                                                           (Json-Integer
                                                                                            1)))
                                                                                        (new Pair
                                                                                          (first
                                                                                           "a")
                                                                                          (second
                                                                                           (Json-Integer
                                                                                            2))))))))
                       (_ (write-line out (json->string (Json-Integer 9223372036854775807)))))
    (write-line out (json->string (Json-Integer -9223372036854775808)))))
