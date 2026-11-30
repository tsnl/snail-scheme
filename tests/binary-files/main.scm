(import
 (snail core base)
 (snail core io)
 (snail core task)
 (snail runtime channel))

;; `read-binary-file` answers a file's bytes up to a limit, and each
;; failure as a value. A read while another task is live waits on the host
;; as a task does, so a dispatched read returns before its work, and a
;; timer progresses meanwhile.

(define (check (out Standard-Output) (ok Bool) (label String))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  (if ok (write-line out label) (begin
                                  (panic label)
                                  (Ok (unit)))))

(define (failed? (result (Result Bytes File-Error)) (kind String)) (→ Bool)
  (match result
    ((Err error) (= (repr error) kind))
    ((Ok _) #f)))

(define (sized? (result (Result Bytes File-Error)) (size I64)) (→ Bool)
  (match result
    ((Ok bytes) (= (array-length bytes) size))
    ((Err _) #f)))

(define (cases (fs Fs) (out Standard-Output) (directory String))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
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
                  (_ (check out (failed? (read-binary-file fs path 3) "(Too-Long)") "size bound"))
                  (_ (check out
                            (failed? (read-binary-file fs (string-append directory "/missing") 4)
                                     "(Not-Found)")
                            "missing file"))
                  (_ (check out
                            (failed? (read-binary-file fs path -1) "(Other-Error)")
                            "invalid bound"))
                  (_ (let ((results (ann (make-channel) (Channel (Result Bytes File-Error)))))
                       (dispatch (lambda ()
                                   (ok-or-panic
                                    (send (channel-sender results) (read-binary-file fs path 4)))))
                       (match (stream-poll (channel-stream results))
                         ((Stream-Pending)
                          (result-let* ((_ (write-line out "dispatch returns before work")))
                            (check out
                                   (sized? (expect-item (channel-stream results)) 4)
                                   "dispatched result")))
                         (_ (panic "expected an empty open channel") (Ok (unit)))))))
      (sleep 5)
      (write-line out "timer progresses"))))

(define (main (arguments Arguments) (fs Fs) (out Standard-Output))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  (let ((directory (list-ref (command-line arguments) 1)))
    (ignore (make-directories fs directory))
    (let ((file (string-append directory "/empty")))
      (expect-file (write-text-file fs file "" (Create-Or-Replace)) file))
    (let ((file (string-append directory "/bytes")))
      (expect-file (write-binary-file fs
                                      file
                                      (list->array
                                       (list (i32->u8 97) (i32->u8 0) (i32->u8 98) (i32->u8 255))))
                   file))
    (result-let* ((_ (cases fs out directory)))
      (ignore (remove-tree fs directory))
      (Ok (unit)))))
