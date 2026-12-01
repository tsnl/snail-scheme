;; What a compile reads. Library files: where a library's source is, and
;; what its file declares before any of it is expanded. A file holds one
;; `define-library`, read into its sections, or one `generate-library`,
;; read into the producer program whose output is the library. And the
;; requests a compile makes for what it was not supplied, a producer's
;; output, with the printed producers they name. A request is a compile
;; stopped with `Requested` (snail shell compiler read), which the build
;; that runs the compile takes.
(define-library (snail shell compiler inputs)
  (export
   library-name
   library-path
   Library-File
   Defined-Library
   Generated-Library
   file-library
   output-library-file
   section-items
   generated-syntax
   generating-stack
   read-source-file)
  (import
   (snail core base)
   (snail core io)
   (snail shell compiler read)
   (only (snail shell compiler core) fnv-1a))
  (begin

    ;; ---- Names and paths ----

    ;; `(snail core base)` is the list ("snail" "core" "base"); its globals are prefixed
    ;; `snail.core.base` and its source is `snail/core/base.sld` in a search directory.

    (define (library-name (syntax Syntax)) (→ (List String)) (! Compiler-Stop)
      (match syntax
        ((Form parts _)
         (map (lambda (part)
                (match part
                  ((Ident name _ _) name)
                  ((Atom (D-Int number) _) (i64->string number))
                  (_ (compile-error (syntax-loc part) "expected a library name part"))))
              parts))
        (_ (compile-error (syntax-loc syntax) "expected a library name"))))

    (define (check-library-name (declared Syntax) (name (List String)) (loc Loc))
      (→ Unit) (! Compiler-Stop)
      (when (= (string-join name ".") "prim")
        (compile-error loc "the prim library name is reserved for compiler primitives"))
      (unless (= (string-join (library-name declared) ".") (string-join name "."))
        (compile-error loc "library name does not match its path")))

    ;; Where a library's source is: the first search directory holding it.

    (define (find-library (fs Fs) (directories (List String)) (name (List String)))
      (→ (Option String)) (! IO)
      (let ((relative (string-append (string-join name "/") ".sld")))
        (find (lambda (path) (file-exists? fs path))
              (map (lambda (directory) (string-append directory "/" relative)) directories))))

    (define (library-path (fs Fs) (directories (List String)) (name (List String)) (loc Loc))
      (→ String) (! IO Suspend Compiler-Stop)
      (match (find-library fs directories name)
        ((Some path) path)
        ((None)
         (compile-error loc (string-append "library not found: (" (string-join name " ") ")")))))

    ;; What a library's file declares, read but not expanded: a defined
    ;; library's sections, through its `cond-expand`s, or a generated
    ;; library's producer program, with the location of the recipe's
    ;; expression, where the producer's output is placed.
    (enum Library-File
      (Defined-Library
        ((sections (List (Pair String (List Syntax))))))
      (Generated-Library
       ((forms (List Syntax))
        (loc Loc))))

    ;; A library file holds one `define-library`, or one `generate-library`
    ;; whose program writes the library's `define-library` form as syntax.

    (define (file-library (name (List String)) (forms (List Syntax)) (path String))
      (→ Library-File) (! Compiler-Stop)
      (match forms
        ((Cons (Form (Cons (Ident "define-library" _ _) (Cons declared declarations)) loc) (Nil))
         (check-library-name declared name loc)
         (Defined-Library (concatenate (map library-sections declarations))))
        ((Cons (Form (Cons (Ident "generate-library" _ _)
                           (Cons declared
                                 (Cons (Form (Cons (Ident "import" _ _) imports) _) body)))
                     loc)
               (Nil))
         (check-library-name declared name loc)
         (generated-file path imports body loc))
        (_ (compile-error (new Loc (file path) (line 1) (column 1))
                          "expected exactly one define-library or generate-library form"))))

    ;; A compatibility declaration belongs to the producer program alone.
    ;; A library supplied by that producer follows the importing program.
    (define (generated-file (path String) (imports (List Syntax)) (body (List Syntax)) (loc Loc))
      (→ Library-File) (! Compiler-Stop)
      (match body
        ((Cons expression (Nil))
         (Generated-Library (producer path imports (Nil) expression loc) (syntax-loc expression)))
        ((Cons (Form (Cons (Ident "legacy-mutation" _ _) (Nil)) at) (Cons expression (Nil)))
         (let ((mode (Form (list (Ident "legacy-mutation" (None) at)) at)))
           (Generated-Library (producer path imports (list mode) expression loc)
                              (syntax-loc expression))))
        (_ (compile-error loc "expected a generator expression after its imports"))))

    ;; The library a producer's output declares, as if it were written at
    ;; `loc` in the recipe's file.

    (define (output-library-file (name (List String)) (bytes Bytes) (loc Loc))
      (→ Library-File) (! Compiler-Stop)
      (file-library name (list (decode-syntax bytes loc)) (● loc file)))

    ;; ---- Producers ----

    ;; The producer imports what the recipe imports, names the recipe's
    ;; file, and writes the syntax its expression returns, a
    ;; `(snail shell syntax)` Syntax, which it computes in a task. A recipe
    ;; that needs capabilities is a `lambda` over them, and the producer's
    ;; main asks its target for each, besides the file system it writes
    ;; its library through and the arguments that name the file:
    ;;
    ;;   (define (main (producer-fs Fs) (producer-arguments Arguments) parameter ...)
    ;;     (→ Unit)
    ;;     (write-generated-library producer-fs producer-arguments (lambda () body ...)))

    (define (producer (recipe String) (imports (List Syntax)) (declarations (List Syntax))
                      (expression Syntax) (loc Loc))
      (→ (List Syntax))
      (let* ((ident (lambda (name) (Ident name (None) loc)))
             (form (lambda (items) (Form items loc)))
             (only (lambda (library names)
                     (form
                      (Cons (ident "only") (Cons (form (map ident library)) (map ident names))))))
             (recipe-parts (recipe-lambda expression)))
        (concatenate (list (list (form (Cons (ident "import")
                                             (append imports
                                                     (list (only (list "snail" "core" "base")
                                                                 (list "IO"
                                                                       "Suspend"
                                                                       "legacy-mutation"))
                                                           (only (list "snail" "shell" "syntax")
                                                                 (list "write-generated-library"))
                                                           (only (list "snail" "core" "io")
                                                                 (list "Fs" "Arguments"))))))
                                 (form (list (ident "recipe") (Atom (D-String recipe) loc))))
                           declarations
                           (list (form (list (ident "define")
                                             (form (Cons (ident "main")
                                                         (Cons (form (list (ident "producer-fs")
                                                                           (ident "Fs")))
                                                               (Cons
                                                                (form
                                                                 (list (ident "producer-arguments")
                                                                       (ident "Arguments")))
                                                                (● recipe-parts first)))))
                                             (form (list (ident "→") (ident "Unit")))
                                             (form
                                              (list (ident "!") (ident "IO") (ident "Suspend")))
                                             (form (list (ident "write-generated-library")
                                                         (ident "producer-fs")
                                                         (ident "producer-arguments")
                                                         (form (Cons (ident "lambda")
                                                                     (Cons (form (Nil))
                                                                           (● recipe-parts
                                                                              second)))))))))))))

    ;; A recipe's capability parameters and its body: those of a `lambda`,
    ;; or no parameters and the expression itself.

    (define (recipe-lambda (expression Syntax)) (→ (Pair (List Syntax) (List Syntax)))
      (match expression
        ((Form (Cons (Ident "lambda" _ _) (Cons (Form params _) body)) _)
         (Pair params body))
        (_ (Pair (Nil) (list expression)))))

    ;; ---- Sections ----

    ;; Each declaration is a section of imports, exports or definitions, or a
    ;; `cond-expand` choosing more declarations.

    (define (library-sections (declaration Syntax))
      (→ (List (Pair String (List Syntax)))) (! Compiler-Stop)
      (match declaration
        ((Form (Cons (Ident "cond-expand" _ _) clauses) _) (cond-expand-sections clauses))
        ((Form (Cons (Ident kind _ _) items) loc)
         (if (member? kind (list "import" "export" "begin"))
             (list (Pair kind items))
             (compile-error loc "expected import, export, begin or cond-expand")))
        (_
         (compile-error (syntax-loc declaration) "expected import, export, begin or cond-expand"))))

    ;; The declarations of the first clause whose requirement holds. `snail-scheme`'s
    ;; only feature is `snail-scheme`.

    (define (cond-expand-sections (clauses (List Syntax)))
      (→ (List (Pair String (List Syntax)))) (! Compiler-Stop)
      (match clauses
        ((Nil) (Nil))
        ((Cons (Form (Cons requirement declarations) _) rest)
         (if (feature? requirement)
             (concatenate (map library-sections declarations))
             (cond-expand-sections rest)))
        ((Cons clause _)
         (compile-error (syntax-loc clause) "expected (requirement declaration ...)"))))

    (define (feature? (requirement Syntax)) (→ Bool)
      (match requirement
        ((Ident name _ _) (or (= name "snail-scheme") (= name "else")))
        ((Form (Cons (Ident "and" _ _) items) _) (every? feature? items))
        ((Form (Cons (Ident "or" _ _) items) _) (any? feature? items))
        ((Form (Cons (Ident "not" _ _) (Cons item (Nil))) _) (not (feature? item)))
        (_ #f)))

    (define (section-items (sections (List (Pair String (List Syntax)))) (kind String))
      (→ (List Syntax))
      (concatenate
       (map (lambda (record) (● record second))
            (filter (lambda (section) (= (● section first) kind)) sections))))

    ;; ---- Producer keys ----

    ;; A producer as a build tells it apart: the library directories its
    ;; imports resolve in, then its program, since two builds with different
    ;; directories may resolve the same recipe's imports to different
    ;; libraries. Its key, a hash of that text, names its files in scratch.

    (define (producer-text (directories (List String)) (forms (List Syntax))) (→ String)
      (string-append (string-join (map quoted directories) " ") "\n" (program-text forms)))

    (define (producer-key (text String)) (→ String)
      (i64->string (fnv-1a text)))

    (define (program-text (forms (List Syntax))) (→ String)
      (string-join (map syntax->string forms) "\n"))

    ;; ---- Requests ----

    ;; A pass that needs an input it was not supplied, such as the expander
    ;; at a generated library, asks for it by stopping the compile. Nothing
    ;; after the call runs: the entry point's boundary takes the request
    ;; and hands it to its caller.

    (define (request-input (request Compiler-Request)) (→ A) (! Compiler-Stop) (∀ (A))
      (stop (Requested request)))

    (define (quoted (text String)) (→ String)
      (datum->string (D-String text)))

    ;; ---- Producer programs ----

    ;; A producer whose output the compile's scratch `directory` does not
    ;; hold, printed there and requested, or its output once the host has
    ;; written it there. The producer is compiled as a program of its own
    ;; while the library it generates is loading, so its printed source
    ;; begins with the libraries loading then, innermost first:
    ;; `(generating "sample.knot" ...)`. Its expansion starts with them
    ;; loading, which makes a producer that imports, along any chain, the
    ;; library it generates an import cycle. The key leaves that line out,
    ;; since what the producer writes does not depend on the chain that
    ;; reached it.

    (define (generated-syntax (fs Fs) (directory String)
                              (directories (List String))
                              (loading (List String))
                              (forms (List Syntax)))
      (→ Bytes) (! IO Suspend Compiler-Stop)
      (let* ((key (producer-key (producer-text directories forms)))
             (output (string-append directory "/" key ".syntax")))
        (if (file-exists? fs output)
            (expect-file (read-binary-file fs output any-length) output)
            (begin (print-producer fs (string-append directory "/" key ".scm") loading forms)
                   (request-input (Generate-Input key))))))

    ;; Prints the producer `forms` as the program at `path`, beginning with
    ;; the libraries `loading` when it was reached.

    (define (print-producer (fs Fs) (path String) (loading (List String)) (forms (List Syntax)))
      (→ Unit) (! IO)
      (expect-file (write-text-file fs
                                    path
                                    (string-append (generating-line loading)
                                                   "\n"
                                                   (program-text forms))
                                    (Create-Or-Replace))
                   path))

    (define (generating-line (loading (List String))) (→ String)
      (string-append "(generating"
                     (string-concatenate
                      (map (lambda (key) (string-append " " (quoted key))) loading))
                     ")"))

    ;; ---- Source files ----

    ;; The forms of the source file at `path`. One that is not there, as a
    ;; build's entry an editor has just deleted, fails the compile with a
    ;; diagnostic about the file as a whole, so a resident caller reports
    ;; it and builds again once the file is back.

    (define (read-source-file (fs Fs) (path String)) (→ (List Syntax)) (! IO Suspend Compiler-Stop)
      (if (file-exists? fs path)
          (read-text (expect-file (read-text-file fs path any-length) path) path)
          (compile-error (new Loc (file path) (line 0) (column 0)) "no such file or directory")))

    ;; The libraries a program's first form says were loading when it was
    ;; printed, and the forms after it. A program that does not begin with
    ;; `generating` starts with nothing loading.

    (define (generating-stack (forms (List Syntax)))
      (→ (Pair (List String) (List Syntax))) (! Compiler-Stop)
      (match forms
        ((Cons (Form (Cons (Ident "generating" _ _) keys) _) rest)
         (Pair (map loading-key keys) rest))
        (_ (Pair (Nil) forms))))

    (define (loading-key (key Syntax)) (→ String) (! Compiler-Stop)
      (match key
        ((Atom (D-String text) _) text)
        (_ (compile-error (syntax-loc key) "expected a library key string"))))

    )

  ;; ---- Tests ----

  (cond-expand
   (snail-tests
    (export test-inputs)
    (import
     (only (chezscheme) list)
     (snail stage0 testing))
    (begin
      (define test-inputs
        (lambda ()
          (test-generating-stack)
          (test-producer-key)
          (test-missing-source)))

      ;; The printed stack reads back as the same keys, ahead of the
      ;; producer's own forms; a program without one has nothing loading.
      (define test-generating-stack
        (lambda () (let ((printed (generating-stack
                                   (read-text
                                    (string-append (generating-line (list "sample.knot" "odd\"key"))
                                                   "\n(unit)")
                                    "producer.scm")))
                         (plain (generating-stack (read-text "(unit)" "program.scm"))))
                     (expect (● printed first) (list "sample.knot" "odd\"key"))
                     (expect (length (● printed second)) 1)
                     (expect (● plain first) (list))
                     (expect (length (● plain second)) 1))))

      ;; A source that is not there is a diagnostic naming the file.
      (define test-missing-source
        (lambda ()
          (expect
           (compile-failure
            (lambda () (read-source-file (host-fs (unsafe-host)) "build/tests/missing/main.scm")))
           "build/tests/missing/main.scm: no such file or directory")))

      ;; A printed producer reads back as the text its key hashes, and the
      ;; same program under other directories is another producer.
      (define test-producer-key
        (lambda () (let* ((forms
                           (read-text
                            "(import (snail core base) (srfi 1)) (write \"a\\\"b\\nc\" #u8(1 2) 1.50 #\\x)"
                            "producer.scm"))
                          (printed
                           (string-append (generating-line (list "sample.knot"))
                                          "\n"
                                          (program-text forms)))
                          (text (producer-text (list "/project/src" "/root/src") forms)))
                     (expect (producer-text (list "/project/src" "/root/src")
                                            (● (generating-stack (read-text printed "printed.scm"))
                                               second))
                             text)
                     (expect (= (producer-key text)
                                (producer-key (producer-text (list "/root/src") forms)))
                             #f))))))
   (else)))
