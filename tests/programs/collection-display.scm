(import
 (snail core base)
 (snail core io))

;; Presentation is a deliberate choice; Repr remains available independently.
(instance (Show (Option String))
  (define (show (value (Option String))) (→ String)

    (match value
      ((Some text) text)
      ((None) "no input"))))

(instance (Show (List String))
  (define (show (items (List String))) (→ String)
    (string-join items ", ")))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (display out (Some "my string input")))
                (_ (newline out))
                (_ (display out (ann (None) (Option String))))
                (_ (newline out))
                (_ (display out (list "one" "two")))
                (_ (newline out))
                (_ (write out (Some "my string input")))
                (_ (newline out))
                (_ (write out (list "one" "two"))))
    (newline out)))
