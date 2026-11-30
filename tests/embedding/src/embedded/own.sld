;; A build that embeds itself: the producer of the library own.scm
;; imports builds own.scm, whose build would run it again.
(generate-library (embedded own)
                  (import
                   (snail core base)
                   (snail shell project build)
                   (only (snail shell syntax) files-library)
                   (only (snail core io) Arguments Host-Environment Fs Host-Clock)
                   (only (snail shell process) Host-Processes))
                  (legacy-mutation)
                  (lambda ((arguments Arguments)
                           (environment Host-Environment)
                           (processes Host-Processes)
                           (fs Fs)
                           (clock Host-Clock))
                    (files-library fs (list "embedded" "own")
                                   "own-files"
                                   (build-script processes fs clock (producer-tools arguments)
                                                 (script-at fs environment "own.scm")
                                                 (Node)
                                                 (Debug)))))
