(import
 (snail core base)
 (snail core io))

(define (root) (→ String) "build/tests/files-create")

(define (report (out Standard-Output) (result (Result Unit File-Error)))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  (write-line out (match result ((Ok _) "created") ((Err (Already-Exists)) "exists") (_ "failed"))))

(define (main (fs Fs) (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (ignore (remove-tree fs (root)))
  (ignore (make-directories fs (root)))
  (result-let* ((_ (report out
                           (write-text-file fs (string-append (root) "/new.txt") "" (Create-New)))))
    (ignore (write-text-file fs (string-append (root) "/new.txt") "kept" (Replace-Existing)))
    (result-let* ((_ (report out
                             (write-text-file fs
                                              (string-append (root) "/new.txt")
                                              ""
                                              (Create-New))))
                  (_ (write-line out
                                 (let ((file (string-append (root) "/new.txt")))
                                   (expect-file (read-text-file fs file any-length) file)))))
      (ignore (make-symbolic-link fs "missing" (string-append (root) "/link.txt")))
      (result-let* ((_ (report out
                               (write-text-file fs
                                                (string-append (root) "/link.txt")
                                                ""
                                                (Create-New))))
                    (_ (write-line out (repr (file-exists? fs (string-append (root) "/missing")))))
                    (_ (write-line out
                                   (match (write-text-file fs
                                                           (string-append (root) "/absent.txt")
                                                           "no"
                                                           (Replace-Existing))
                                     ((Err (Not-Found)) "missing") (_ "wrong"))))
                    (_ (write-line out
                                   (repr (file-exists? fs (string-append (root) "/absent.txt"))))))
        (ignore
         (write-text-file fs (string-append (root) "/either.txt") "first" (Create-Or-Replace)))
        (ignore
         (write-text-file fs (string-append (root) "/either.txt") "second" (Create-Or-Replace)))
        (result-let* ((_ (write-line out
                                     (let ((file (string-append (root) "/either.txt")))
                                       (expect-file (read-text-file fs file any-length) file)))))
          (ignore (remove-tree fs (root)))
          (Ok (unit)))))))
