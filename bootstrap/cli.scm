;; The `snail-scheme` command line, stage 0's one product (scripts/bootstrap),
;; which ./snail-scheme runs on Node, after the repository's root and the
;; runtime modules programs are linked with, plain and the toolchain's:
;;
;;   build --target TARGET [--release] FILE
;;     builds the script FILE for TARGET, node or browser, into
;;     build/PATH of its workspace, PATH being FILE's there without its
;;     extension, publishes it, and prints where its output is;
;;   run --target TARGET [--release] FILE [ARGUMENT ...]
;;     builds the script as `build` does, then becomes it on Node, with
;;     the arguments, in the caller's directory;
;;   wat --target TARGET FILE
;;     prints the WebAssembly text of the script's whole program;
;;   lsp
;;     serves the Language Server Protocol on standard input and output,
;;     (snail shell lsp), for the workspace the editor opens, as
;;     ./snail-scheme lsp does;
;;   format [--width COLUMNS] [--check|--write FILE ...]
;;     formats standard input to standard output, or reports or rewrites
;;     each file (snail shell format) would change, as ./snail-scheme
;;     format does; a check also reports each function that writes what
;;     it is handed under a name without a `!`;
;;   compile TARGET SOURCE OUTPUT [DIRECTORY ...]
;;     makes one compile, (snail shell compiler)'s: the interface stage
;;     0 bootstraps this program through.
;;
;; A failure prints its message and exits with status 1; the outputs of
;; earlier builds stay published.
(import
 (snail core base)
 (snail core io)
 (snail shell project build)
 (snail shell lsp)
 (only (snail shell format) format-source format-width unmarked-writers)
 (only (snail shell compiler) compile-arguments source->wat)
 (only (snail shell compiler read)
       compiling
       Failed
       Requested
       diagnostics->string
       diagnostic->string
       Loc)
 (snail shell process))

(legacy-mutation)

;; ---- Requests ----

;; What a build or run names: a script, with --target.

(define (usage) (→ String)
  "usage: snail-scheme build|run --target node|browser [--release] FILE [ARGUMENT ...]")

