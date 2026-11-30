(import
 (snail core base)
 (snail core io))

(define (describe (value (Option (Option I64)))) (→ String)
  (match value
    ((None) "none")
    ((Some (None)) "some none")
    ((Some (Some 0)) "zero")
    ((Some (Some n)) (repr n))))

(define (classify (items (List I64))) (→ String)
  (match items
    ((Nil) "empty")
    ((Cons x (Nil)) (string-append "one " (repr x)))
    ((Cons 1 (Cons _ _)) "starts with one")
    ((Cons _ (Cons y _)) (string-append "second " (repr y)))))

(define (char-kind (c Char)) (→ String)
  (match c
    (#\a "a")
    (#\b "b")
    (_ "other")))

(define (bool-name (b Bool)) (→ String)
  (match b
    (#t "yes")
    (#f "no")))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (result-for-each (lambda (text)
                                      (write-line out text)) (list (describe (None))
                                                                   (describe (Some (None)))
                                                                   (describe (Some (Some 0)))
                                                                   (describe (Some (Some 7))))))
                (_ (result-for-each (lambda (text)
                                      (write-line out text)) (list (classify (list))
                                                                   (classify (list 5))
                                                                   (classify (list 1 2))
                                                                   (classify (list 4 5 6)))))
                (_ (result-for-each (lambda (text)
                                      (write-line out text))
                                    (list (char-kind #\a)
                                          (char-kind #\z)
                                          (bool-name #t)
                                          (bool-name #f))))
                (_ (match "hello"
                     ("hi" (write-line out "no"))
                     ("hello" (write-line out "string literal"))
                     (_ (write-line out "no")))))
    (Ok (unit))))
