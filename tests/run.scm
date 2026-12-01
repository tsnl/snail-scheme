;; The test suite, after the compiler's unit tests (tests/unit.scm, on
;; Chez): every program is built by ./snail-scheme, as a user's is, and run
;; on its host.
;;
;;   ./snail-scheme run --target node tests/run.scm ROOT [NAME ...]
;;
;; - A program NAME.scm of a suite must print NAME.out exactly, its standard
;;   output and then its standard error, or fail to build with each line of
;;   NAME.err in its diagnostics, in order. NAME.in supplies standard input
;;   when present.
;; - Checks: a fixture built and handed to its check script, the command
;;   line's own contracts, and the suites that are scripts already.
;;
;; With names, only the programs so named run. Programs build and run eight
;; at a time, each a task waiting on its child processes. Every build's
;; output is removed first, so nothing here grows. A failed run panics, so
;; its status is 1.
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
       expect-item
       stream-next
       close-sender
       Sender)
 (rename (only (snail runtime channel) Stream) (Stream Item-Stream))
 (snail shell process))

;; ---- Commands ----

;; Where the suite runs, and what it runs with.
(record Suite
  ((root String)
   (fs Fs)
   (processes Host-Processes)
   (out Standard-Output)))

;; What a command printed and how it ended: its exit status, or -1 when a
;; signal ended it.
(record Ran
  ((stdout String)
   (stderr String)
   (status I64)))

(define (path (suite Suite) (relative String)) (→ String)
  (string-append (● suite root) "/" relative))

;; A directory the runner needs, made or there already.
(define (made (result (Result Unit File-Error))) (→ Unit)
  (match result
    ((Ok _) (unit))
    ((Err error)
     (panic (string-append "cannot make a test directory: " (file-error-message error))))))

;; `program` run in the root with `arguments`, given `input`. A child
;; that fills a pipe waits until it is read, so its streams are read
;; while it runs, before its exit is waited for.
(define (command (suite Suite) (program String) (arguments (List String)) (input Bytes))
  (→ Ran)
  (! IO Suspend)
  (let ((processes (● suite processes)))
    (match (spawn processes
                  (new Command (program program) (arguments arguments) (directory (● suite root))))
      ((Err error) (new Ran (stdout "") (stderr (● error code)) (status 127)))
      ((Ok child)
       ;; A child may stop before it reads its input, so closing that input
       ;; can fail; its status and output say what happened.
       (ignore (write-all (child-input child) input))
       (let* ((_ (close-input processes child))
              (output (outputs child))
              (exit (wait-exit processes child))
              (_ (close-process processes child)))
         (new Ran
           (stdout (● output first))
           (stderr (● output second))
           (status (exit-status exit))))))))

;; A child's standard output and error, each to its end: the error by a
;; task of its own, so a child that fills either pipe is never left
;; waiting on the other.
(define (outputs (child Process)) (→ (Pair String String)) (! IO Suspend)
  (let ((errors (ann (make-channel) (Channel String))))
    (dispatch (lambda () (ok-or-panic (send (channel-sender errors) (output-text child (Stderr))))))
    (let ((stdout (output-text child (Stdout))))
      (Pair stdout (expect-item (channel-stream errors))))))

;; A stream's bytes up to its end, as text; bytes that are not UTF-8 are
;; reported as such, which no expected output contains.
(define (output-text (child Process) (stream Stream)) (→ String) (! IO Suspend)
  (match (read-all (child-output child stream))
    ((Ok bytes)
     (match (utf8->string bytes)
       ((Ok text) text)
       ((Err _) "<output that is not UTF-8>")))
    ((Err error) (string-append "<" (● error message) ">"))))

(define (exit-status (exit (Result Exit Io-Error))) (→ I64)
  (match exit
    ((Ok (Exited code)) (i32->i64 code))
    (_ -1)))

(define (printed (ran Ran)) (→ String)
  (string-append (● ran stdout) (● ran stderr)))

