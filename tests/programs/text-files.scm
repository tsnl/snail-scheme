(import
 (snail core base)
 (snail core io))

;; Whole texts through the runtime, in a scratch directory of this
;; program's own: a text written and read back, and each failure a value,
;; where read-file and write-file would fail the program. Each line is an
;; operation and what it answered.
(define (root) (→ String) "build/tests/text-files")

(define (at (name String)) (→ String)
  (string-append (root) "/" name))

(define (report (out Standard-Output) (label String) (text String))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  (write-line out (string-append label " -> " text)))

;; What a read answered, the text described by `describe`.
(define (read-report (fs Fs)
                     (out Standard-Output)
                     (label String)
                     (name String)
                     (limit I64)
                     (describe (Fn String → String)))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (report out label (match (read-text-file fs (at name) limit)
                      ((Ok text) (string-append "ok " (describe text)))
                      ((Err error) (string-append "error: " (file-error-message error))))))

(define (as-is (text String)) (→ String)
  text)

(define (characters (text String)) (→ String)
  (string-append (repr (string-length text)) " characters"))

(define (write-report (fs Fs) (out Standard-Output) (label String) (name String) (text String))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (report out label (match (write-text-file fs (at name) text (Create-Or-Replace))
                      ((Ok _) "ok")
                      ((Err error) (string-append "error: " (file-error-message error))))))

(define (main (fs Fs) (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (ignore (remove-tree fs (root)))
  (ignore (make-directories fs (root)))
  (result-let* ((_ (write-report fs out "write" "λ.txt" "one λ, two"))
                (_ (read-report fs out "read" "λ.txt" 64 as-is))
                (_ (read-report fs out "read at its length" "λ.txt" 11 as-is))
                (_ (read-report fs out "read past its limit" "λ.txt" 10 as-is))
                (_ (write-report fs out "replace" "λ.txt" "short"))
                (_ (read-report fs out "read again" "λ.txt" 64 as-is))
                (_ (write-report fs
                                 out
                                 "write a NUL"
                                 "nul.txt"
                                 (string-append "a" (make-string 1 #\null) "b")))
                (_ (read-report fs out "read a NUL" "nul.txt" 64 characters)))
    (let ((file (at "latin1.txt")))
      (expect-file (write-binary-file fs file (list->array (list (i32->u8 233)))) file))
    (result-let* ((_ (read-report fs out "read Latin-1" "latin1.txt" 64 as-is)))
      (ignore (make-symbolic-link fs "λ.txt" (at "link")))
      (result-let* ((_ (read-report fs out "read a link" "link" 64 as-is))
                    (_ (read-report fs out "read a directory" "" 64 as-is))
                    (_ (read-report fs out "read nothing" "missing" 64 as-is))
                    (_ (write-report fs out "write into nothing" "missing/file" "text"))
                    (_ (write-report fs
                                     out
                                     "write a path with a NUL"
                                     (string-append "a" (make-string 1 #\null) "b")
                                     "text")))
        (ignore (remove-tree fs (root)))
        (Ok (unit))))))
