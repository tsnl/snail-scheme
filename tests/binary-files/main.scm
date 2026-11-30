(import
 (snail core base)
 (snail core io)
 (snail core task))

;; `read-binary-file` answers a file's bytes up to a limit, and each
;; failure as a value. A read while another task is live waits on the host
;; as a task does, so a dispatched read returns before its work, and a
;; timer progresses meanwhile.

(define (check (out Standard-Output) (ok Bool) (label String)) (→ (Result Unit Io-Error))
  (if ok (write-line out label) (begin
                                  (panic label)
                                  (Ok (unit)))))

(define (failed? (result (Result Bytes Io-Error)) (code String)) (→ Bool)
  (match result
    ((Err error) (string=? (● error code) code))
    ((Ok _) #f)))

(define (sized? (result (Result Bytes Io-Error)) (size I64)) (→ Bool)
  (match result
    ((Ok bytes) (= (array-length bytes) size))
    ((Err _) #f)))

(define (cases (fs Fs) (out Standard-Output) (directory String)) (→ (Result Unit Io-Error))
  (let ((path (string-append directory "/bytes")))
    (result-let* ((_
                   (check out (sized? (read-binary-file fs (string-append directory "/empty") 0) 0)
                          "empty file"))
                  (_ (check out
                            (match (read-binary-file fs path 4)
                              ((Ok bytes) (and (= (array-length bytes) 4)
                                               (= (array-ref bytes 1) (i32->u8 0))
                                               (= (array-ref bytes 3) (i32->u8 255))))
                              (_ #f))
                            "exact limit"))
                  (_ (check out (failed? (read-binary-file fs path 3) "EFBIG") "size bound"))
                  (_ (check out
                            (failed? (read-binary-file fs (string-append directory "/missing") 4)
                                     "ENOENT")
                            "missing file"))
                  (_ (check out (failed? (read-binary-file fs path -1) "EINVAL") "invalid bound"))
                  (_ (let ((results (ann (make-mailbox) (Mailbox (Result Bytes Io-Error)))))
                       (dispatch (lambda () (mailbox-post results (read-binary-file fs path 4))))
                       (match (mailbox-try-receive results)
                         ((None) (result-let* ((_ (write-line out "dispatch returns before work")))
                                   (check out
                                          (sized? (mailbox-receive results) 4)
                                          "dispatched result")))
                         ((Some _) (panic "dispatch ran inline") (Ok (unit)))))))
      (sleep 5)
      (write-line out "timer progresses"))))

(define (main (arguments Arguments) (fs Fs) (out Standard-Output)) (→ (Result Unit Io-Error))
  (let ((directory (list-ref (command-line arguments) 1)))
    (ignore (make-directories fs directory))
    (write-file fs (string-append directory "/empty") "")
    (write-bytes fs (string-append directory "/bytes")
                 (list->array (list (i32->u8 97) (i32->u8 0) (i32->u8 98) (i32->u8 255))))
    (result-let* ((_ (cases fs out directory)))
      (ignore (remove-tree fs directory))
      (Ok (unit)))))