(define (snail (suite Suite) (arguments (List String))) (→ Ran) (! IO Suspend)
  (command suite (path suite "snail-scheme") arguments #u8()))

(define (node (suite Suite) (arguments (List String)) (input Bytes)) (→ Ran) (! IO Suspend)
  (command suite "node" (Cons "--no-warnings" arguments) input))

;; Builds `source`, a path from the root, for `target`: its module's path,
;; or the failure's text.
(define (build (suite Suite) (source String) (target String))
  (→ (Result String String))
  (! IO Suspend)
  (let ((built (snail suite (list "build" "--target" target source))))
    (if (= (● built status) 0)
        (Ok (string-append (trimmed (● built stdout)) "/" (base-name source) ".wasm"))
        (Err (● built stderr)))))

;; Runs a built module on Node, as `snail-scheme run` would.
(define (run-module (suite Suite) (module String) (arguments (List String)) (input Bytes))
  (→ Ran)
  (! IO Suspend)
  (node suite (Cons (path suite "host/native/run-snail.mjs") (Cons module arguments)) input))

;; ---- Text ----

;; A path's last part without its extension.
(define (base-name (file String)) (→ String)
  (let* ((name (last-part file #\/))
         (dot (string-index-right name #\.)))
    (match dot
      ((Some at) (substring name 0 at))
      ((None) name))))

(define (last-part (text String) (separator Char)) (→ String)
  (match (string-index-right text separator)
    ((Some at) (substring text (+ at 1) (string-length text)))
    ((None) text)))

(define (trimmed (text String)) (→ String)
  (list->string (reverse (drop-whitespace (reverse (string->list text))))))

(define (drop-whitespace (chars (List Char))) (→ (List Char))
  (match chars
    ((Cons char rest) (if (char-whitespace? char) (drop-whitespace rest) chars))
    ((Nil) chars)))

;; Where `part` first occurs in `text` at or after `from`.
(define (contains-in-order? (text String) (parts (List String))) (→ Bool)
  (let loop ((parts parts) (from 0))
    (match parts
      ((Nil) #t)
      ((Cons part rest)
       (match (string-search text part from)
         ((Some at) (loop rest (+ at (string-length part))))
         ((None) #f))))))

(define (lines (text String)) (→ (List String))
  (match (string-index text #\newline)
    ((Some at) (Cons (substring text 0 at) (lines (substring text (+ at 1) (string-length text)))))
    ((None) (if (= text "") (Nil) (list text)))))

(define (has-suffix? (text String) (suffix String)) (→ Bool)
  (and (>= (string-length text) (string-length suffix))
       (=
        (substring text (- (string-length text) (string-length suffix)) (string-length text))
        suffix)))

;; ---- Reporting ----

(define (fail (suite Suite) (name String) (problem String) (detail String)) (→ Bool) (! IO Suspend)
  (report! suite (string-append "FAIL " name ": " problem "\n" detail))
  #f)

;; A line of the run's report. A runner that cannot report stops.
(define (report! (suite Suite) (text String)) (→ Unit) (! IO Suspend)
  (match (write-line (● suite out) text)
    ((Ok _) (unit))
    ((Err error) (panic (string-append "the report cannot be written: " (● error message))))))

(define (read-text (suite Suite) (relative String)) (→ String) (! IO)
  (let ((file (path suite relative)))
    (expect-file (read-text-file (● suite fs) file any-length) file)))

(define (exists? (suite Suite) (relative String)) (→ Bool) (! IO)
  (file-exists? (● suite fs) (path suite relative)))

;; ---- Programs ----

(define (program (suite Suite) (directory String) (name String)) (→ Bool) (! IO Suspend)
  (let* ((base (string-append directory "/" name))
         (built (build suite (string-append base ".scm") "node")))
    (if (exists? suite (string-append base ".err"))
        (diagnosed suite name built (read-text suite (string-append base ".err")))
        (match built
          ((Err failure) (fail suite name "compile failed" failure))
          ((Ok module) (printed-as-expected suite name base module))))))

(define (diagnosed (suite Suite) (name String) (built (Result String String)) (wanted String))
  (→ Bool) (! IO Suspend)
  (match built
    ((Ok _) (fail suite name "compiled, but a diagnostic was expected" ""))
    ((Err failure)
     (or (contains-in-order? failure (lines wanted))
         (fail suite name "wrong diagnostic" (string-append failure "\nexpected: " wanted))))))

(define (printed-as-expected (suite Suite) (name String) (base String) (module String))
  (→ Bool)
  (! IO Suspend)
  (if (not (exists? suite (string-append base ".out")))
      (fail suite name "no expected output" "")
      (let* ((input (if (exists? suite (string-append base ".in"))
                        (let ((file (path suite (string-append base ".in"))))
                          (expect-file (read-binary-file (● suite fs) file any-length) file))
                        #u8()))
             (output (printed (run-module suite module (Nil) input)))
             (wanted (read-text suite (string-append base ".out"))))
        (or (= output wanted)
            (fail suite name "wrong output" (string-append output "\nexpected:\n" wanted))))))

;; The programs of a suite directory, named by `selected` when it names any.
(define (programs (suite Suite) (directory String) (selected (List String)))
  (→ (List (Fn → Bool ! IO Suspend)))
  (! IO)
  (let* ((files (match (list-directory (● suite fs) (path suite directory))
                  ((Ok files) files)
                  ((Err _) (Nil))))
         (names (list-sort <
                           (map (lambda (file) (substring file 0 (- (string-length file) 4)))
                                (filter (lambda (file) (has-suffix? file ".scm")) files)))))
    (map (lambda (name) (lambda () (program suite directory name)))
         (filter (lambda (name) (or (null? selected) (member? name selected))) names))))

;; ---- Checks ----

;; A fixture built for `target` and handed to a script, which fails by its
;; status.
(define (fixture (suite Suite) (name String) (source String) (script String) (target String))
  (→ (Fn → Bool ! IO Suspend))
  (lambda ()
    (match (build suite source target)
      ((Err failure) (fail suite name "compile failed" failure))
      ((Ok module)
       (let ((checked (node suite (list (path suite script) module) #u8())))
         (or (= (● checked status) 0) (fail suite name "failed" (printed checked))))))))

;; A suite that is a script already, given the root.
(define (script (suite Suite) (name String) (flags (List String))) (→ (Fn → Bool ! IO Suspend))
  (lambda ()
    (let ((ran (node suite
                     (append flags
                             (list (path suite (string-append "tests/" name ".mjs"))
                                   (● suite root)))
                     #u8())))
      (or (= (● ran status) 0) (fail suite name "failed" (printed ran))))))

;; A contract test, a snail-scheme program under tests/contracts run with
;; the root, which panics at the first expectation that fails.
(define (contract (suite Suite) (name String)) (→ (Fn → Bool ! IO Suspend))
  (lambda ()
    (match (build suite (string-append "tests/contracts/" name ".scm") "node")
      ((Err failure) (fail suite name "compile failed" failure))
      ((Ok module)
       (let ((ran (run-module suite module (list (● suite root)) #u8())))
         (or (= (● ran status) 0) (fail suite name "failed" (printed ran))))))))

;; A run's status is its program's. A panic exits with 1, and a trap is 2.
(define (exit-statuses (suite Suite)) (→ Bool) (! IO Suspend)
  (let ((run (lambda ((file String))
               (→ Ran)
               (! IO Suspend)
               (snail suite (list "run" "--target" "node" file)))))
    (let ((failed (run "tests/tasks/failure.scm")))
      (if (not (and (= (● failed status) 1) (= (● failed stdout) "")))
          (fail suite "command line"
                "a fatal child panic must exit with status 1 before starting queued siblings"
                (printed failed))
          (let ((trapped (run "tests/programs/traps.scm")))
            (or (= (● trapped status) 2)
                (fail suite "command line" "a trap must be status 2" (● trapped stderr))))))))

;; Whole binary files, read as a task waits: each failure a value, and
;; other tasks running meanwhile.
(define (binary-files (suite Suite)) (→ Bool) (! IO Suspend)
  (match (build suite "tests/binary-files/main.scm" "node")
    ((Err failure) (fail suite "binary files" "compile failed" failure))
    ((Ok module)
     (let ((output
            (printed
             (run-module suite module (list (path suite "build/tests/binary-files")) #u8()))))
       (or (= output (read-text suite "tests/binary-files/main.out"))
           (fail suite "binary files" "wrong output" output))))))

;; The toolchain's runtime assembles in-process: a tool linked with it
;; turns a program's text into a module and links it, which must print what
;; the program prints, and names the line and column of broken text.
(define (toolchain-assembler (suite Suite)) (→ Bool) (! IO Suspend)
  (let ((directory "build/tests/toolchain")
        (wat (snail suite (list "wat" "--target" "node" "examples/fibonacci.scm"))))
    (made (make-directories (● suite fs) (path suite directory)))
    (if (not (and (= (● wat status) 0) (some? (string-search (● wat stdout) "(func $main" 0))))
        (fail suite "toolchain assembler" "wat printed no module text" (● wat stderr))
        (begin
          (let ((file (path suite "build/tests/toolchain/fibonacci.wat")))
            (expect-file (write-text-file (● suite fs) file (● wat stdout) (Create-Or-Replace))
                         file))
          (match (build suite "tests/toolchain/assemble.scm" "node")
            ((Err failure) (fail suite "toolchain assembler" "compile failed" failure))
            ((Ok tool) (assembled suite tool)))))))

(define (assembled (suite Suite) (tool String)) (→ Bool) (! IO Suspend)
  (let* ((tools (lines (● (command suite (path suite "scripts/bootstrap") (Nil) #u8()) stdout)))
         (runtime (list-ref tools 1))
         (file (lambda ((name String))
                 (→ String)
                 (path suite (string-append "build/tests/toolchain/" name))))
         (output (printed (run-module suite tool
                                      (list (file "fibonacci.wat")
                                            (file "fibonacci.wasm")
                                            runtime
                                            (file "linked.wasm"))
                                      #u8()))))
    (if (not (= output
                (string-append
                 "assembled the program\nlinked the program after a failed link\n"
                 "broken text names its line and column\n")))
        (fail suite "toolchain assembler" "assembling failed" output)
        (let ((ran (printed (node suite
                                  (list (path suite "host/native/run-snail.mjs")
                                        (file "linked.wasm"))
                                  #u8()))))
          (or (= ran (read-text suite "examples/fibonacci.out"))
              (fail suite "toolchain assembler" "the module printed" ran))))))

(define (some? (found (Option I64))) (→ Bool)
  (match found
    ((Some _) #t)
    ((None) #f)))

;; The book's preprocessor, tools/highlight-book.scm, on a small book.
(define (book-highlighter (suite Suite)) (→ Bool) (! IO Suspend)
  (match (build suite "tools/highlight-book.scm" "node")
    ((Err failure) (fail suite "book highlighter" "compile failed" failure))
    ((Ok module)
     (let ((checked (node suite
                          (list (path suite "tests/highlight-book.mjs") (● suite root) module)
                          #u8())))
       (or (= (● checked status) 0) (fail suite "book highlighter" "failed" (printed checked)))))))

(define (checks (suite Suite)) (→ (List (Fn → Bool ! IO Suspend)))
  (concatenate
   (list
    (list (lambda () (exit-statuses suite))
          (lambda () (binary-files suite))
          (lambda () (toolchain-assembler suite))
          (lambda () (book-highlighter suite))
          (fixture suite
                   "host values"
                   "tests/host-values/main.scm"
                   "tests/host-values/check.mjs"
                   "node")
          (fixture suite
                   "host boundary"
                   "tests/host-boundary/main.scm"
                   "tests/host-boundary/check.mjs"
                   "node")
          (fixture suite
                   "host snapshot stream"
                   "tests/host-boundary/snapshots.scm"
                   "tests/host-boundary/check.mjs"
                   "node")
          (fixture suite "continuation host boundary" "tests/host-boundary/transfers.scm"
                   "tests/host-boundary/transfers.mjs" "node")
          (fixture suite
                   "socket boundary"
                   "tests/socket-boundary/main.scm"
                   "tests/socket-boundary/check.mjs"
                   "node")
          (fixture suite
                   "termination"
                   "tests/termination/main.scm"
                   "tests/termination/check.mjs"
                   "node")
          (fixture suite
                   "app runtime"
                   "tests/app-runtime/main.scm"
                   "tests/app-runtime/check.mjs"
                   "browser"))
    (map (lambda (name) (contract suite name))
         (list "scripts" "workspaces" "launcher" "script-failures" "script-builds" "embedding"))
    (map (lambda (name) (script suite name (Nil)))
         (list "script-run" "script-resources" "web-zip" "lsp" "tree-sitter"
               "vscode" "tcp" "udp" "sf-relief" "format-scheme" "siegework/headless"))
    (list (script suite "udp" (list "--test-udp-no-try-send"))))))

;; ---- The run ----

(type Test-Case (Fn → Bool ! IO Suspend))

;; Each pull takes the next case. A worker reports its own total when
;; the shared stream ends, even when it started after the last case ran.
(define (worker (cases (Item-Stream Test-Case)) (done (Sender I64))) (→ Unit) (! IO Suspend)
  (let work ((passed 0))
    (match (stream-next cases)
      ((None) (ok-or-panic (send done passed)))
      ((Some run) (work (if (run) (+ passed 1) passed))))))

(define (case-stream (cases (List Test-Case))) (→ (Item-Stream Test-Case)) (! IO)
  (let* ((work (make-channel)) (sender (channel-sender work)))
    (for-each (lambda (run) (ok-or-panic (send sender run))) cases)
    (close-sender sender)
    (channel-stream work)))

;; What the suite's builds publish, removed so that no run adds to the
;; last, but for the runner's own build.
(define (clean! (suite Suite)) (→ Unit) (! IO)
  (for-each (lambda (output) (removed! suite output))
            (list "build/examples"
                  "build/tools"
                  "tests/programs/build"
                  "tests/host-boundary/build"
                  "tests/contracts/build"))
  (match (list-directory (● suite fs) (path suite "build/tests"))
    ((Ok entries)
     (for-each (lambda (entry) (removed! suite (string-append "build/tests/" entry)))
               (filter kept? entries)))
    ((Err _) (unit))))

;; The runner's own build, `run`, and the generation beside it, whose name
;; begins with a dot, as every generation's does.
(define (kept? (entry String)) (→ Bool)
  (or (= entry "run") (string-prefix? "." entry)))

;; A tree removed, or already gone.
(define (removed! (suite Suite) (relative String)) (→ Unit) (! IO)
  (match (remove-tree (● suite fs) (path suite relative))
    (_ (unit))))

(define (run! (suite Suite) (selected (List String))) (→ Unit) (! IO Suspend)
  (clean! suite)
  (let* ((cases (append (concatenate (map (lambda (directory) (programs suite directory selected))
                                          (list "examples" "tests/programs" "tests/siegework")))
                        (if (null? selected) (checks suite) (Nil))))
         (work (case-stream cases))
         (done (ann (make-channel) (Channel I64)))
         (jobs (iota 8)))
    (for-each (lambda (_) (dispatch (lambda () (worker work (channel-sender done))))) jobs)
    (let* ((passed (fold-left (lambda (total _) (+ total (expect-item (channel-stream done))))
                              0 jobs))
           (summary (string-append (repr passed) "/" (repr (length cases)) " passed")))
      (report! suite summary)
      (unless (= passed (length cases)) (panic summary)))))

(define (main (arguments Arguments) (fs Fs) (processes Host-Processes) (out Standard-Output))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (match (command-line arguments)
    ((Cons _ (Cons root selected))
     (run! (new Suite (root root) (fs fs) (processes processes) (out out)) selected))
    (_ (panic "usage: tests/run.scm ROOT [NAME ...]")))
  (Ok (unit)))
