(import
 (snail core base)
 (snail core io))

;; Directories, renames, status and links through the runtime, in a scratch
;; directory of this program's own whose name is not all ASCII. Each line
;; is an operation and what it answered, failures included.
(define (root) (→ String) "build/tests/directories-λ")

(define (at (name String)) (→ String)
  (string-append (root) "/" name))

(define (answer (describe (Fn T → String)) (result (Result T File-Error))) (→ String) (∀ (T))
  (match result
    ((Ok value)
     (let ((text (describe value))) (if (= text "") "ok" (string-append "ok " text))))
    ((Err error) (string-append "error: " (file-error-message error)))))

(define (done (value Unit)) (→ String)
  "")

(define (report (out Standard-Output) (label String) (text String))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  (write-line out (string-append label " -> " text)))

(define (kind-name (kind File-Kind)) (→ String)
  (match kind
    ((Regular-File) "file")
    ((Directory) "directory")
    ((Symbolic-Link) "link")
    ((Other-Kind) "other")))

(define (status-text (status File-Status)) (→ String)
  (match (● status kind)
    ((Directory) "directory")
    (kind (string-append (kind-name kind) " of " (repr (● status size)) " bytes, modified "
                         (if (> (● status modified) 0) "after" "before") " 1970"))))

(define (names (entries (List String))) (→ String)
  (string-append "(" (string-join entries " ") ")"))

;; A clock of the program's own, which always reads the same time.
(record Fixed-Clock
  ((nanoseconds I64)))

(instance (Clock Fixed-Clock)
  (define (monotonic-nanoseconds (clock Fixed-Clock)) (→ I64)
    (● clock nanoseconds)))

