;; Child processes with piped standard streams, a command run to its end,
;; and replacing the program with a command, as the capability
;; `Processes`: a class of its operations. A child's standard streams are
;; ports, read and written as any other. The host's start an operation
;; that waits on the native host and wait by ticket, as (snail shell
;; socket)'s do, and answer what went wrong as an Io-Error. Stage 0's tool runner,
;; host/chez/snail/stage0/process.sls, has the same name; Chez never sees src/.
(define-library (snail shell process)
  (export
   Processes spawn close-input send-signal wait-exit close-process run-command exec-command
   Host-Processes
   Signals termination Host-Signals
   host-processes host-signals
   Command
   Process process-id
   Child-Input child-input
   Child-Output child-output
   Stream Stdout Stderr
   Signal Terminate Kill Interrupt
   Exit Exited Signaled
   Captured)
  (import
   (snail core base)
   (only (snail core io)
         Host
         Process-Environment
         Host-Environment
         host-environment
         Io-Error
         Read-Port
         read-some
         Write-Port
         write-all environment-variable)
   (prefix (snail runtime native process) host-)
   (only (snail core task) through-host))
  (begin

    ;; ---- Public values ----

    ;; What to run: an executable, found on PATH when it has no slash
    ;; (Finding the program, below), its arguments after the name it is run
    ;; as, and the directory it runs in. The program is apart from the
    ;; arguments, so no command is empty.
    (record Command
      ((program String)
       (arguments (List String))
       (directory String)))

    ;; A child: the host's handle and the operating system's process id,
    ;; in a case this library does not export, as a socket's handle is.
    (enum Process
      (Spawned
       ((handle I32)
        (id I32))))

    (define (process-id (child Process)) (→ I32)
      (match child
        ((Spawned _ id) id)))

    (define (process-handle (child Process)) (→ I32)
      (match child
        ((Spawned handle _) handle)))

    ;; A child's standard input, and its standard output or error, as
    ;; ports. A read asks for at most 65,536 bytes; a write writes every
    ;; byte, after any part the host takes.
    (enum Child-Input
      (Input-Of
       ((child Process))))

    (enum Child-Output
      (Output-Of
       ((child Process)
        (stream Stream))))

    (define (child-input (child Process)) (→ Child-Input)
      (Input-Of child))

    (define (child-output (child Process) (stream Stream)) (→ Child-Output)
      (Output-Of child stream))

    (instance (Read-Port Child-Output)
      (define (read-some (port Child-Output) (maximum I64))
        (→ (Result (Option Bytes) Io-Error))
        (! IO Suspend)
        (match port
          ((Output-Of child stream)
           (let ((count (i64->i32 (min (max maximum 1) 65536))))
             (native (lambda (ticket)
                       (host-start-read-output ticket
                                               (process-handle child)
                                               (stream-descriptor stream)
                                               count))
                     held-read))))))

    (instance (Write-Port Child-Input)
      (define (write-all (port Child-Input) (bytes Bytes)) (→ (Result Unit Io-Error)) (! IO Suspend)
        (match port
          ((Input-Of child)
           (let loop ((rest bytes))
             (if (= (array-length rest) 0)
                 (Ok (unit))
                 (match (native (lambda (ticket)
                                  (host-start-write-input ticket (process-handle child) rest))
                                count)
                   ((Ok written) (loop (subarray rest (i32->i64 written) (array-length rest))))
                   ((Err error) (Err error)))))))))

    (enum Stream
      (Stdout)
      (Stderr))

    ;; The signals a program sends, and the two that end it (SIGTERM, SIGKILL,
    ;; SIGINT).
    (enum Signal
      (Terminate)
      (Kill)
      (Interrupt))

    ;; How a child ended: with an exit status, or by a signal, named as the
    ;; operating system names it, such as "SIGTERM".
    (enum Exit
      (Exited
       ((code I32)))
      (Signaled
       ((name String))))

    ;; How a command `run` waited for ended, and everything it wrote.
    (record Captured
      ((exit Exit)
       (stdout Bytes)
       (stderr Bytes)))


    ;; Spawning starts the child with its three standard streams piped to
    ;; the parent. Reading gives an available prefix of at most `maximum`
    ;; bytes, or None at the end of the stream; writing gives the count
    ;; accepted. Closing a process that is still running kills it.
    ;;
    ;; `run-command` runs a command to its end with `input` as its standard input,
    ;; and gives how it ended and what it wrote. It blocks the program: no
    ;; task runs until the child exits, so it serves a tool that runs once,
    ;; and a service spawns instead. `exec-command` replaces the program with the
    ;; command, as execve does: the command takes over this process and its
    ;; standard streams, and nothing of the program runs after. It returns
    ;; only when it cannot, with why.
    (typeclass (Processes P)
      (declare (spawn (processes P) (command Command)) (→ (Result Process Io-Error)) (! IO Suspend))
      (declare (close-input (processes P) (child Process)) (→ (Result Unit Io-Error)) (! IO))
      (declare (send-signal (processes P) (child Process) (signal Signal))
        (→ (Result Unit Io-Error)) (! IO))
      (declare (wait-exit (processes P) (child Process)) (→ (Result Exit Io-Error)) (! IO Suspend))
      (declare (close-process (processes P) (child Process)) (→ (Result Unit Io-Error)) (! IO))
      (declare (run-command (processes P) (command Command) (input Bytes))
        (→ (Result Captured Io-Error)) (! IO))
      (declare (exec-command (processes P) (command Command)) (→ Io-Error) (! IO)))

    ;; Node's child processes, which only a Host makes. It keeps the
    ;; environment whose PATH finds a command's program.
    (enum Host-Processes
      (The-Processes ((environment Host-Environment))))

    (define (host-processes (host Host)) (→ Host-Processes)
      (The-Processes (host-environment host)))

    (define (search-environment (processes Host-Processes)) (→ Host-Environment)
      (match processes
        ((The-Processes environment) environment)))

    (instance (Processes Host-Processes)
      (define (spawn (processes Host-Processes) (command Command))
        (→ (Result Process Io-Error))
        (! IO Suspend)
        (match (located (search-environment processes) command)
          ((Ok path)
           (send-command command path)
           (native host-start-spawn spawned))
          ((Err error) (Err error))))
      (define (close-input (processes Host-Processes) (child Process))
        (→ (Result Unit Io-Error))
        (! IO)
        (answered (host-close-input (process-handle child)) done))
      (define (send-signal (processes Host-Processes) (child Process) (signal Signal))
        (→ (Result Unit Io-Error)) (! IO)
        (answered (host-send-signal (process-handle child) (signal-number signal)) done))
      (define (wait-exit (processes Host-Processes) (child Process))
        (→ (Result Exit Io-Error))
        (! IO Suspend)
        (native (lambda (ticket) (host-start-wait-exit ticket (process-handle child))) held-exit))
      (define (close-process (processes Host-Processes) (child Process))
        (→ (Result Unit Io-Error)) (! IO)
        (answered (host-close-process (process-handle child)) done))
      (define (run-command (processes Host-Processes) (command Command) (input Bytes))
        (→ (Result Captured Io-Error)) (! IO)
        (match (located (search-environment processes) command)
          ((Ok path)
           (send-command command path)
           (answered (host-run input) captured))
          ((Err error) (Err error))))
      (define (exec-command (processes Host-Processes) (command Command)) (→ Io-Error) (! IO)
        (match (located (search-environment processes) command)
          ((Ok path)
           (send-command command path)
           (host-exec)
           (held-error))
          ((Err error) error))))

    ;; ---- Termination ----

    ;; SIGINT and SIGTERM, as values the program can wait for. A program
    ;; opts in by waiting: a signal that arrives while tasks wait in
    ;; `termination` is the result of every such wait, (Interrupt) or
    ;; (Terminate), and one that arrives while none waits ends the program
    ;; as it always has. A wait ends with its signal, so a second signal
    ;; during an orderly shutdown still ends the program at once, unless a
    ;; task waits again.
    (typeclass (Signals S)
      (declare (termination (signals S)) (→ Signal) (! IO Suspend)))

    ;; Node's termination signals, which only a Host makes.
    (enum Host-Signals
      (The-Signals))

    (define (host-signals (host Host)) (→ Host-Signals)
      (The-Signals))

    (instance (Signals Host-Signals)
      (define (termination (signals Host-Signals)) (→ Signal) (! IO Suspend)
        (received-signal (through-host host-start-termination host-finish))))

    ;; Only SIGINT (2) and SIGTERM (15) are delivered to `termination`.

    (define (received-signal (number I32)) (→ Signal)
      (if (= number 2) (Interrupt) (Terminate)))

    ;; The host reads a command a character at a time: its directory, the
    ;; program's path, the name it is run as, then its arguments.

    (define (send-command (command Command) (path String)) (→ Unit) (! IO)
      (for-each send-text
                (Cons (● command directory)
                      (Cons path (Cons (● command program) (● command arguments))))))

    (define (send-text (text String)) (→ Unit) (! IO)
      (for-each host-argument-character (string->list text))
      (host-argument-end))

    (define (stream-descriptor (stream Stream)) (→ I32)
      (match stream
        ((Stdout) 1)
        ((Stderr) 2)))

    ;; POSIX gives these three signals the same numbers everywhere.

    (define (signal-number (signal Signal)) (→ I32)
      (match signal
        ((Terminate) 15)
        ((Kill) 9)
        ((Interrupt) 2)))

    ;; ---- Finding the program ----

    ;; A program with a slash is its own path. One without is found on
    ;; PATH, as execvp finds it: in the first entry holding a regular file
    ;; this process may execute, where an empty entry is the command's
    ;; directory and a relative one is taken from that directory, as the
    ;; child takes it. With no PATH, nothing is found. Finding it here gives
    ;; spawn, run and exec one rule, and the host runs the path it is given.

    (define (located (environment E) (command Command))
      (→ (Result String Io-Error)) (! IO) (∀ (E)) (⊨ (Process-Environment E))
      (let ((program (● command program)))
        (match (string-index program #\/)
          ((Some _) (Ok program))
          ((None)
           (match (find (lambda (path) (executable? (● command directory) path))
                        (candidates environment program))
             ((Some path) (Ok path))
             ((None)
              (Err (new Io-Error (code "ENOENT") (message "the program is not on PATH")))))))))

    ;; Where each entry of PATH, in order, would hold `program`.

    (define (candidates (environment E) (program String))
      (→ (List String)) (! IO)
      (∀ (E))
      (⊨ (Process-Environment E))
      (map (lambda (entry) (string-append (if (= entry "") "." entry) "/" program))
           (path-entries environment)))

    ;; PATH's entries, empty ones included.

    (define (path-entries (environment E))
      (→ (List String))
      (! IO)
      (∀ (E))
      (⊨ (Process-Environment E))
      (match (environment-variable environment "PATH")
        ((Some text) (split-entries text))
        ((None) (Nil))))

    (define (split-entries (text String)) (→ (List String))
      (match (string-index text #\:)
        ((Some index)
         (Cons (substring text 0 index)
               (split-entries (substring text (+ index 1) (string-length text)))))
        ((None) (list text))))

    ;; The host answers with access(2), which WASI lacks: whether `path`,
    ;; taken from `directory`, names a regular file this process may
    ;; execute.

    (define (executable? (directory String) (path String)) (→ Bool) (! IO)
      (send-text directory)
      (send-text path)
      (= (host-executable) 1))

    ;; ---- Native answers ----

    ;; As (snail shell socket) reads its answers, with the table in
    ;; (snail runtime native process).

    (define (native (start (Fn I64 → Unit ! IO)) (success (Fn I32 → T ! IO)))
      (→ (Result T Io-Error)) (! IO Suspend)
      (∀ (T))
      (through-host start (lambda (ticket) (answered (host-finish ticket) success))))

    (define (answered (answer I32) (success (Fn I32 → T ! IO)))
      (→ (Result T Io-Error))
      (! IO)
      (∀ (T))
      (if (< answer 0)
          (Err (held-error))
          (Ok (success answer))))

    ;; A failure holds its code and then its message.
    (define (held-error) (→ Io-Error) (! IO)
      (new Io-Error
        (code (held-text 0))
        (message (match (utf8->string (held-bytes 1))
                   ((Ok text) text)
                   ((Err _) "")))))

    (define (held-bytes (position I32)) (→ Bytes) (! IO)
      (array-generate (i32->i64 (host-held-length position))
                      (lambda (index) (i32->u8 (host-held-byte position (i64->i32 index))))))

    ;; Error codes and signal names are ASCII.

    (define (held-text (position I32)) (→ String) (! IO)
      (string-generate (i32->i64 (host-held-length position))
                       (lambda (index) (i32->char (host-held-byte position (i64->i32 index))))))

    (define (spawned (handle I32)) (→ Process) (! IO)
      (Spawned handle (host-held-number)))

    (define (held-read (answer I32)) (→ (Option Bytes)) (! IO)
      (if (= answer 0) (None) (Some (held-bytes 0))))

    (define (held-exit (answer I32)) (→ Exit) (! IO)
      (if (= answer 0) (Exited (host-held-number)) (Signaled (held-text 0))))

    (define (captured (answer I32)) (→ Captured) (! IO)
      (new Captured (exit (held-exit answer)) (stdout (held-bytes 1)) (stderr (held-bytes 2))))

    (define (count (written I32)) (→ I32) written)

    (define (done (_ I32)) (→ Unit) (unit))))
