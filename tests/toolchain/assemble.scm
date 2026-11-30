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
  (let loop ((start 0))
    (cond ((> (+ start (string-length part)) (string-length text)) #f)
          ((string=? (substring text start (+ start (string-length part))) part) #t)
          (else (loop (+ start 1))))))

(define (main (arguments Arguments) (fs Fs) (out Output-Port)) (→ Unit)

  (match (command-line arguments)
    ((Cons _ (Cons text (Cons module (Cons runtime (Cons linked (Nil))))))
     (let ((text (read-file fs text)))
       (match (assemble text)
         ((Ok bytes)
          (write-bytes fs module bytes)
          (write-line out "assembled the program"))
         ((Err message) (panic message)))
       (match (link text #u8())
         ((Ok _) (panic "linked an invalid runtime"))
         ((Err _) (unit)))
       (match (link text (read-bytes fs runtime))
         ((Ok bytes)
          (write-bytes fs linked bytes)
          (write-line out "linked the program after a failed link"))
         ((Err message) (panic message)))))
    (_ (panic "usage: assemble PROGRAM.wat MODULE.wasm RUNTIME.wasm LINKED.wasm")))
  (match (assemble "(module\n  (func (result i32) (i32.bogus)))")
    ((Ok _) (write-line out "assembled broken text"))
    ((Err message)
     (write-line out (if (contains? message ":2:23")
                         "broken text names its line and column"
                         message))))
  (unit))
