(import
 (snail core base)
 (snail core io)
 (snail shell text))

;; Files through the host, with a path whose scalars are not all ASCII.
(define (path) (→ String) "build/tests/files-λ😀.txt")

(define (main (fs Fs) (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((file (path)))
    (expect-file (write-text-file fs file "first line\nsecond λ line\n" (Create-Or-Replace)) file))
  (result-let* ((_ (write out (file-exists? fs (path))))
                (_ (newline out)))
    (ok-or-panic (write-string out
                               (let ((file (path)))
                                 (expect-file (read-text-file fs file any-length) file))))
    (write-line out (string-foldcase "Straße ΣΑΣ"))))
