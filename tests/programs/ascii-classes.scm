(import
 (snail core base)
 (snail core io))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-for-each (lambda (number)
                     (let ((char (integer->char number)))
                       (write-line out (string-append (repr (char-whitespace? char)) " "
                                                      (repr (char-numeric? char)) " "
                                                      (repr (char-alphabetic? char))))))
                   (list 9 10 13 32 11 12 47 48 57 58 64 65 90 91 96 97 122 123 160 233 1633 8195)))
