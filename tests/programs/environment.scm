(import
 (snail core base)
 (snail core io))

;; The environment and the working directory, read through the
;; `Process-Environment` main asks for. The suite runs with PATH set; the host's
;; own channel for the working directory is hidden.
(define (set? (environment Host-Environment) (name String)) (→ String) (! IO)
  (match (environment-variable environment name)
    ((Some value) (if (= value "") "set, empty" "set"))
    ((None) "unset")))

(define (main (environment Host-Environment) (fs Fs) (out Standard-Output))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (string-append "PATH: " (set? environment "PATH"))))
                (_ (write-line out (string-append "SNAIL_CWD: " (set? environment "SNAIL_CWD"))))
                (_ (write-line out
                               (string-append "an unset variable: "
                                              (set? environment "SNAIL_TEST_SURELY_UNSET"))))
                ;; A relative path resolves against the working directory.
                (_ (match (working-directory environment)
                     ((Some directory)
                      (result-let* ((_ (write-line out
                                                   (if (string-prefix? "/" directory)
                                                       "absolute"
                                                       "relative"))))
                        (ignore (make-directories fs "build/tests"))
                        (expect-file (write-text-file fs
                                                      "build/tests/environment-probe.txt"
                                                      "resolved"
                                                      (Create-Or-Replace))
                                     "build/tests/environment-probe.txt")
                        (result-let* ((_ (write-line out
                                                     (let ((file (string-append directory
                                                                                "/build/tests/environment-probe.txt")))
                                                       (expect-file
                                                        (read-text-file fs file any-length)
                                                        file)))))
                          (ignore (remove-file fs "build/tests/environment-probe.txt"))
                          (Ok (unit))))) ((None) (write-line out "no working directory")))))
    (Ok (unit))))
