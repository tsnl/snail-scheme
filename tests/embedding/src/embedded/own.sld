;; A build that embeds itself: the producer of the library own.scm
;; imports builds own.scm, whose build would run it again.
(generate-library (embedded own)
                  (import
                   (snail core base)
                   (snail shell project build)
                   (snail shell project embed)
                   (only (snail core io) Arguments Process-Environment Fs Clock)
                   (only (snail shell process) Processes))
                  (lambda ((arguments Arguments)
                           (environment Process-Environment)
                           (processes Processes)
                           (fs Fs)
                           (clock Clock))
                    (files-library fs (list "embedded" "own")
                                   "own-files"
                                   (build-script processes fs clock (producer-tools arguments)
                                                 (script-at fs environment "own.scm")
                                                 (Node)
                                                 (Debug)))))
