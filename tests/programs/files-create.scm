(import
 (snail core base)
 (snail core io))

(define (root) (→ String) "build/tests/files-create")

(define (report (out Output-Port) (result (Result Unit File-Error))) (→ Unit)
  (write-line out (match result ((Ok _) "created") ((Err (Already-Exists)) "exists") (_ "failed"))))

(define (main (fs Fs) (out Output-Port)) (→ Unit)
  (ignore (remove-tree fs (root)))
  (ignore (make-directories fs (root)))
  (report out (write-text-file fs (string-append (root) "/new.txt") "" (Create-New)))
  (ignore (write-text-file fs (string-append (root) "/new.txt") "kept" (Replace-Existing)))
  (report out (write-text-file fs (string-append (root) "/new.txt") "" (Create-New)))
  (write-line out (read-file fs (string-append (root) "/new.txt")))
  (ignore (make-symbolic-link fs "missing" (string-append (root) "/link.txt")))
  (report out (write-text-file fs (string-append (root) "/link.txt") "" (Create-New)))
  (write-line out (show (file-exists? fs (string-append (root) "/missing"))))
  (write-line out
              (match (write-text-file fs
                                      (string-append (root) "/absent.txt")
                                      "no"
                                      (Replace-Existing))
                ((Err (Not-Found)) "missing") (_ "wrong")))
  (write-line out (show (file-exists? fs (string-append (root) "/absent.txt"))))
  (ignore (write-text-file fs (string-append (root) "/either.txt") "first" (Create-Or-Replace)))
  (ignore (write-text-file fs (string-append (root) "/either.txt") "second" (Create-Or-Replace)))
  (write-line out (read-file fs (string-append (root) "/either.txt")))
  (ignore (remove-tree fs (root)))
  (unit))
