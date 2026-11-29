;; Bounded whole-file reads through an explicit native filesystem capability.
;; The calling task waits while other tasks run.
;; Neither this operation nor its result promises a disk snapshot.
(define-library (snail shell async-files)
  (export Files
          host-files
          File-Error
          Unavailable
          Invalid-Input
          Too-Large
          Not-Found
          Permission-Denied
          Failed)
  (import
   (snail core base)
   (only (snail core io) Host)
   (snail shell task)
   (prefix (snail runtime native async-files) host-))
  (begin

    ;; ---- Capability and result ----

    (enum File-Error
      (Unavailable)
      (Invalid-Input)
      (Too-Large)
      (Not-Found)
      (Permission-Denied)
      (Failed))

    (record Files
      ((read-file (Fn String I32 → (Result Bytes File-Error)))))

    (define (host-files (host Host)) (→ Files)
      (new Files
        (read-file native-read)))

    ;; ---- Reading ----

    ;; The read runs to completion: the host delivers its result to the
    ;; waiting task, which takes it with `finish`.
    (define (native-read (path String) (maximum I32)) (→ (Result Bytes File-Error))
      (let ((ticket (ticket)))
        (for-each host-path-character (string->list path))
        (let ((id (host-start-read ticket maximum)))
          (await (list ticket))
          (finish id))))

    ;; The host holds bytes only until the next finish; copying does not
    ;; suspend.

    (define (finish (id I64)) (→ (Result Bytes File-Error))
      (let ((answer (host-finish id)))
        (if (< answer 0)
            (Err (failure answer))
            (Ok (array-generate (i32->i64 answer)
                                (lambda (index) (i32->u8 (host-byte (i64->i32 index)))))))))

    (define (failure (code I32)) (→ File-Error)
      (cond ((= code -1) (Unavailable))
            ((= code -2) (Invalid-Input))
            ((= code -3) (Too-Large))
            ((= code -4) (Not-Found))
            ((= code -5) (Permission-Denied))
            (else (Failed))))))
