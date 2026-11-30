(import
 (snail core base)
 (snail core io)
 (snail shell text))

;; Files through the host, with a path whose scalars are not all ASCII.
(define (path) (→ String) "build/tests/files-λ😀.txt")

(define (main (fs Fs) (out Standard-Output)) (→ (Result Unit Io-Error))
  (write-file fs (path) "first line\nsecond λ line\n")
  (result-let* ((_ (display out (file-exists? fs (path))))
                (_ (newline out)))
    (ok-or-panic (write-string out (read-file fs (path))))
    (write-line out (string-foldcase "Straße ΣΑΣ"))))
