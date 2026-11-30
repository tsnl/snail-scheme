;; Node's child processes and termination signals, as
;; host/native/process-imports.mjs provides them, answered as
;; (snail runtime native socket) answers. A command is sent first, a string
;; at a time, each a character at a time and ended by `argument-end`: its
;; directory, the program's path, the name it is run as, then its
;; arguments. `start-spawn`, `run` and `exec` take the command sent last.
;; `executable` takes a directory and a path sent last, and answers 1 when
;; the path, taken from the directory, names a regular file this process
;; may execute, else 0. A process crosses as the host's handle, which is
;; never 0, and a stream as its descriptor.
;;
;;   operation          answer                number     byte strings
;;   spawn              the handle            its id
;;   read-output        1, or 0 at the end               the bytes
;;   write-input        the count written
;;   wait-exit          0 exited, 1 signaled  its code   the signal's name
;;   run                as wait-exit          its code   the signal's name,
;;                                                       stdout, stderr
;;   termination        the signal's number
;;   close-input,
;;   send-signal,
;;   close-process      0
;;   exec               only a failure
(define-library (snail runtime native process)
  (export
   argument-character
   argument-end
   executable
   start-spawn
   start-read-output
   start-write-input
   start-wait-exit
   start-termination
   finish
   close-input
   send-signal
   close-process
   run
   exec
   held-number
   held-length
   held-byte)
  (import
   (snail core base))
  (begin
    (extern argument-character
            "snail.runtime.native.process"
            "argument-character"
            (Fn Char → Unit ! IO))
    (extern argument-end "snail.runtime.native.process" "argument-end" (Fn → Unit ! IO))
    (extern executable "snail.runtime.native.process" "executable" (Fn → I32 ! IO))
    (extern start-spawn "snail.runtime.native.process" "start-spawn" (Fn I64 → Unit ! IO))
    (extern start-read-output
            "snail.runtime.native.process"
            "start-read-output"
            (Fn I64 I32 I32 I32 → Unit ! IO))
    (extern start-write-input
            "snail.runtime.native.process"
            "start-write-input"
            (Fn I64 I32 Bytes → Unit ! IO))
    (extern start-wait-exit
            "snail.runtime.native.process"
            "start-wait-exit"
            (Fn I64 I32 → Unit ! IO))
    (extern start-termination
            "snail.runtime.native.process"
            "start-termination"
            (Fn I64 → Unit ! IO))
    (extern finish "snail.runtime.native.process" "finish" (Fn I64 → I32 ! IO))
    (extern close-input "snail.runtime.native.process" "close-input" (Fn I32 → I32 ! IO))
    (extern send-signal "snail.runtime.native.process" "send-signal" (Fn I32 I32 → I32 ! IO))
    (extern close-process "snail.runtime.native.process" "close-process" (Fn I32 → I32 ! IO))
    (extern run "snail.runtime.native.process" "run" (Fn Bytes → I32 ! IO))
    (extern exec "snail.runtime.native.process" "exec" (Fn → I32 ! IO))
    (extern held-number "snail.runtime.native.process" "held-number" (Fn → I32 ! IO))
    (extern held-length "snail.runtime.native.process" "held-length" (Fn I32 → I32 ! IO))
    (extern held-byte "snail.runtime.native.process" "held-byte" (Fn I32 I32 → I32 ! IO))))
