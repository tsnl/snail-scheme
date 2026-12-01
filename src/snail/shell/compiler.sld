;; The compiler's passes in order, from a program's source path to
;; WebAssembly text. Every invocation reads, checks and emits the whole
;; program afresh. The typed driver serves
;; both compiler entries: Chez runs
;; the source as stage 0, and Node runs the compiler compiled to Wasm.
(define-library (snail shell compiler)
  (export
   Whole-Program
   source->wat
   checked->wat
   Checked
   source->checked
   Linked-File
   compile-arguments)
  (import
   (snail core base)
   (snail core io)
   (snail shell compiler read)
   (snail shell compiler core)
   (snail shell compiler expand)
   (snail shell compiler check)
   (snail shell compiler prepare)
   (snail shell compiler wasm))
  (begin

    ;; A program read, expanded and checked, before anything is emitted: what
    ;; a build emits, and what an editor asks of the program's names (snail
    ;; shell lsp).
    (record Checked
      ((expanded Expanded-Program)
       (typed Typed)))

    ;; `generate` runs the producer program of a `generate-library`, given
    ;; the libraries loading when it was reached, and returns the bytes of
    ;; the syntax it writes. `known` are linked files whose digests an
    ;; earlier build took, trusted while each keeps its size and
    ;; modification time.

    (define (source->checked (fs Fs) (directories (List String))
                             (source String)
                             (generate Generate)
                             (target (Option (List String)))
                             (known (List Linked-File)))
      (→ Checked) (! IO Suspend Compiler-Stop)
      (let ((expanded (expand-program fs directories generate target known source)))
        (new Checked (expanded expanded) (typed (check-program (● expanded program))))))

    ;; The whole program as one module: its text, the libraries it holds,
    ;; in program order, and the files it links. A build links it with the
    ;; runtime into a module of its own.
    (record Whole-Program
      ((text String)
       (libraries (List String))
       (links (List Linked-File))))

    (define (source->wat (fs Fs) (directories (List String))
                         (source String)
                         (generate Generate)
                         (target (Option (List String)))
                         (known (List Linked-File)))
      (→ Whole-Program) (! IO Suspend Compiler-Stop)
      (checked->wat (source->checked fs directories source generate target known)))

    (define (checked->wat (checked Checked)) (→ Whole-Program) (! Suspend Compiler-Stop)
      (let ((expanded (● checked expanded)))
        (new Whole-Program
          (text (wat->string (emit-module (prepare-program (● checked typed)))))
          (libraries (map (lambda (library) (● library first)) (● (● expanded program) libraries)))
          (links (program-links expanded)))))

    ;; ---- One compile ----

    ;; `TARGET SOURCE OUTPUT DIRECTORY ...`, the one compile, shared by stage
    ;; 0's Chez entry and the command line's `compile` action
    ;; (bootstrap/cli.scm): the interface the command line is bootstrapped
    ;; through. It writes the whole program at SOURCE as WebAssembly text to
    ;; OUTPUT. TARGET names the target library, (snail target TARGET), which
    ;; provides the capabilities the program's main asks for, and the
    ;; directories are where its libraries are found. A program that reaches
    ;; a generated library needs a build, which runs producers ((snail shell
    ;; project build)). A compile that fails prints its diagnostic and exits
    ;; with status 1.

    (define (compile-arguments (fs Fs) (arguments (List String))) (→ Unit) (! IO Suspend)
      (match arguments
        ((Cons target (Cons source (Cons output directories)))
         (match (compiling (lambda ()
                             (source->wat fs directories
                                          source
                                          (lambda (loading forms) (needs-a-build))
                                          (Some (list "snail" "target" target))
                                          (Nil))))
           ((Ok program)
            (expect-file (write-text-file fs output (● program text) (Create-Or-Replace)) output))
           ((Err (Requested _)) (needs-a-build))
           ((Err (Failed diagnostics)) (panic (diagnostics->string diagnostics)))))
        (_ (panic "usage: compile TARGET SOURCE OUTPUT [DIRECTORY ...]"))))

    (define (needs-a-build) (→ A) (∀ (A))
      (panic "the program reaches a generated library: build it with snail-scheme build"))

    ))