(define (request (fs Fs)
                 (environment Host-Environment)
                 (tools Tools)
                 (action String)
                 (arguments (List String)))
  (→ Script-Job) (! IO)
  (let ((run? (cond ((= action "build") #f)
                    ((= action "run") #t)
                    (else (panic (usage))))))
    (match (build-flags arguments (None) (Debug))
      ((Pair (Some flags) rest) (script-request fs environment tools run? flags rest))
      ((Pair (None) _) (panic (usage))))))

(define (tools-of (environment Host-Environment)
                  (root String)
                  (runtime String)
                  (toolchain String))
  (→ Tools) (! IO)
  (new Tools
    (root root)
    (runtime runtime)
    (toolchain toolchain)
    (node (match (environment-variable environment "NODE")
            ((Some node) node)
            ((None) "node")))
    (building (Nil))))

;; ---- Scripts ----

;; The flags every building command takes, parsed here alone.
(record Build-Flags
  ((platform Platform)
   (mode Mode)))

;; A script to build, and to run when `run?`, with its arguments.
(record Script-Job
  ((tools Tools)
   (run? Bool)
   (flags Build-Flags)
   (script Script)
   (arguments (List String))))

;; The leading build flags, and what follows them; no flags when no
;; --target is among them.

(define (build-flags (arguments (List String)) (platform (Option Platform)) (mode Mode))
  (→ (Pair (Option Build-Flags) (List String)))
  (match arguments
    ((Cons "--target" (Cons name rest)) (build-flags rest (Some (platform-named name)) mode))
    ((Cons "--release" rest) (build-flags rest platform (Release)))
    (_ (Pair (match platform
               ((Some platform) (Some (new Build-Flags (platform platform) (mode mode))))
               ((None) (None))) arguments))))

(define (platform-named (name String)) (→ Platform)
  (cond ((= name "node") (Node))
        ((= name "browser") (Browser))
        (else (panic (string-append "unknown target " name ": expected node or browser")))))

(define (script-request (fs Fs)
                        (environment Host-Environment)
                        (tools Tools)
                        (run? Bool)
                        (flags Build-Flags)
                        (arguments (List String)))
  (→ Script-Job) (! IO)
  (match arguments
    ((Cons file rest)
     (new Script-Job
       (tools tools)
       (run? run?)
       (flags flags)
       (script (script-at fs environment file))
       (arguments rest)))
    ((Nil) (panic (usage)))))

(define (build-job (processes Host-Processes) (fs Fs) (clock Host-Clock) (job Script-Job))
  (→ String) (! IO Suspend)
  (build-script processes
                fs
                clock
                (● job tools)
                (● job script)
                (● (● job flags) platform)
                (● (● job flags) mode)))

;; The script built, then this process, replaced by its program on Node:
;; the package's own entry, as `node main.mjs` runs it, with the GPU host
;; its package holds. A page has nothing to run here, so it is refused
;; before it is built.

(define (run-script (processes Host-Processes) (fs Fs) (clock Host-Clock) (job Script-Job))
  (→ Unit)
  (! IO Suspend)
  (let ((tools (● job tools)))
    (match (● (● job flags) platform)
      ((Node) (become processes (● tools node)
                      (Cons "--no-warnings"
                            (Cons (string-append (build-job processes fs clock job) "/main.mjs")
                                  (● job arguments)))))
      ((Browser) (panic "a page is not run here: build it, then serve its output")))))

(define (become (processes Host-Processes) (program String) (arguments (List String)))
  (→ Unit)
  (! IO)
  (let ((error
         (exec-command processes
                       (new Command (program program) (arguments arguments) (directory ".")))))
    (panic (string-append "cannot run " program ": " (● error code)))))

;; The script's whole program as WebAssembly text. A generated library
;; needs a build to run its producer, so here it fails.

(define (print-wat
         (fs Fs)
         (environment Host-Environment)
         (out Standard-Output)
         (tools Tools)
         (arguments (List String)))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (match (build-flags arguments (None) (Debug))
    ((Pair (Some flags) (Cons file (Nil)))
     (print-script-wat fs environment out tools flags file))
    (_ (panic "usage: snail-scheme wat --target node|browser FILE"))))

(define (print-script-wat
         (fs Fs)
         (environment Host-Environment)
         (out Standard-Output)
         (tools Tools)
         (flags Build-Flags)
         (file String))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((script (script-at fs environment file)))
    (match (compiling (lambda ()
                        (source->wat fs
                                     (workspace-directories fs (● script workspace) (● tools root))
                                     (● script file)
                                     (lambda (loading forms)
                                       (panic "wat does not run producers: build the script"))
                                     (Some (platform-library (● flags platform)))
                                     (Nil))))
      ((Ok program) (write-string out (● program text)))
      ((Err (Failed diagnostics)) (panic (diagnostics->string diagnostics)))
      ((Err (Requested _)) (panic "wat does not run producers: build the script")))))

;; ---- Formatting ----

;; What `format` reads and where it answers: standard input to standard
;; output, or files, each reported or rewritten if formatting changes it.
(enum Format-Input
  (Formats-Standard-Input)
  (Check-Files ((paths (List String))))
  (Write-Files ((paths (List String)))))

(record Format-Request
  ((width I64)
   (input Format-Input)))

(define (format-request (arguments (List String))) (→ Format-Request)
  (match arguments
    ((Cons "--width" (Cons columns rest))
     (match (string->i64 columns)
       ((Some width)
        (if (> width 0) (new Format-Request (width width) (input (format-input rest))) (bad-width)))
       ((None) (bad-width))))
    (_ (new Format-Request (width format-width) (input (format-input arguments))))))

(define (bad-width) (→ Format-Request)
  (panic "snail-scheme format: --width takes a positive number of columns"))

(define (format-input (arguments (List String))) (→ Format-Input)
  (match arguments
    ((Nil) (Formats-Standard-Input))
    ((Cons "--check" (Cons path rest)) (Check-Files (Cons path rest)))
    ((Cons "--write" (Cons path rest)) (Write-Files (Cons path rest)))
    (_ (panic "usage: snail-scheme format [--width COLUMNS] [--write|--check FILE ...]"))))

;; Bytes, not lines, so the end of input invents no final newline.

(define (read-input (in Standard-Input)) (→ (Result String Io-Error)) (! IO Suspend)
  (result-let* ((bytes (read-all in)))
    (match (utf8->string bytes)
      ((Ok text) (Ok text))
      ((Err _) (Err (new Io-Error (code "EILSEQ") (message "standard input is not UTF-8")))))))

;; Every changed path, in order. Checking leaves files alone; writing
;; leaves formatted files alone, timestamps and all.

(define (format-files (fs Fs) (width I64) (write? Bool) (paths (List String)))
  (→ (List String)) (! IO)
  (let loop ((paths paths) (changed (Nil)))
    (match paths
      ((Nil) (reverse changed))
      ((Cons path rest)
       (let* ((before (expect-file (read-text-file fs path any-length) path))
              (after (format-source before width)))
         (if (= before after)
             (loop rest changed)
             (begin
               (when write? (expect-file (write-text-file fs path after (Create-Or-Replace)) path))
               (loop rest (Cons path changed)))))))))

;; Every file that needs formatting is reported, not just the first, with
;; every function that writes what it is handed under a name without a
;; `!`, and then the command fails as any does, with status 1.

(define (check-files (fs Fs) (width I64) (paths (List String))) (→ Unit) (! IO Suspend)
  (match (append (map (lambda (path) (string-append path ": needs formatting"))
                      (format-files fs width #f paths))
                 (concatenate (map (lambda (path) (unmarked-in fs path)) paths)))
    ((Nil) (unit))
    (found (panic (string-join found "\n")))))

(define (unmarked-in (fs Fs) (path String)) (→ (List String)) (! IO Suspend)
  (map diagnostic->string
       (unmarked-writers (expect-file (read-text-file fs path any-length) path) path)))

(define (format-command (fs Fs)
                        (in Standard-Input)
                        (out Standard-Output)
                        (request Format-Request))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (match (● request input)
    ((Formats-Standard-Input)
     (result-let* ((text (read-input in)))
       (write-string out (format-source text (● request width)))))
    ((Check-Files paths) (check-files fs (● request width) paths) (Ok (unit)))
    ((Write-Files paths) (ignore (format-files fs (● request width) #t paths)) (Ok (unit)))))

;; ---- The invocation ----

;; A script's build, or its run.

(define (invoke
         (processes Host-Processes)
         (fs Fs)
         (clock Host-Clock)
         (out Standard-Output)
         (job Script-Job))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (if (● job run?)
      (begin
        (run-script processes fs clock job)
        (Ok (unit)))
      (begin
        (build-job processes fs clock job)
        (write-line out
                    (string-append (● (● job script) workspace)
                                   "/build/"
                                   (script-name (● job script)))))))

(define (main
         (invoked Arguments)
         (environment Host-Environment)
         (processes Host-Processes)
         (fs Fs)
         (clock Host-Clock)
         (in Standard-Input)
         (out Standard-Output))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (match (command-line invoked)
    ((Cons _ (Cons _ (Cons _ (Cons _ (Cons "compile" arguments)))))
     (compile-arguments fs arguments)
     (Ok (unit)))
    ((Cons _ (Cons _ (Cons _ (Cons _ (Cons "format" arguments)))))
     (format-command fs in out (format-request arguments)))
    ((Cons _ (Cons root (Cons runtime (Cons toolchain (Cons action arguments)))))
     (let ((tools (tools-of environment root runtime toolchain)))
       (cond ((and (= action "lsp") (null? arguments))
              (serve-language processes fs clock in out tools))
             ((= action "wat") (print-wat fs environment out tools arguments))
             (else
              (invoke processes fs clock out (request fs environment tools action arguments))))))
    (_ (panic (usage)))))
