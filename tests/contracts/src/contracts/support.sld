;; What a contract test runs with and how it checks. A contract test is a
;; program that drives the command line, or a program it built, in
;; directories of its own, and ends at the first expectation that fails,
;; naming it: a panic, so its status is 1.
(define-library (contracts support)
  (export
   Context
   context
   Ran
   command
   snail
   node
   spawned
   read-until
   scratch
   put!
   directories!
   text-of
   resolved
   removed!
   link!
   expect
   expect-text
   succeeded
   failed-with
   contains?
   first-line
   lines)
  (import
   (snail core base)
   (snail core io)
   (only (snail core task) dispatch)
   (only (snail runtime channel)
         channel-sender
         channel-stream
         Channel
         make-channel
         send
         expect-item)
   (snail shell process))
  (begin

    ;; ---- Context ----

    ;; The repository a test checks, and the capabilities it checks with.
    (record Context
      ((root String)
       (fs Fs)
       (processes Host-Processes)
       (environment Host-Environment)))

    (define (context (arguments Arguments)
                     (fs Fs)
                     (processes Host-Processes)
                     (environment Host-Environment))
      (→ Context)
      (match (command-line arguments)
        ((Cons _ (Cons root _))
         (new Context (root root) (fs fs) (processes processes) (environment environment)))
        (_ (panic "usage: TEST ROOT"))))

    ;; ---- Commands ----

    ;; What a command printed and how it ended: its exit status, or -1 when a
    ;; signal ended it.
    (record Ran
      ((stdout String)
       (stderr String)
       (status I64)))

    ;; `program` with `arguments` in `directory`, given `input`, to its end.
    ;; A child that fills a pipe waits until it is read, so its streams are
    ;; read while it runs, before its exit is waited for.
    (define (command (c Context)
                     (program String)
                     (arguments (List String))
                     (directory String)
                     (input String))
      (→ Ran) (! IO Suspend)
      (let ((processes (● c processes)))
        (match (spawn processes
                      (new Command (program program) (arguments arguments) (directory directory)))
          ((Err error) (new Ran (stdout "") (stderr (● error code)) (status 127)))
          ((Ok child)
           (ignore (write-all (child-input child) (string->utf8 input)))
           (ignore (close-input processes child))
           (let* ((output (outputs child)) (exit (wait-exit processes child)))
             (ignore (close-process processes child))
             (new Ran (stdout (● output first))
                  (stderr (● output second))
                  (status (exit-status exit))))))))

    ;; A child's standard output and error, each to its end: the error by a
    ;; task of its own, so a child that fills either pipe is never left
    ;; waiting on the other.
    (define (outputs (child Process)) (→ (Pair String String)) (! IO Suspend)
      (let ((errors (ann (make-channel) (Channel String))))
        (dispatch
         (lambda () (ok-or-panic (send (channel-sender errors) (output-text child (Stderr))))))
        (let ((stdout (output-text child (Stdout))))
          (Pair stdout (expect-item (channel-stream errors))))))

    (define (snail (c Context) (arguments (List String)) (directory String)) (→ Ran) (! IO Suspend)
      (command c (string-append (● c root) "/snail-scheme") arguments directory ""))

    (define (node (c Context) (arguments (List String)) (directory String)) (→ Ran) (! IO Suspend)
      (command c "node" (Cons "--no-warnings" arguments) directory ""))

    ;; A child left running, for a test that talks to it as it runs.
    (define (spawned (c Context) (program String) (arguments (List String)) (directory String))
      (→ Process) (! IO Suspend)
      (match (spawn (● c processes)
                    (new Command (program program) (arguments arguments) (directory directory)))
        ((Ok child) child)
        ((Err error) (panic (string-append program ": " (● error code))))))

    ;; What a running child writes to `stream` until it has written `marker`.
    (define (read-until (c Context) (child Process) (stream Stream) (marker String))
      (→ String)
      (! IO Suspend)
      (let loop ((text ""))
        (if (contains? text marker)
            text
            (match (read-some (child-output child stream) 65536)
              ((Ok (Some chunk)) (loop (string-append text (decoded chunk))))
              (_ (panic (string-append "the child ended before writing " marker ": " text)))))))

    (define (output-text (child Process) (stream Stream)) (→ String) (! IO Suspend)
      (match (read-all (child-output child stream))
        ((Ok bytes) (decoded bytes))
        ((Err error) (string-append "<" (● error message) ">"))))

    (define (decoded (bytes Bytes)) (→ String)
      (match (utf8->string bytes)
        ((Ok text) text)
        ((Err _) "<output that is not UTF-8>")))

    (define (exit-status (exit (Result Exit Io-Error))) (→ I64)
      (match exit
        ((Ok (Exited code)) (i32->i64 code))
        (_ -1)))

    ;; ---- Files ----

    ;; A fresh directory of the test's own, outside the repository, so no
    ;; workspace declaration above it applies.
    (define (scratch (c Context) (name String)) (→ String) (! IO Suspend)
      (let* ((temporary (match (environment-variable (● c environment) "TMPDIR")
                          ((Some directory) directory)
                          ((None) "/tmp")))
             (made
              (command c "mktemp" (list "-d" (string-append temporary "/snail-" name "-XXXXXX"))
                       "/" "")))
        (expect (= (● made status) 0) (string-append "mktemp: " (● made stderr)))
        (trimmed (● made stdout))))

    ;; The directory at `path` and those above it, which the contract
    ;; needs: made, or there already.
    (define (directories! (c Context) (path String)) (→ Unit) (! IO)
      (match (make-directories (● c fs) path)
        ((Ok _) (unit))
        ((Err error) (expect #f (string-append "making " path ": " (file-error-message error))))))

    ;; `text` at `path`, with the directories above it made.
    (define (put! (c Context) (path String) (text String)) (→ Unit) (! IO)
      (match (parent path)
        ((Some directory) (directories! c directory))
        ((None) (unit)))
      (expect-file (write-text-file (● c fs) path text (Create-Or-Replace)) path))

    (define (text-of (c Context) (path String)) (→ String) (! IO)
      (expect-file (read-text-file (● c fs) path any-length) path))

    ;; The path with every symbolic link in it followed.
    (define (resolved (c Context) (path String)) (→ String) (! IO Suspend)
      (let ((ran (command c "realpath" (list path) "/" "")))
        (expect (= (● ran status) 0) (string-append "realpath: " (● ran stderr)))
        (trimmed (● ran stdout))))

    ;; A symbolic link at `path` to `target`, made by the system's `ln`:
    ;; WASI refuses a link to an absolute target.
    (define (link! (c Context) (target String) (path String)) (→ Unit) (! IO Suspend)
      (succeeded (command c "ln" (list "-s" target path) "/" "") "ln")
      (unit))

    (define (removed! (c Context) (path String)) (→ Unit) (! IO)
      (match (remove-tree (● c fs) path)
        (_ (unit))))

    (define (parent (path String)) (→ (Option String))
      (match (string-index-right path #\/)
        ((Some at) (if (= at 0) (None) (Some (substring path 0 at))))
        ((None) (None))))

    ;; ---- Expectations ----

    (define (expect (holds Bool) (what String)) (→ Unit)
      (unless holds (panic what)))

    (define (expect-text (actual String) (wanted String) (what String)) (→ Unit)
      (expect (= actual wanted)
              (string-append what "\n  actual: " actual "\n  wanted: " wanted)))

    ;; A command that ran to status 0, as a test expects of most.
    (define (succeeded (ran Ran) (what String)) (→ Ran)
      (expect (= (● ran status) 0) (string-append what " failed: " (● ran stderr)))
      ran)

    ;; A command that failed and said `part` on standard error.
    (define (failed-with (ran Ran) (part String) (what String)) (→ Unit)
      (expect (and (not (= (● ran status) 0)) (contains? (● ran stderr) part))
              (string-append what ": expected a failure saying " part ", got status "
                             (repr (● ran status)) ": " (● ran stderr))))

    ;; ---- Text ----

    (define (contains? (text String) (part String)) (→ Bool)
      (match (string-search text part 0)
        ((Some _) #t)
        ((None) #f)))

    (define (first-line (text String)) (→ String)
      (match (string-index text #\newline)
        ((Some at) (substring text 0 at))
        ((None) text)))

    (define (lines (text String)) (→ (List String))
      (match (string-index text #\newline)
        ((Some at)
         (Cons (substring text 0 at) (lines (substring text (+ at 1) (string-length text)))))
        ((None) (list text))))

    (define (trimmed (text String)) (→ String)
      (list->string (reverse (drop-whitespace (reverse (string->list text))))))

    (define (drop-whitespace (chars (List Char))) (→ (List Char))
      (match chars
        ((Cons char rest) (if (char-whitespace? char) (drop-whitespace rest) chars))
        ((Nil) chars)))

    ))
