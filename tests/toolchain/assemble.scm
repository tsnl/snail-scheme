;; The toolchain's in-process assembler, (snail shell assembler), from a
;; tool linked with the toolchain's runtime:
;;
;;   assemble PROGRAM.wat MODULE.wasm RUNTIME.wasm LINKED.wasm
;;
;; assembles the compiler's text for a program into MODULE.wasm, which the
;; test then runs, and shows that broken text fails naming its line and
;; column.
(import
 (snail core base)
 (snail core io)
 (snail shell assembler))

(define (contains? (text String) (part String)) (→ Bool)
  (match (string-search text part 0)
    ((Some _) #t)
    ((None) #f)))

(define (main (arguments Arguments) (fs Fs) (out Standard-Output))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  (result-let* ((_ (match (command-line arguments)
                     ((Cons _ (Cons text (Cons module (Cons runtime (Cons linked (Nil))))))
                      (let ((text (expect-file (read-text-file fs text any-length) text)))
                        (result-let* ((_ (match (assemble text)
                                           ((Ok bytes)
                                            (expect-file (write-binary-file fs module bytes) module)
                                            (write-line out "assembled the program"))
                                           ((Err message) (panic message) (Ok (unit))))))
                          (match (link text #u8())
                            ((Ok _) (panic "linked an invalid runtime"))
                            ((Err _) (unit)))
                          (match (link text
                                       (expect-file (read-binary-file fs runtime any-length)
                                                    runtime))
                            ((Ok bytes)
                             (expect-file (write-binary-file fs linked bytes) linked)
                             (write-line out "linked the program after a failed link"))
                            ((Err message) (panic message) (Ok (unit)))))))
                     (_ (panic "usage: assemble PROGRAM.wat MODULE.wasm RUNTIME.wasm LINKED.wasm")
                        (Ok (unit)))))
                (_ (match (assemble "(module\n  (func (result i32) (i32.bogus)))")
                     ((Ok _) (write-line out "assembled broken text"))
                     ((Err message) (write-line out (if (contains? message ":2:23")
                                                        "broken text names its line and column"
                                                        message))))))
    (Ok (unit))))
