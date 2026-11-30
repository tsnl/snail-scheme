;; A recording's entries: a large one comes back whole across its base64
;; lines, an empty one comes back empty, and a reader stops right after
;; the last entry it was asked for.
(import
 (snail core base)
 (snail core io)
 (snail shell graphics renderer))

(legacy-mutation)

(define (recorded) (→ Bytes) (! IO Suspend)
  (let ((sink (byte-writer))
        (bytes (array-generate 24579 (lambda (i) (i32->u8 (i64->i32 (remainder i 251)))))))
    (ok-or-panic (write-entry! sink "resource" bytes))
    (ok-or-panic (write-entry! sink "frame" (array)))
    (written-bytes sink)))

;; One reader for every read, so each continues where the last stopped.
(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let* ((in (buffered-reader (byte-reader (recorded))))
         (each (lambda ((e Entry)) (→ Unit) (! IO Suspend)
                 (ok-or-panic (write-line out
                                          (string-append (● e kind)
                                                         " "
                                                         (repr (array-length (● e bytes))))))
                 (when (= (● e kind) "resource")
                   (let ((b (● e bytes)))
                     (unless (= (u8->i32 (array-ref b 24578)) (i64->i32 (remainder 24578 251)))
                       (panic "lost recorded bytes")))))))
    (result-let* ((_ (write-line out (repr (read-entries! in (Some 0) each))))
                  (_ (write-line out (repr (read-entries! in (Some 1) each))))
                  (_ (write-line out (repr (read-entries! in (None) each)))))
      (write-line out (repr (read-entries! in (Some 4) each))))))
