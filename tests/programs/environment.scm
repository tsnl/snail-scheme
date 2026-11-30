(import
 (snail core base)
 (snail core io))

;; The environment and the working directory, read through the
;; `Process-Environment` main asks for. The suite runs with PATH set; the host's
;; own channel for the working directory is hidden.
(define (set? (environment Process-Environment) (name String)) (→ String)
  (match ((● environment variable) name)
    ((Some value) (if (string=? value "") "set, empty" "set"))
    ((None) "unset")))

(define (main (environment Process-Environment) (fs Fs) (out Output-Port)) (→ Unit)
  (write-line out (string-append "PATH: " (set? environment "PATH")))
  (write-line out (string-append "SNAIL_CWD: " (set? environment "SNAIL_CWD")))
  (write-line out
              (string-append "an unset variable: " (set? environment "SNAIL_TEST_SURELY_UNSET")))
  ;; A relative path resolves against the working directory.
  (match ((● environment directory))
    ((Some directory)
     (write-line out (if (string-prefix? "/" directory) "absolute" "relative"))
     (ignore (make-directories fs "build/tests"))
     (write-file fs "build/tests/environment-probe.txt" "resolved")
     (write-line out (read-file fs (string-append directory "/build/tests/environment-probe.txt")))
     (ignore (remove-file fs "build/tests/environment-probe.txt"))
     (unit))
    ((None) (write-line out "no working directory")))
  (unit))