(define (main (fs Fs) (clock Host-Clock) (out Standard-Output))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  ;; A run removes what an earlier one may have left.
  (ignore (remove-tree fs (root)))
  ;; ---- Making directories ----
  (result-let* ((_ (report out
                           "make root with its parents"
                           (answer done (make-directories fs (root)))))
                (_ (report out "make root again" (answer done (make-directory fs (root)))))
                (_
                 (report out "make without a parent" (answer done (make-directory fs (at "a/b")))))
                (_
                 (report out "make with parents" (answer done (make-directories fs (at "a/b/c")))))
                (_ (report out
                           "make with parents again"
                           (answer done (make-directories fs (at "a/b")))))
                (_ (report out
                           "make with parents and a trailing slash"
                           (answer done (make-directories fs (at "a/b/s/t/")))))
                (_ (report out "make with parents and a doubled slash"
                           (answer done (make-directories fs (at "a/b/g/m//n"))))))
    (let ((file (at "a/four.txt")))
      (expect-file (write-text-file fs file "four" (Create-Or-Replace)) file))
    (result-let* ((_ (report out
                             "make with parents over a file"
                             (answer done (make-directories fs (at "a/four.txt")))))
                  ;; ---- Listing and status ----
                  (_ (report out "list root" (answer names (list-directory fs (root))))))
      (let ((file (at "a/B.txt")))
        (expect-file (write-text-file fs file "B" (Create-Or-Replace)) file))
      (result-let* ((_ (report out "list a" (answer names (list-directory fs (at "a")))))
                    (_ (report out
                               "list a missing directory"
                               (answer names (list-directory fs (at "missing")))))
                    (_ (report out
                               "list a file"
                               (answer names (list-directory fs (at "a/four.txt")))))
                    (_ (report out
                               "status of a file"
                               (answer status-text (file-status fs (at "a/four.txt")))))
                    (_ (report out
                               "status of a directory"
                               (answer status-text (file-status fs (at "a")))))
                    (_ (report out
                               "status of a missing path"
                               (answer status-text (file-status fs (at "missing")))))
                    ;; ---- Renaming ----
                    (_ (report out
                               "rename"
                               (answer done
                                       (rename-file fs (at "a/four.txt") (at "a/renamed.txt")))))
                    (_ (report out "old name exists" (repr (file-exists? fs (at "a/four.txt")))))
                    (_ (report out
                               "new name reads"
                               (let ((file (at "a/renamed.txt")))
                                 (expect-file (read-text-file fs file any-length) file))))
                    (_ (report out "rename over an existing file"
                               (answer done (rename-file fs (at "a/renamed.txt") (at "a/B.txt")))))
                    (_ (report out
                               "replaced file reads"
                               (let ((file (at "a/B.txt")))
                                 (expect-file (read-text-file fs file any-length) file))))
                    (_ (report out
                               "rename a missing path"
                               (answer done (rename-file fs (at "missing") (at "a/elsewhere"))))))
        (ignore (make-directory fs (at "full")))
        (let ((file (at "full/inside")))
          (expect-file (write-text-file fs file "" (Create-Or-Replace)) file))
        (result-let* ((_ (report out
                                 "rename over a full directory"
                                 (answer done (rename-file fs (at "a/b") (at "full")))))
                      (_ (report out
                                 "rename a file over a directory"
                                 (answer done (rename-file fs (at "a/B.txt") (at "full")))))
                      ;; ---- Removing ----
                      (_ (report out
                                 "remove a full directory"
                                 (answer done (remove-directory fs (at "full")))))
                      (_ (report out
                                 "remove a directory as a file"
                                 (answer done (remove-file fs (at "full")))))
                      (_ (report out
                                 "remove a missing file"
                                 (answer done (remove-file fs (at "missing")))))
                      (_ (report out
                                 "remove a file"
                                 (answer done (remove-file fs (at "full/inside")))))
                      (_ (report out
                                 "remove the emptied directory"
                                 (answer done (remove-directory fs (at "full")))))
                      ;; ---- Symbolic links ----
                      (_ (report out
                                 "link"
                                 (answer done (make-symbolic-link fs "a/B.txt" (at "link")))))
                      (_ (report out
                                 "link again"
                                 (answer done (make-symbolic-link fs "a/B.txt" (at "link")))))
                      (_ (report out
                                 "status of the link"
                                 (answer status-text (file-status fs (at "link")))))
                      (_ (report out
                                 "read the link"
                                 (answer (lambda (target) target)
                                         (read-symbolic-link fs (at "link")))))
                      (_ (report out
                                 "read through the link"
                                 ;; A text is read from the file a path names, and
                                 ;; bytes through a link to it.
                                 (let ((file (at "link")))
                                   (match (utf8->string
                                           (expect-file (read-binary-file fs file any-length) file))
                                     ((Ok text) text)
                                     ((Err _) "not text")))))
                      (_ (report out
                                 "followed status of the link"
                                 (answer status-text (followed-status fs (at "link")))))
                      (_ (report out
                                 "link to nothing"
                                 (answer done (make-symbolic-link fs "missing" (at "dangling")))))
                      (_ (report out
                                 "status of the link to nothing"
                                 (answer status-text (file-status fs (at "dangling")))))
                      (_ (report out "followed status of the link to nothing"
                                 (answer status-text (followed-status fs (at "dangling")))))
                      (_ (report out
                                 "remove the link to nothing"
                                 (answer done (remove-file fs (at "dangling")))))
                      (_ (report out "read a file as a link"
                                 (answer (lambda (target) target)
                                         (read-symbolic-link fs (at "a/B.txt")))))
                      (_ (report out "remove the link" (answer done (remove-file fs (at "link")))))
                      (_ (report out "its target remains" (repr (file-exists? fs (at "a/B.txt")))))
                      ;; ---- Hard links ----
                      (_ (report out
                                 "another name"
                                 (answer done
                                         (make-hard-link fs (at "a/B.txt") (at "a/also.txt")))))
                      (_ (report out
                                 "the name again"
                                 (answer done
                                         (make-hard-link fs (at "a/B.txt") (at "a/also.txt")))))
                      (_ (report out
                                 "status of the name"
                                 (answer status-text (file-status fs (at "a/also.txt")))))
                      (_ (report out
                                 "a name for nothing"
                                 (answer done
                                         (make-hard-link fs (at "missing") (at "a/none.txt")))))
                      (_ (report out
                                 "remove the first name"
                                 (answer done (remove-file fs (at "a/B.txt")))))
                      (_ (report out
                                 "the other still reads"
                                 (let ((file (at "a/also.txt")))
                                   (expect-file (read-text-file fs file any-length) file))))
                      (_ (report out
                                 "rename it back"
                                 (answer done (rename-file fs (at "a/also.txt") (at "a/B.txt"))))))
          ;; ---- Removing a tree ----
          (ignore (make-symbolic-link fs "a" (at "a/b/c/up")))
          (result-let* ((_
                         (report out "list root before" (answer names (list-directory fs (root)))))
                        (_ (report out "remove the tree" (answer done (remove-tree fs (root)))))
                        (_ (report out "root exists" (repr (file-exists? fs (root)))))
                        (_
                         (report out "remove the tree again" (answer done (remove-tree fs (root)))))
                        ;; ---- Clock ----
                        (_ (let* ((first (monotonic-nanoseconds clock))
                                  (second (monotonic-nanoseconds clock)))
                             (report out "clock never runs back" (repr (>= second first)))))
                        (_ (report out "a clock of the program's own"
                                   (repr (monotonic-nanoseconds (Fixed-Clock 42))))))
            (Ok (unit))))))))
