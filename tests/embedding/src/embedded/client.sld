;; The client page, built when this library is: its producer builds
;; client/main.scm for the browser, and the library links every file of
;; that build.
(generate-library (embedded client)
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
                    (files-library fs (list "embedded" "client")
                                   "client-files"
                                   (build-script processes fs clock (producer-tools arguments)
                                                 (script-at fs environment "client/main.scm")
                                                 (Browser)
                                                 (Debug)))))
