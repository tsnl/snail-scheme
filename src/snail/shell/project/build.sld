;; A script's build: its program compiled, linked and packaged into a
;; generation of its own, then published by replacing the script's link
;; in its workspace's build/ at once. A compile that reaches a generated
;; library runs its producer first, and then compiles again. A check, for
;; the language server, compiles as a build does and writes nothing.
;;
;; Every build, debug or release, compiles the whole program afresh into
;; one module, linked with its runtime in-process (snail shell assembler).
;; The compiler carries no checked code or emitted modules between builds.
;;
;; The compiler, assembler and linker run in this program. Node runs
;; producers through `run-command` (snail shell process). A build that fails
;; removes every generation it made, and only those, so the outputs of
;; earlier builds stay published.
;;
;; Two smaller subjects sit beside the build: the workspaces whose src/ a
;; script's libraries are found in, and a browser build's web-app manifest
;; with the page's links to it.
(define-library (snail shell project build)
  (export
   workspace-above
   workspace-directories
   directory-of
   split-path
   web-app-manifest
   with-web-app
   Page-Metadata
   Web-Manifest
   Module-Map
   insert-metadata
   Tools
   Mode
   Debug
   Release
   Build-Stop
   Failure
   Compile-Failure
   Build-Failure
   failure->string
   program-name
   Platform
   Node
   Browser
   platform-library
   Script
   script-at
   script-file
   find-script
   script-name
   build-script
   check-script
   check-library
   producer-tools)
  (import
   (snail core base)
   (snail core io)
   (only (snail shell compiler read)
         Compiler-Stop
         Loc
         Syntax
         Form
         Ident
         Atom
         D-String
         compile-error
         read-text
         compiling
         Failed
         Requested
         Generate-Input
         Diagnostics
         diagnostics->string)
   (snail shell json)
   (snail core table)
   (snail shell compiler)
   (only (snail shell compiler expand) digested-file)
   (only (snail shell blob-store) store-file! blob-parts)
   (only (snail shell compiler digest) blob-part-size blob-parts-prefix)
   (snail shell compiler inputs)
   (only (snail shell compiler check) Typed)
   (snail shell process)
   (snail shell assembler))
  (begin

    ;; ---- Workspaces ----

    ;; Each workspace adds its src/ to one local chain. Once the directories
    ;; agree on every shared path, the compiler can use its ordinary lookup.

    ;; ---- Discovery ----

    (define (manifest (root String)) (→ String)
      (string-append root "/snail-scheme-workspace.datum"))

    (define (declared? (fs Fs) (root String)) (→ Bool) (! IO)
      (match (file-status fs (manifest root))
        ((Err (Not-Found)) #f)
        (_ #t)))

    ;; Prefer the nearest declaration. Remember the first src/ on the way
    ;; up for a standalone checkout written before workspaces had a file.
    (define (workspace-above (fs Fs) (directory String)) (→ (Option String)) (! IO)
      (let loop ((root directory) (standalone (None)))
        (if (declared? fs root)
            (Some root)
            (let ((nearest (match standalone
                             ((Some _) standalone)
                             ((None) (if (file-exists? fs (string-append root "/src"))
                                         (Some root) (None))))))
              (if (= root "") nearest (loop (directory-of root) nearest))))))

    (define (directory-of (path String)) (→ String)
      (match (string-index-right path #\/)
        ((Some index) (substring path 0 index))
        ((None) "")))

    (define (split-path (path String)) (→ (List String))
      (match (string-index path #\/)
        ((Some index)
         (Cons (substring path 0 index)
               (split-path (substring path (+ index 1) (string-length path)))))
        ((None) (list path))))

    ;; ---- The base chain ----

    (define (file-loc (path String)) (→ Loc)
      (new Loc (file path) (line 0) (column 0)))

    (define (workspace-directories (fs Fs) (root String) (standard String))
      (→ (List String))
      (! IO Suspend Compiler-Stop)
      (if (declared? fs root)
          (let ((physical (physical-directory fs "" root (Nil) (file-loc (manifest root)))))
            (source-directories fs (base-chain fs physical (Nil))))
          (let ((own (string-append root "/src")))
            (if (= root standard) (list own) (list own (string-append standard "/src"))))))

    (define (base-chain (fs Fs) (root String) (parents (List String)))
      (→ (List String))
      (! IO Suspend Compiler-Stop)
      (let ((chain (Cons root parents)) (path (manifest root)))
        (when (member? root parents)
          (compile-error (file-loc path)
                         (string-append "workspace base cycle: "
                                        (string-join (reverse chain) " → "))))
        (match (read-base fs root path)
          ((Some base) (base-chain fs base chain))
          ((None) (reverse chain)))))

    (define (read-base (fs Fs) (root String) (path String))
      (→ (Option String))
      (! IO Suspend Compiler-Stop)
      (match (read-text-file fs path 1048576)
        ((Err (Not-Found))
         (match (source-directory fs root)
           ((Some _) (None))
           ((None) (compile-error (file-loc path) "base workspace needs a manifest or src/"))))
        ((Err error) (compile-error (file-loc path) (file-error-message error)))
        ((Ok text)
         (match (read-text text path)
           ((Cons (Form (Cons (Ident "workspace" _ _) clauses) loc) (Nil))
            (workspace-base fs root clauses loc))
           (_ (compile-error (file-loc path) "expected one (workspace ...) declaration"))))))

    (define (workspace-base (fs Fs) (root String) (clauses (List Syntax)) (loc Loc))
      (→ (Option String)) (! IO Suspend Compiler-Stop)
      (match clauses
        ((Nil) (None))
        ((Cons (Form (Cons (Ident "extends" _ _) (Cons (Atom (D-String path) at) (Nil))) _) (Nil))
         (when (or (= path "") (member? #\null (string->list path)))
           (compile-error at "extends needs a nonempty local path without NUL"))
         (Some (physical-directory fs root path (Nil) at)))
        (_ (compile-error loc "expected (workspace) or (workspace (extends \"path\"))"))))

    ;; Resolve links before .. so aliases of the same checkout have one
    ;; identity. `links` holds only the targets currently being followed.
    ;; The empty prefix denotes /, as it does in directory-of.
    (define (physical-directory (fs Fs)
                                (parent String)
                                (path String)
                                (links (List String))
                                (loc Loc))
      (→ String) (! IO Suspend Compiler-Stop)
      (fold-left (lambda (directory name)
                   (cond ((or (= name "") (= name ".")) directory)
                         ((= name "..") (directory-of directory))
                         (else (physical-child fs directory name links loc))))
                 (if (string-prefix? "/" path) "" parent)
                 (split-path path)))

    (define (physical-child (fs Fs)
                            (directory String)
                            (name String)
                            (links (List String))
                            (loc Loc))
      (→ String) (! IO Suspend Compiler-Stop)
      (let ((path (string-append directory "/" name)))
        (match (file-status fs path)
          ((Err error) (compile-error loc (string-append path ": " (file-error-message error))))
          ((Ok status)
           (match (● status kind)
             ((Directory) path)
             ((Symbolic-Link)
              (when (member? path links)
                (compile-error loc (string-append "symbolic link cycle at " path)))
              (match (read-symbolic-link fs path)
                ((Ok target) (physical-directory fs directory target (Cons path links) loc))
                ((Err error)
                 (compile-error loc (string-append path ": " (file-error-message error))))))
             (_ (compile-error loc (string-append "expected a workspace directory at " path))))))))

    ;; ---- The shared src/ tree ----

    (define (source-directory (fs Fs) (root String))
      (→ (Option String))
      (! IO Suspend Compiler-Stop)
      (let ((src (string-append root "/src")))
        (match (followed-status fs src)
          ((Err (Not-Found)) (None))
          ((Err error) (compile-error (file-loc src) (file-error-message error)))
          ((Ok status) (match (● status kind)
                         ((Directory) (Some src))
                         (_ (compile-error (file-loc src) "expected a source directory")))))))

    (define (source-directories (fs Fs) (roots (List String)))
      (→ (List String))
      (! IO Suspend Compiler-Stop)
      (reverse (fold-left (lambda (seen root)
                            (match (source-directory fs root)
                              ((None) seen)
                              ((Some src)
                               (for-each (lambda (other) (check-shared-directory fs other src))
                                         seen)
                               (Cons src seen))))
                          (Nil) roots)))

    ;; Descend only where both roots contribute. A link occupies one
    ;; entry, so following a link can never hide another workspace's files.
    (define (check-shared-directory (fs Fs) (left String) (right String))
      (→ Unit)
      (! IO Suspend Compiler-Stop)
      (match (list-directory fs left)
        ((Err error) (compile-error (file-loc left) (file-error-message error)))
        ((Ok names)
         (for-each (lambda (name) (check-entry fs (string-append left "/" name)
                                               (string-append right "/" name))) names))))

    (define (check-entry (fs Fs) (left String) (right String)) (→ Unit) (! IO Suspend Compiler-Stop)
      (match (file-status fs right)
        ((Err (Not-Found)) (unit))
        ((Err error) (compile-error (file-loc right) (file-error-message error)))
        ((Ok b)
         (match (file-status fs left)
           ((Err error) (compile-error (file-loc left) (file-error-message error)))
           ((Ok a)
            (match (Pair (● a kind) (● b kind))
              ((Pair (Directory) (Directory)) (check-shared-directory fs left right))
              (_ (compile-error (file-loc left)
                                (string-append "workspace source conflict: "
                                               left
                                               " and "
                                               right)))))))))

    ;; ---- Web apps ----

    ;; A browser build's installable web-app manifest and the page's links to
    ;; it: `web-app-manifest` is the default manifest, and `with-web-app`
    ;; inserts into a page the manifest's link and the name of the program's
    ;; module, keeping the rest of the page byte for byte. The default identity
    ;; is the resolved start_url; an explicit id would resolve against the
    ;; origin, not this directory. A project's own public/manifest.webmanifest
    ;; replaces this default whole.

    ;; ---- Manifest ----

    (define (web-app-manifest (name String)) (→ Json)
      (Json-Object
       (append (map (lambda (field)
                      (Pair (● field first) (Json-String (● field second))))
                    (list (Pair "name" name)
                          (Pair "short_name" name)
                          (Pair "start_url" "./")
                          (Pair "scope" "./")
                          (Pair "display" "standalone")
                          (Pair "background_color" "#24282f")
                          (Pair "theme_color" "#24282f")))
               (list (Pair "icons" (Json-Array (map icon (list 192 512))))))))

    (define (icon (size I64)) (→ Json)
      (Json-Object
       (list (Pair "src" (Json-String (string-append "./snail-icon-" (repr size) ".png")))
             (Pair "sizes" (Json-String (string-append (repr size) "x" (repr size))))
             (Pair "type" (Json-String "image/png")))))

    ;; ---- Page metadata ----

    ;; The only markup the packager adds: the web-app manifest's link and the
    ;; program module's name. Callers describe elements; this renderer owns
    ;; quoting and HTML encoding, so a path containing </script> cannot
    ;; terminate an element.
    (enum Page-Metadata
      (Web-Manifest ((url String)))
      (Module-Map ((url String))))

    (define (attribute-text (text String)) (→ String)
      (string-concatenate
       (map (lambda (char)
              (case char ((#\&) "&amp;") ((#\") "&quot;") ((#\<) "&lt;") ((#\return) "&#13;")
                    (else (make-string 1 char))))
            (string->list text))))

    (define (element-start (name String) (attributes (List (Pair String String)))) (→ String)
      (string-append "<" name
                     (string-concatenate
                      (map (lambda (attribute)
                             (string-append " " (● attribute first) "=\""
                                            (attribute-text (● attribute second)) "\""))
                           attributes))
                     ">"))

    (define (metadata-text (item Page-Metadata)) (→ String)
      (match item
        ((Web-Manifest url)
         (element-start "link" (list (Pair "id" "snail-web-app")
                                     (Pair "rel" "manifest")
                                     (Pair "href" url))))
        ((Module-Map url)
         (element-start "meta"
                        (list (Pair "name" "snail-modules")
                              (Pair "content" url))))))

    ;; Keep user HTML byte-for-byte around one parsed insertion boundary.
    ;; Existing head attributes stay on their element. Missing heads are
    ;; opened explicitly, and close where the original HTML closes them.
    ;; A doctype/preamble stays before the generated head.

    (define (insert-metadata (text String) (items (List Page-Metadata))) (→ String)
      (let* ((chars (string->utf32-array text))
             (head (head-boundary chars))
             (at (● head first))
             (added (string-concatenate (map metadata-text items))))
        (string-append (utf32-array->string (subarray chars 0 at))
                       (if (● head second) added (string-append "<head>" added))
                       (utf32-array->string (subarray chars at (array-length chars))))))

    ;; A page links its web-app manifest and names the program's module,
    ;; beside it, which the browser host loads the program from.

    (define (with-web-app (text String) (program String)) (→ String)
      (insert-metadata text (list (Web-Manifest "./manifest.webmanifest")
                                  (Module-Map (string-append "./" program)))))

    ;; ---- Document prefix ----

    ;; The page is scanned as its scalars, and an offset counts them. The
    ;; offset is after an existing <head>, or where one should be inserted.
    ;; The Bool proves which representation the offset describes.

    (define (head-boundary (text (Array Char))) (→ (Pair I64 Bool))
      (let* ((before (preamble-end text (doctype-end text)))
             (html (tag-after text before "html"))
             (at (preamble-end text (match html ((Some end) end) ((None) before)))))
        (match (tag-after text at "head")
          ((Some end) (Pair end #t))
          ((None) (Pair at #f)))))

    ;; Tag and doctype names are ASCII, so only ASCII letters are lowered.

    (define (ascii-downcase (char Char)) (→ Char)
      (if (and (>= char #\A) (<= char #\Z)) (integer->char (+ (char->integer char) 32)) char))

    ;; Whether `wanted` is at `at`, its ASCII letters in either case.

    (define (text-at? (text (Array Char)) (at I64) (wanted String)) (→ Bool)
      (let ((chars (string->utf32-array wanted)))
        (and (<= (+ at (array-length chars)) (array-length text))
             (every? (lambda (i) (= (ascii-downcase (array-ref text (+ at i))) (array-ref chars i)))
                     (iota (array-length chars))))))

    (define (tag-after (text (Array Char)) (at I64) (name String)) (→ (Option I64))
      (let ((end (+ (+ at 1) (string-length name))))
        (if (and (< end (array-length text))
                 (text-at? text at (string-append "<" name))
                 (or (char-whitespace? (array-ref text end)) (= (array-ref text end) #\>)))
            (Some (declaration-end text end (None)))
            (None))))

    ;; A page may begin with a BOM, whitespace and comments before its
    ;; doctype. Keep that prefix before injected metadata, preserving standards
    ;; mode. A quoted public/system identifier may itself contain `>`.

    (define (doctype-end (text (Array Char))) (→ I64)
      (let ((start (preamble-end text 0)))
        (if (text-at? text start "<!doctype")
            (declaration-end text (+ start 9) (None))
            start)))

    (define (preamble-end (text (Array Char)) (at I64)) (→ I64)
      (cond ((>= at (array-length text)) at)
            ((or (char-whitespace? (array-ref text at))
                 (= (array-ref text at) (i32->char 65279)))
             (preamble-end text (+ at 1)))
            ((text-at? text at "<!--")
             (match (comment-end text (+ at 4))
               ((Some end) (preamble-end text end))
               ((None) at)))
            (else at)))

    (define (comment-end (text (Array Char)) (at I64)) (→ (Option I64))
      (cond ((> (+ at 3) (array-length text)) (None))
            ((text-at? text at "-->") (Some (+ at 3)))
            (else (comment-end text (+ at 1)))))

    (define (declaration-end (text (Array Char)) (at I64) (quote (Option Char))) (→ I64)
      (if (>= at (array-length text)) at
          (let ((char (array-ref text at)))
            (match quote
              ((Some delimiter)
               (declaration-end text (+ at 1) (if (= char delimiter) (None) quote)))
              ((None)
               (cond ((= char #\>) (+ at 1))
                     ((or (= char #\") (= char #\'))
                      (declaration-end text (+ at 1) (Some char)))
                     (else (declaration-end text (+ at 1) (None)))))))))

    ;; ---- Builds ----

    ;; A script's build: its program compiled, linked and packaged into a
    ;; generation of its own, then published by replacing the script's link
    ;; in its workspace's build/ at once. A compile that reaches a generated
    ;; library runs its producer first, and then compiles again. A check, for
    ;; the language server, compiles as a build does and writes nothing.
    ;;
    ;; Every build, debug or release, compiles the whole program afresh into
    ;; one module, linked with its runtime in-process (snail shell assembler).
    ;; The compiler carries no checked code or emitted modules between builds.
    ;;
    ;; The compiler, assembler and linker run in this program. Node runs
    ;; producers through `run` (snail shell process). A build that fails removes
    ;; every generation it made, and only those, so the outputs of earlier
    ;; builds stay published.

    ;; ---- Tools and modes ----

    ;; What a build runs besides the compiler: `root` holds the standard
    ;; libraries (src/), the browser host's files and the native runner,
    ;; `runtime` is the runtime module a program is linked with, `toolchain`
    ;; the one a program that links the assembler is, whose services
    ;; include it, and `node` runs producers. Binaryen's wasm-opt, which
    ;; optimizes a release build, is found on PATH. `building` holds the
    ;; scripts whose builds this one is part of, outermost first: a producer
    ;; is handed its build's, so a script that embeds itself is refused.
    (record Tools
      ((root String)
       (runtime String)
       (toolchain String)
       (node String)
       (building (List String))))

    ;; Every build compiles the whole program to one module and fuses it
    ;; with the runtime: NAME.wasm, with copies of the files it links, so
    ;; its directory can be served or shipped on its own, a page's with the
    ;; browser host and a Node program's as an npm package. A release build
    ;; also optimizes the module with wasm-opt, which can inline the
    ;; runtime's functions into the program; that is the modes' one
    ;; difference.
    (enum Mode
      (Debug)
      (Release))

    ;; ---- Scripts ----

    ;; Where a script's program runs: on Node or in a page.
    (enum Platform
      (Node)
      (Browser))

    (define (platform-library (platform Platform)) (→ (List String))
      (list "snail"
            "target"
            (match platform
              ((Node) "node")
              ((Browser) "browser"))))

    ;; A script: `file`, an absolute path, in `workspace`, the workspace
    ;; discovered from its containing directory.
    (record Script
      ((file String)
       (workspace String)))

    ;; The script at `path`, taken from the working directory if relative.
    (define (script-at (fs Fs) (environment E) (path String))
      (→ Script) (! IO)
      (∀ (E))
      (⊨ (Process-Environment E))
      (script-file fs (from-working-directory environment path)))

    ;; The script at an absolute path.
    (define (script-file (fs Fs) (path String)) (→ Script) (! IO)
      (unless (file-exists? fs path) (panic (string-append "there is no script at " path)))
      (match (find-script fs path)
        ((Some script) script)
        ((None)
         (panic
          (string-append "no folder above " path " holds src/ or snail-scheme-workspace.datum")))))

    ;; The editor may open documents outside any workspace.
    (define (find-script (fs Fs) (path String)) (→ (Option Script)) (! IO)
      (let ((file (normalized path)))
        (match (workspace-above fs (directory-of file))
          ((Some root) (Some (new Script (file file) (workspace root))))
          ((None) (None)))))

    ;; A path made absolute against the working directory.

    (define (from-working-directory (environment E) (path String))
      (→ String) (! IO)
      (∀ (E))
      (⊨ (Process-Environment E))
      (if (string-prefix? "/" path)
          path
          (string-append (match (working-directory environment)
                           ((Some directory) directory)
                           ((None) (panic "there is no working directory")))
                         "/"
                         path)))

    ;; An absolute path without empty or "." components, and with each ".."
    ;; taking the component before it.

    (define (normalized (absolute String)) (→ String)
      (let ((parts (fold-left (lambda (kept part)
                                (cond ((or (= part "") (= part ".")) kept)
                                      ((= part "..") (match kept
                                                       ((Cons _ rest) rest)
                                                       ((Nil) (Nil))))
                                      (else (Cons part kept))))
                              (Nil)
                              (split-path absolute))))
        (string-append "/" (string-join (reverse parts) "/"))))

    ;; The script's path in its workspace, and without its extension, the
    ;; name of its build: build/NAME holds its output.

    (define (script-path (script Script)) (→ String)
      (let ((workspace (● script workspace)) (file (● script file)))
        (substring file (+ (string-length workspace) 1) (string-length file))))

    (define (script-name (script Script)) (→ String)
      (let* ((path (script-path script))
             (name-start (match (string-index-right path #\/) ((Some at) (+ at 1)) ((None) 0))))
        (match (string-index-right path #\.)
          ((Some dot) (if (>= dot name-start) (substring path 0 dot) path))
          ((None) path))))

    ;; Builds the script for `platform` and publishes it; answers its
    ;; generation. A producer can call this too, with `producer-tools`, to
    ;; embed another build: its generated library links the files.

    (define (build-script (processes P)
                          (fs Fs)
                          (clock C)
                          (tools Tools)
                          (script Script)
                          (platform Platform)
                          (mode Mode))
      (→ String) (! IO Suspend) (∀ (C P)) (⊨ (Clock C) (Processes P))
      (match (with-builder fs clock (building-script tools script)
                           (● script workspace)
                           mode
                           (lambda (builder)
                             (build-target processes
                                           fs
                                           clock
                                           builder
                                           (script-target fs script platform))))
        ((Err failure) (panic (failure->string failure)))
        ((Ok output)
         (match (publish fs (● script workspace) output)
           ((Err message) (panic message))
           ((Ok _) (● output directory))))))

    ;; The tools of the script's build, which its producers are run with.
    ;; A producer that builds a script already being built would be run
    ;; again by that build, without end, so it stops here.

    (define (building-script (tools Tools) (script Script)) (→ Tools)
      (let ((building (append (● tools building) (list (● script file)))))
        (when (member? (● script file) (● tools building))
          (panic (string-append "a script's build embeds itself: " (string-join building " → "))))
        (Tools-building-set tools building)))

    ;; The build target a script is: a page, with the public/ folder beside
    ;; the script if there is one, or a program.

    (define (script-target (fs Fs) (script Script) (platform Platform))
      (→ Target) (! IO)
      (new Target
        (name (script-name script))
        (browser? (match platform ((Browser) #t) (_ #f)))
        (platform (Some (platform-library platform)))
        (entry (● script file))
        (public (match platform
                  ((Browser) (script-public fs script))
                  (_ (None))))))

    (define (script-public (fs Fs) (script Script)) (→ (Option String)) (! IO)
      (let* ((directory (directory-of (script-path script)))
             (public (if (= directory "") "public" (string-append directory "/public"))))
        (if (file-exists? fs (string-append (● script workspace) "/" public))
            (Some public)
            (None))))

    ;; ---- Checks ----

    ;; The script checked for `platform` as a build would, its producers
    ;; run, and nothing written: its program as the checker typed it.

    (define (check-script (processes P)
                          (fs Fs)
                          (clock C)
                          (tools Tools)
                          (script Script)
                          (platform Platform))
      (→ (Result Typed Failure)) (! IO Suspend) (∀ (C P)) (⊨ (Clock C) (Processes P))
      (checking processes fs clock (building-script tools script)
                (● script workspace)
                (lambda (working) (script-target fs script platform))))

    ;; The library `name` of `workspace`, checked as the program that
    ;; imports it is, under no target.

    (define (check-library (processes P)
                           (fs Fs)
                           (clock C)
                           (tools Tools)
                           (workspace String)
                           (name (List String)))
      (→ (Result Typed Failure)) (! IO Suspend) (∀ (C P)) (⊨ (Clock C) (Processes P))
      (checking processes fs clock tools
                workspace
                (lambda (working)
                  (let ((entry (string-append working "/check.scm")))
                    (expect-file (write-text-file fs
                                                  entry
                                                  (string-append "(import ("
                                                                 (string-join name " ")
                                                                 "))\n")
                                                  (Create-Or-Replace))
                                 entry)
                    (new Target
                      (name "check")
                      (browser? #f)
                      (platform (None))
                      (entry entry)
                      (public (None)))))))

    ;; The program `target` gives, in a working directory of its own,
    ;; checked as a debug build would check it.

    (define (checking (processes P)
                      (fs Fs)
                      (clock C)
                      (tools Tools)
                      (workspace String)
                      (target (Fn String → Target ! IO)))
      (→ (Result Typed Failure)) (! IO Suspend) (∀ (C P)) (⊨ (Clock C) (Processes P))
      (with-builder fs clock tools
                    workspace
                    (Debug)
                    (lambda (builder)
                      (in-working fs builder
                                  "check"
                                  (lambda (working)
                                    (● (check-target
                                        processes
                                        fs
                                        builder
                                        (target working)
                                        working)
                                       typed))))))

    ;; What a producer's build runs, from its command line: a build runs a
    ;; producer with the path its output goes to, then the build's tools,
    ;; the scripts being built last.

    (define (producer-tools (arguments Arguments)) (→ Tools)
      (match (command-line arguments)
        ((Cons _ (Cons _ (Cons root (Cons runtime (Cons toolchain (Cons node building))))))
         (new Tools
           (root root)
           (runtime runtime)
           (toolchain toolchain)
           (node node)
           (building building)))
        (_ (panic "producer-tools: this program is not a producer a build ran"))))

    ;; ---- Failures ----

    ;; Why a build stopped: a compile's diagnostics, each naming its source
    ;; point, or a failure of the build's own work, which names a file or a
    ;; command.
    (enum Failure
      (Compile-Failure ((diagnostics Diagnostics)))
      (Build-Failure ((message String))))

    (define (failure->string (failure Failure)) (→ String)
      (match failure
        ((Compile-Failure diagnostics) (diagnostics->string diagnostics))
        ((Build-Failure message) message)))

    (effect Build-Stop ((build-stop (Fn Failure → Never))))

    (define (stop-build (failure Failure)) (→ A) (! Build-Stop) (∀ (A))
      (absurd (build-stop failure)))

    (define (fail-build (message String)) (→ A) (! Build-Stop) (∀ (A))
      (stop-build (Build-Failure message)))

    (define (attempt (work (Fn → T ! IO Suspend Build-Stop))) (→ (Result T Failure))
      (! IO Suspend) (∀ (T))
      (call/cc (lambda (exit)
                 (resume exit (handle Build-Stop
                                      ((build-stop (lambda (why) (resume exit (Err why)))))
                                      (Ok (work)))))))

    ;; A compile that fails stops the build with its diagnostic. One that
    ;; needs no producer asks for nothing.

    (define (compiled (work (Fn → T ! IO Suspend Compiler-Stop)))
      (→ T) (! IO Suspend Build-Stop)
      (∀ (T))
      (match (compiling work)
        ((Ok value) value)
        ((Err (Failed diagnostics)) (stop-build (Compile-Failure diagnostics)))
        ((Err (Requested (Generate-Input key)))
         (fail-build (string-append "internal error: a compile asked for the producer " key)))))

    ;; ---- Builders ----

    ;; One build and its producers share these source directories and tools.
    ;; Each build owns its scratch directory.
    (record Builder
      ((tools Tools)
       (workspace String)
       (directories (List String))
       (mode Mode)
       (scratch String)))

    (define (workspace-builder (fs Fs) (tools Tools) (root String) (mode Mode) (scratch String))
      (→ Builder) (! IO Suspend Build-Stop)
      (let ((directories (compiled (lambda () (workspace-directories fs root (● tools root))))))
        (new Builder (tools tools) (workspace root) (directories directories)
             (mode mode) (scratch scratch))))

    ;; `work` with a builder of its own, in a fresh scratch directory under
    ;; the repository's build/snail-run/, removed after; a failure is its
    ;; Result.

    (define (with-builder (fs Fs) (clock C) (tools Tools)
                          (workspace String)
                          (mode Mode)
                          (work (Fn Builder → T ! IO Suspend Build-Stop)))
      (→ (Result T Failure)) (! IO Suspend)
      (∀ (T C)) (⊨ (Clock C))
      (match (attempt (lambda ()
                        (fresh-scratch fs clock (string-append (● tools root) "/build/snail-run"))))
        ((Err failure) (Err failure))
        ((Ok scratch)
         (let* ((result (attempt (lambda ()
                                   (work (workspace-builder fs tools workspace mode scratch)))))
                (_ (remove-tree fs scratch)))
           result))))

    (define (fresh-scratch (fs Fs) (clock C) (scratch String))
      (→ String)
      (! IO Suspend Build-Stop)
      (∀ (C))
      (⊨ (Clock C))
      (expect-done (make-directories fs scratch) (string-append "cannot make " scratch))
      (fresh-directory fs (string-append scratch "/build-") "" (monotonic-nanoseconds clock)))

    ;; ---- A build ----

    ;; What a build makes: its name, whether it is a page, the target
    ;; library its program runs under, if any, its entry program's path,
    ;; and a page's public folder, relative to the workspace.
    (record Target
      ((name String)
       (browser? Bool)
       (platform (Option (List String)))
       (entry String)
       (public (Option String))))

    ;; A target's generation, not yet published: the target's name and the
    ;; directory that holds what was built for it.
    (record Output
      ((name String)
       (directory String)))

    ;; ---- Targets ----

    ;; Builds a target into a new generation, which goes if the build of it
    ;; fails.

    (define (build-target (processes P)
                          (fs Fs)
                          (clock C)
                          (builder Builder)
                          (target Target))
      (→ Output) (! IO Suspend Build-Stop) (∀ (C P)) (⊨ (Clock C) (Processes P))
      (let* ((name (● target name))
             (directory (prepare-generation fs clock builder name)))
        (removing fs directory
                  (lambda ()
                    (let ((libraries (build-program processes fs builder target directory)))
                      (if (● target browser?)
                          (package-browser fs builder target directory)
                          (package-node processes fs builder name directory libraries)))
                    (new Output (name name) (directory directory))))))

    ;; `work`'s value; when it fails, `directory` goes before the failure
    ;; does.

    (define (removing (fs Fs) (directory String) (work (Fn → T ! IO Suspend Build-Stop)))
      (→ T) (! IO Suspend Build-Stop)
      (∀ (T))
      (match (attempt work)
        ((Ok value) value)
        ((Err failure)
         (let ((_ (remove-tree fs directory)))
           (stop-build failure)))))

    ;; The target's program in its generation, compiled anew, with the
    ;; files it links; answers the libraries the program holds.

    (define (build-program (processes P)
                           (fs Fs)
                           (builder Builder)
                           (target Target)
                           (directory String))
      (→ (List String)) (! IO Suspend Build-Stop) (∀ (P)) (⊨ (Processes P))
      (in-working fs builder (● target name)
                  (lambda (working)
                    (let ((checked (check-target processes fs builder target working)))
                      (write-program processes fs builder target directory working checked)))))

    (define (check-target (processes P)
                          (fs Fs)
                          (builder Builder)
                          (target Target)
                          (working String))
      (→ Checked) (! IO Suspend Build-Stop) (∀ (P)) (⊨ (Processes P))
      (let* ((root (string-append working "/config"))
             (dir (string-append root "/snail/shell"))
             (directories (Cons root (● builder directories))))
        (expect-done (make-directories fs dir) dir)
        (let ((file (string-append dir "/build-mode.sld")))
          (expect-file (write-text-file fs
                                        file
                                        (string-append
                                         "(define-library (snail shell build-mode) (export debug-build?) "
                                         "(import (snail core base)) (begin (define debug-build? (→ Bool) "
                                         (match (● builder mode) ((Debug) "#t") ((Release) "#f"))
                                         ")))")
                                        (Create-Or-Replace))
                       file))
        (producing processes fs builder working directories
                   (lambda ()
                     (source->checked fs directories
                                      (● target entry)
                                      (lambda (loading forms)
                                        (generated-syntax fs working directories loading forms))
                                      (● target platform)
                                      (known-digests fs builder))))))

    ;; The program's one module, NAME.wasm, and copies of the files it links
    ;; in its store/; answers the libraries it holds. A release build's is
    ;; linked in `working` and optimized from there.

    (define (write-program (processes P) (fs Fs) (builder Builder)
                           (target Target)
                           (directory String)
                           (working String)
                           (checked Checked))
      (→ (List String)) (! IO Suspend Build-Stop) (∀ (P)) (⊨ (Processes P))
      (let* ((program (compiled (lambda () (checked->wat checked))))
             (output (string-append directory "/" (program-name (● target name)))))
        (match (● builder mode)
          ((Debug)
           (expect-file (write-binary-file fs output (linked-program processes fs builder program))
                        output))
          ((Release)
           (let ((linked (string-append working "/linked.wasm")))
             (expect-file
              (write-binary-file fs linked (linked-program processes fs builder program))
              linked)
             (optimize processes linked output))))
        (place-links fs builder directory
                     (append (● program links) (publish-resources fs builder target directory)))
        (● program libraries)))

    ;; `work` in a directory of its own in the build's scratch, removed after.

    (define (in-working (fs Fs)
                        (builder Builder)
                        (name String)
                        (work (Fn String → T ! IO Suspend Build-Stop)))
      (→ T) (! IO Suspend Build-Stop)
      (∀ (T))
      (let ((working (in-scratch builder (string-append "target-" (base-name name)))))
        (match (make-directories fs working)
          ((Err error)
           (fail-build (string-append "cannot make " working ": " (file-error-message error))))
          ((Ok _) (let* ((result (work working)) (_ (remove-tree fs working)))
                    result)))))

    (define (in-scratch (builder Builder) (name String)) (→ String)
      (string-append (● builder scratch) "/" name))

    ;; ---- Programs ----

    ;; The runtime's Cargo features a program needs, by the libraries it
    ;; reaches: a chassis uses Rapier, the text library ICU4X's Unicode data
    ;; and a tool that assembles the assembler, each in the same Wasm
    ;; instance as the GC program.
    (define runtime-features
      (→ (List (Pair String String)))
      (list (Pair "snail.shell.game.chassis" "rapier")
            (Pair "snail.shell.text" "unicode")
            (Pair "snail.shell.assembler" "assembler")))

    ;; The plain and assembler-only runtimes are built with the command
    ;; line; any other set of features is built here, once, in a Cargo
    ;; target of its own, which Cargo then keeps up to date.
    (define (program-runtime (processes P) (builder Builder) (libraries (List String)))
      (→ String) (! IO Suspend Build-Stop) (∀ (P)) (⊨ (Processes P))
      (let ((tools (● builder tools))
            (features (map (lambda (entry) (● entry second))
                           (filter (lambda (entry) (member? (● entry first) libraries))
                                   runtime-features))))
        (match features
          ((Nil) (● tools runtime))
          ((Cons "assembler" (Nil)) (● tools toolchain))
          (_
           (let* ((joined (string-join features ","))
                  (target (string-append (● tools root) "/build/wasm-support-" joined)))
             (run-tool processes
                       (new Command
                         (program (string-append (● tools root) "/scripts/build-runtime"))
                         (arguments (list target "--features" joined))
                         (directory (● tools root)))
                       (string-append "build the runtime with " joined))
             (string-append target "/wasm32-wasip1/release/snail_scheme_support.wasm"))))))

    ;; The program at `entry`, compiled in this process to one module and
    ;; linked with the runtime into `output`; the files it links ship beside
    ;; it. The compile's own files stay in `working`.

    (define (link-program (processes P) (fs Fs) (builder Builder)
                          (entry String)
                          (directories (List String))
                          (working String)
                          (output String))
      (→ (List Linked-File)) (! IO Suspend Build-Stop) (∀ (P)) (⊨ (Processes P))
      (let ((program (producing processes fs builder working directories
                                (lambda ()
                                  (source->wat fs directories
                                               entry
                                               (lambda (loading forms)
                                                 (generated-syntax fs working
                                                                   directories
                                                                   loading
                                                                   forms))
                                               (Some (list "snail" "target" "node"))
                                               (known-digests fs builder))))))
        (expect-file (write-binary-file fs output (linked-program processes fs builder program))
                     output)
        (● program links)))

    ;; The whole program fused with its runtime into one module.

    (define (linked-program (processes P) (fs Fs) (builder Builder) (program Whole-Program))
      (→ Bytes) (! IO Suspend Build-Stop) (∀ (P)) (⊨ (Processes P))
      (match (link (● program text)
                   (let ((file (program-runtime processes builder (● program libraries))))
                     (expect-file (read-binary-file fs file any-length) file)))
        ((Ok bytes) bytes)
        ((Err message) (fail-build (string-append "cannot link program: " message)))))

    ;; wasm-opt's -O2 over the linked module, enabling exactly the
    ;; proposals the program may use: the compiler's GC, typed references,
    ;; tail calls, bulk memory for its constant data and saturating
    ;; conversions, and the Rust runtime's wasm32-wasip1 defaults. Enabling
    ;; every feature would let it introduce one a host lacks: it then emits
    ;; exact reference types, which Node 26 rejects.

    (define (optimize (processes P) (linked String) (output String))
      (→ Unit) (! IO Suspend Build-Stop)
      (∀ (P))
      (⊨ (Processes P))
      (run-tool processes (new Command (program "wasm-opt")
                               (arguments (list "--enable-gc"
                                                "--enable-reference-types"
                                                "--enable-tail-call"
                                                "--enable-bulk-memory"
                                                "--enable-nontrapping-float-to-int"
                                                "--enable-sign-ext"
                                                "--enable-mutable-globals"
                                                "--enable-multivalue"
                                                "-O2"
                                                linked
                                                "-o"
                                                output))
                               (directory "."))
                "wasm-opt"))

    ;; What a host runs or a page loads: the program's module, named for
    ;; the last part of its target's name, the script's.

    (define (program-name (target String)) (→ String)
      (string-append (base-name target) ".wasm"))

    ;; ---- Linked files ----

    ;; A file a program links is an object: named for the SHA-256 of its
    ;; bytes, laid out by (snail shell blob-store). The
    ;; workspace keeps one store of them, build/.snail-store, which every
    ;; build of every script shares: an object is placed once and never
    ;; rewritten. A program reads its files from store/ beside its module,
    ;; where each is another name for the store's object, a hard link: a
    ;; program's bulky files are on disk once, and its directory still holds
    ;; them itself, to be served or shipped on its own. Nothing reclaims the
    ;; store; deleting build/ does.

    (define (workspace-store (builder Builder)) (→ String)
      (string-append (● builder workspace) "/build/.snail-store"))

    ;; The files `links` names, in the workspace's store and under
    ;; `directory`'s store/: a program's generation, or a producer's scratch.

    (define (place-links (fs Fs) (builder Builder) (directory String) (links (List Linked-File)))
      (→ Unit) (! IO Suspend Build-Stop)
      (for-each (lambda (link) (place-link fs (workspace-store builder) directory link))
                (delete-duplicates (lambda (a b) (= (● a digest) (● b digest))) links))
      (remember-digests fs builder links (base-name directory)))

    (define (place-link (fs Fs) (store String) (directory String) (link Linked-File))
      (→ Unit)
      (! IO Suspend Build-Stop)
      (match (store-file! fs store (● link path) (● link size) (Some (● link digest)))
        ((Err why) (fail-build (string-append "the linked file " (● link path) ": " why)))
        ((Ok digest)
         (for-each (lambda (part)
                     (let ((to (string-append directory "/store/" (● part path))))
                       (expect-done (make-directories fs (directory-part to)) to)
                       (name-object fs (string-append store "/" (● part path)) to)))
                   (blob-parts digest (● link size))))))

    ;; ---- Static resource catalogs ----

    ;; A script opts in with a neighbouring NAME.resources/ directory. Both
    ;; native and browser bundles serve the same resources.json and object URLs.
    ;; The script need not import any of the files it publishes.
    (define (publish-resources (fs Fs) (builder Builder) (target Target) (output String))
      (→ (List Linked-File)) (! IO Suspend Build-Stop)
      (let ((root (string-append (● builder workspace) "/" (● target name) ".resources")))
        (match (status-kind fs root)
          ((None) (Nil))
          ((Some (Directory))
           (let* ((known (by-path (empty-table) (known-digests fs builder)))
                  (files (catalog-files fs known root))
                  (members (map (lambda (file) (catalog-member root file)) files)))
             (let ((file (string-append output "/resources.json")))
               (expect-file
                (write-text-file fs file (json->string (Json-Object members)) (Create-Or-Replace))
                file))
             files))
          (_ (fail-build (string-append "resource catalog must be a directory: " root))))))

    (define (catalog-member (root String) (file Linked-File)) (→ (Pair String Json))
      (let* ((path (● file path))
             (name (substring path (+ (string-length root) 1) (string-length path)))
             (digest (Pair "sha256" (Json-String (● file digest))))
             (size (Pair "size" (Json-Integer (● file size)))))
        (Pair name (Json-Object (list digest size)))))

    (define (catalog-files (fs Fs) (known (Table Linked-File)) (directory String))
      (→ (List Linked-File)) (! IO Suspend Build-Stop)
      (concatenate
       (map (lambda (name)
              (let ((path (string-append directory "/" name)))
                (match (file-status fs path)
                  ((Ok status)
                   (match (● status kind)
                     ((Regular-File)
                      (list (compiled (lambda () (digested-file fs known path status)))))
                     ((Directory) (catalog-files fs known path))
                     (_ (fail-build (string-append "resource must be a regular file: " path)))))
                  ((Err why)
                   (fail-build
                    (string-append "cannot read " path ": " (file-error-message why)))))))
            (list-sort < (directory-names fs directory)))))

    ;; The digests of linked files the workspace's builds have read, in its
    ;; store at digests, a line a file: DIGEST SIZE MODIFIED PATH. A
    ;; compile trusts one while its file keeps that size and modification
    ;; time, so a large file is hashed once rather than every build. A
    ;; build that read new ones writes the whole list beside the old and
    ;; renames it over, so a reader sees one list or the other; of two
    ;; builds at once, the later rename wins and the other's files are
    ;; hashed again.

    (define (digests-path (builder Builder)) (→ String)
      (string-append (workspace-store builder) "/digests"))

    (define (known-digests (fs Fs) (builder Builder)) (→ (List Linked-File)) (! IO)
      (match (read-text-file fs (digests-path builder) 1073741824)
        ((Ok text)
         (fold-left (lambda (files line)
                      (match (digest-line (pieces line #\space))
                        ((Some file) (Cons file files))
                        ((None) files)))
                    (Nil)
                    (pieces text #\newline)))
        ((Err _) (Nil))))

    ;; `text` cut at each `separator`.

    (define (pieces (text String) (separator Char)) (→ (List String))
      (map (lambda (chars) (list->string (reverse chars)))
           (reverse
            (fold-left (lambda (found char)
                         (match found
                           ((Cons piece rest)
                            (if (= char separator)
                                (Cons (Nil) found)
                                (Cons (Cons char piece) rest)))
                           ((Nil) (Nil))))
                       (list (Nil))
                       (string->list text)))))

    ;; A line's fields, the path the rest of the line, spaces and all.

    (define (digest-line (fields (List String))) (→ (Option Linked-File))
      (match fields
        ((Cons digest (Cons size (Cons modified (Cons first rest))))
         (match (string->i64 size)
           ((Some size)
            (match (string->i64 modified)
              ((Some modified)
               (Some (new Linked-File
                       (digest digest)
                       (path (string-join (Cons first rest) " "))
                       (size size)
                       (modified modified))))
              ((None) (None))))
           ((None) (None))))
        (_ (None))))

    ;; The list with `links` in it, written when one is new. A path with a
    ;; newline in it is not kept.

    (define (remember-digests (fs Fs) (builder Builder) (links (List Linked-File)) (token String))
      (→ Unit) (! IO Suspend Build-Stop)
      (let* ((table (by-path (empty-table) (known-digests fs builder)))
             (fresh (filter (lambda (link) (new-digest? table link)) links)))
        (unless (null? fresh)
          (let ((path (digests-path builder))
                (writing (string-append (digests-path builder) ".writing." token)))
            (expect-file
             (write-text-file fs writing (digests-text (by-path table fresh)) (Create-Or-Replace))
             writing)
            (expect-done (rename-file fs writing path) (string-append "cannot write " path))))))

    (define (by-path (table (Table Linked-File)) (files (List Linked-File))) (→ (Table Linked-File))
      (fold-left (lambda (table file) (table-set table (● file path) file)) table files))

    (define (new-digest? (table (Table Linked-File)) (link Linked-File)) (→ Bool)
      (and (match (string-index (● link path) #\newline) ((Some _) #f) ((None) #t))
           (match (table-ref table (● link path))
             ((Some known)
              (not (and (= (● known digest) (● link digest))
                        (= (● known size) (● link size))
                        (= (● known modified) (● link modified)))))
             ((None) #t))))

    (define (digests-text (table (Table Linked-File))) (→ String)
      (string-join (map (lambda (file)
                          (string-join (list (● file digest)
                                             (repr (● file size))
                                             (repr (● file modified))
                                             (● file path))
                                       " "))
                        (table-values table))
                   "\n"))

    ;; Another name for the store's object, or a copy of it where the two
    ;; lie on different file systems.

    (define (name-object (fs Fs) (object String) (to String)) (→ Unit) (! IO Suspend Build-Stop)
      (match (make-hard-link fs object to)
        ((Ok _) (unit))
        ((Err _) (copy-into fs object to (string-append "cannot copy " object)))))

    ;; Runs a command to its end, and stops the build with what it wrote to
    ;; stderr unless it exits with status 0.

    (define (run-tool (processes P) (command Command) (name String))
      (→ Unit) (! IO Suspend Build-Stop) (∀ (P)) (⊨ (Processes P))
      (match (run-command processes command #u8())
        ((Err error) (fail-build (string-append "cannot run " name ": " (● error code))))
        ((Ok captured)
         (match (● captured exit)
           ((Exited 0) (unit))
           (exit (fail-build (string-append name " failed: " (failure-text captured exit))))))))

    ;; A failed command's stderr, or how it ended when it wrote nothing
    ;; that reads as text.

    (define (failure-text (captured Captured) (exit Exit)) (→ String)
      (match (utf8->string (● captured stderr))
        ((Ok stderr) (if (= stderr "") (how-it-ended exit) stderr))
        ((Err _) (how-it-ended exit))))

    (define (how-it-ended (exit Exit)) (→ String)
      (match exit
        ((Exited code) (string-append "exited with " (repr code)))
        ((Signaled name) (string-append "ended by " name))))

    ;; ---- Producers ----

    ;; A compile, with each producer it asks for run first. A compile that
    ;; reaches a generated library whose output `working` does not hold
    ;; prints the producer there and asks for it; the producer is compiled,
    ;; linked and run, writing that output, and the compile starts again.
    ;; The producer's own compile does the same, and the libraries loading
    ;; when it was reached begin its source, so one that needs its own
    ;; library is an import cycle.

    (define (producing (processes P) (fs Fs) (builder Builder)
                       (working String)
                       (directories (List String))
                       (work (Fn → T ! IO Suspend Compiler-Stop)))
      (→ T) (! IO Suspend Build-Stop)
      (∀ (T P)) (⊨ (Processes P))
      (match (compiling work)
        ((Ok value) value)
        ((Err (Failed diagnostics)) (stop-build (Compile-Failure diagnostics)))
        ((Err (Requested (Generate-Input key)))
         (produce processes fs builder working directories key)
         (producing processes fs builder working directories work))))

    (define (produce (processes P)
                     (fs Fs)
                     (builder Builder)
                     (working String)
                     (directories (List String))
                     (key String))
      (→ Unit) (! IO Suspend Build-Stop) (∀ (P)) (⊨ (Processes P))
      (let ((program (string-append working "/" key ".wasm")))
        (place-links fs builder
                     working
                     (link-program processes fs builder
                                   (string-append working "/" key ".scm")
                                   directories
                                   working
                                   program))
        (run-producer processes fs builder program (string-append working "/" key ".syntax"))))

    ;; A producer runs in the workspace, and its command line
    ;; names its output's path and then the build's tools (`producer-tools`).

    (define (run-producer (processes P)
                          (fs Fs)
                          (builder Builder)
                          (program String)
                          (output String))
      (→ Unit) (! IO Suspend Build-Stop) (∀ (P)) (⊨ (Processes P))
      (let ((tools (● builder tools)))
        (run-tool processes (new Command (program (● tools node))
                                 (arguments (append (list "--no-warnings"
                                                          (string-append (● tools root)
                                                                         "/host/native/run-snail.mjs")
                                                          program
                                                          output
                                                          (● tools root)
                                                          (● tools runtime)
                                                          (● tools toolchain)
                                                          (● tools node))
                                                    (● tools building)))
                                 (directory (● builder workspace)))
                  "the producer")
        (unless (file-exists? fs output)
          (fail-build "the producer did not write its generated library"))))

    ;; ---- Node packages ----

    ;; A Node build's generation is an npm package around its module, which
    ;; runs wherever it is copied: `npm start -- ARGUMENT ...` runs it, as
    ;; `cargo run` runs a crate, and so does `node main.mjs`. Its main.mjs
    ;; runs NAME.wasm with the native host, whose files it holds under host/
    ;; as the repository keeps them, so their imports are unchanged. A
    ;; program that holds (snail runtime gpu) may ask for a device and
    ;; decode an image: its package holds the GPU host's addon,
    ;; crates/snail-scheme-gpu built for this machine, as
    ;; host/native/snail-scheme-gpu.node, and depends on the @napi-rs/canvas
    ;; package at the version the repository's package.json pins; npm
    ;; installs it in the package, or Node finds the repository's in a
    ;; folder above. Other programs depend on nothing. An executable made of the package, or its publication, is the work of
    ;; Node's own tools (doc/book/snail-scheme/workspaces.md, "A Node package").

    (define node-files (→ (List String))
      (list "native/run-snail.mjs"
            "native/answers.mjs"
            "native/gpu.mjs"
            "native/process-imports.mjs"
            "native/process.mjs"
            "native/socket-imports.mjs"
            "native/streams.mjs"
            "native/tcp.mjs"
            "native/udp.mjs"
            "native/web-imports.mjs"
            "browser/load.mjs"
            "browser/streams.mjs"
            "browser/tasks.mjs"
            "browser/trace.mjs"))

    (define (package-node (processes P) (fs Fs) (builder Builder)
                          (name String)
                          (directory String)
                          (libraries (List String)))
      (→ Unit) (! IO Suspend Build-Stop) (∀ (P)) (⊨ (Processes P))
      (let ((root (● (● builder tools) root)))
        (for-each (lambda (file)
                    (copy-into fs (string-append root "/host/" file)
                               (string-append directory "/host/" file)
                               (string-append "cannot copy the native host's " file)))
                  node-files)
        (let ((platform (if (member? "snail.runtime.gpu" libraries)
                            (build-gpu-host processes
                                            builder
                                            (string-append directory
                                                           "/host/native/snail-scheme-gpu.node"))
                            (Nil))))
          (let ((file (string-append directory "/host/browser/blob-format.mjs")))
            (expect-file (write-text-file fs file (blob-host-format) (Create-Or-Replace)) file))
          (let ((file (string-append directory "/main.mjs")))
            (expect-file (write-text-file fs file (node-main name) (Create-Or-Replace)) file))
          (let ((file (string-append directory "/package.json")))
            (expect-file (write-text-file fs
                                          file
                                          (json->string
                                           (node-manifest fs root name libraries platform))
                                          (Create-Or-Replace))
                         file)))))

    ;; The GPU host's addon, built for this machine in a Cargo target of
    ;; its own, which Cargo then keeps up to date, and copied to
    ;; `destination`; and the machine's system and architecture as Node
    ;; names them, `linux` and `x64`, which the addon runs on alone.

    (define (build-gpu-host (processes P) (builder Builder) (destination String))
      (→ (List String)) (! IO Suspend Build-Stop)
      (∀ (P))
      (⊨ (Processes P))
      (let ((root (● (● builder tools) root)))
        (words-of (tool-output processes
                               (new Command
                                 (program (string-append root "/scripts/build-gpu"))
                                 (arguments
                                  (list (string-append root "/build/native-gpu") destination))
                                 (directory root))
                               "build the GPU host"))))

    ;; A tool's standard output, once it has ended as `run-tool` requires.
    (define (tool-output (processes P) (command Command) (name String))
      (→ String) (! IO Suspend Build-Stop) (∀ (P)) (⊨ (Processes P))
      (match (run-command processes command #u8())
        ((Err error) (fail-build (string-append "cannot run " name ": " (● error code))))
        ((Ok captured)
         (match (Pair (● captured exit) (utf8->string (● captured stdout)))
           ((Pair (Exited 0) (Ok text)) text)
           ((Pair (Exited 0) (Err _)) (fail-build (string-append name " wrote no text")))
           ((Pair exit _)
            (fail-build (string-append name " failed: " (failure-text captured exit))))))))

    ;; The words of a text, between spaces and line ends.
    (define (words-of (text String)) (→ (List String))
      (let loop ((chars (string->list text)) (word (Nil)) (words (Nil)))
        (match chars
          ((Nil) (reverse (with-word word words)))
          ((Cons char rest)
           (if (char-whitespace? char)
               (loop rest (Nil) (with-word word words))
               (loop rest (Cons char word) words))))))

    (define (with-word (word (List Char)) (words (List String))) (→ (List String))
      (if (null? word) words (Cons (list->string (reverse word)) words)))

    ;; The package's entry, which runs NAME.wasm beside it with its own
    ;; arguments. Node warns that WASI is experimental as the runner loads,
    ;; which the command line's --no-warnings silences. The entry silences
    ;; warnings before it imports the runner, so the package runs alike
    ;; through npm, as `node main.mjs` and in an executable.

    (define (node-main (name String)) (→ String)
      (string-join (list "#!/usr/bin/env node"
                         (string-append "// Runs " (program-name name) ", a snail-scheme program.")
                         "import {join} from 'node:path';"
                         ""
                         "process.removeAllListeners('warning');"
                         (string-append "const program = join(import.meta.dirname, "
                                        (json->string (Json-String (program-name name)))
                                        ");")
                         "import('./host/native/run-snail.mjs').then(({start}) => start(program, process.argv.slice(2)));"
                         "")
                   "\n"))

    ;; package.json: the package is private, which keeps npm from
    ;; publishing it until its author gives it a version and a name of
    ;; their own. `npm start` and its one command, NAME, run main.mjs. A
    ;; package holding the GPU host names the system and architecture it
    ;; was built for, `platform`, so that npm refuses it on another.

    (define (node-manifest (fs Fs) (root String) (name String)
                           (libraries (List String))
                           (platform (List String)))
      (→ Json) (! IO Suspend Build-Stop)
      (let ((command (base-name name)))
        (Json-Object
         (concatenate
          (list (list (Pair "name" (Json-String command))
                      (Pair "private" (Json-Bool #t))
                      (Pair "scripts"
                            (Json-Object (list (Pair "start" (Json-String "node main.mjs")))))
                      (Pair "bin" (Json-Object (list (Pair command (Json-String "main.mjs"))))))
                (if (member? "snail.runtime.gpu" libraries)
                    (list (Pair "dependencies" (Json-Object (map (lambda (package)
                                                                   (Pair package
                                                                         (pinned-version fs
                                                                                         root
                                                                                         package)))
                                                                 (list "@napi-rs/canvas")))))
                    (Nil))
                (match platform
                  ((Cons os (Cons cpu (Nil)))
                   (list (Pair "os" (Json-Array (list (Json-String os))))
                         (Pair "cpu" (Json-Array (list (Json-String cpu))))))
                  ((Nil) (Nil))
                  (_ (fail-build "the GPU host's build named no system and architecture"))))))))

    ;; The version of `package` the repository's package.json pins, which
    ;; its own runs use too.

    (define (pinned-version (fs Fs) (root String) (package String))
      (→ Json)
      (! IO Suspend Build-Stop)
      (let* ((path (string-append root "/package.json"))
             (manifest (match (read-text-file fs path 1048576)
                         ((Ok text) (string->json text))
                         ((Err _) (None)))))
        (match (member-of (member-of manifest "dependencies") package)
          ((Some (Json-String version)) (Json-String version))
          (_ (fail-build (string-append path " pins no version of " package))))))

    (define (member-of (value (Option Json)) (name String)) (→ (Option Json))
      (match value
        ((Some value) (json-member value name))
        ((None) (None))))

    ;; ---- Browser packages ----

    (define browser-files (→ (List String))
      (list "host.mjs"
            "application.mjs"
            "runtime.mjs"
            "tasks.mjs"
            "trace.mjs"
            "entry.mjs"
            "gpu.mjs"
            "storage.mjs"
            "load.mjs"
            "streams.mjs"
            "style.css"
            "ui.mjs"
            "dom.mjs"
            "fetch.mjs"
            "files.mjs"
            "snail-icon.svg" "snail-icon-192.png" "snail-icon-512.png"))

    ;; The names a build of `target` writes at its generation's root: its
    ;; module, store/, the ownership marker and the browser host's files.
    ;; A public tree may use none of them.

    (define (generated-names (target String)) (→ (List String))
      (append (list (program-name target) "store" ".snail-target" "blob-format.mjs") browser-files))

    ;; The standalone source host carries an identical bootstrap copy. Every
    ;; packaged host gets these declarations directly from its compiler.
    (define (blob-host-format) (→ String)
      (string-append
       "// Generated by the Snail Scheme builder from (snail shell compiler digest).\n"
       "export const blobPartSize = " (repr blob-part-size) ";\n"
       "export const blobPartsPrefix = '" blob-parts-prefix "';\n"))

    ;; The browser host's files, then the target's public tree, if it has
    ;; one. The page is the public folder's index.html; none is generated.
    ;; UTF-8 pages receive a web-app manifest link and are told where the
    ;; program's module is. A public web-app manifest replaces the default
    ;; whole.

    (define (package-browser (fs Fs) (builder Builder) (target Target) (directory String))
      (→ Unit) (! IO Suspend Build-Stop)
      (let ((name (● target name)))
        (copy-browser-assets fs builder target directory)
        (ensure-web-manifest fs (string-append (base-name (● builder workspace)) " / " name)
                             directory)
        (prepare-browser-page fs directory (program-name name))))

    ;; Public assets were copied first. A supplied manifest is a complete
    ;; replacement; the default is a regular file in the same output tree.

    (define (ensure-web-manifest (fs Fs) (name String) (directory String)) (→ Unit) (! IO)
      (let ((path (string-append directory "/manifest.webmanifest")))
        (unless (file-exists? fs path)
          (expect-file
           (write-text-file fs path (json->string (web-app-manifest name)) (Create-Or-Replace))
           path))))

    (define (prepare-browser-page (fs Fs) (directory String) (program String))
      (→ Unit)
      (! IO Suspend)
      (let ((path (string-append directory "/index.html")))
        (when (kind-is? fs path (Regular-File))
          (match (utf8->string (expect-file (read-binary-file fs path any-length) path))
            ((Err _) (unit))
            ((Ok text)
             (expect-file (write-text-file fs path (with-web-app text program) (Create-Or-Replace))
                          path))))))

    (define (copy-browser-assets (fs Fs) (builder Builder) (target Target) (directory String))
      (→ Unit) (! IO Suspend Build-Stop)
      (let ((file (string-append directory "/blob-format.mjs")))
        (expect-file (write-text-file fs file (blob-host-format) (Create-Or-Replace)) file))
      (for-each (lambda (file)
                  (copy-into fs
                             (string-append (● (● builder tools) root) "/host/browser/" file)
                             (string-append directory "/" file)
                             (string-append "cannot copy the browser host's " file)))
                browser-files)
      (match (● target public)
        ((Some path)
         (copy-public fs
                      (public-directory fs builder path)
                      directory
                      (generated-names (● target name))))
        ((None) (unit))))

    ;; The public directory, which may not be the workspace or lie in
    ;; its build output, and whose every component is a directory, not a
    ;; link.

    (define (public-directory (fs Fs) (builder Builder) (text String))
      (→ String)
      (! IO Suspend Build-Stop)
      (begin
        (when (or (= text ".") (= (first-component text) "build"))
          (fail-build (string-append "public directory overlaps the build output: " text)))
        (fold-left (lambda (directory part)
                     (let ((next (string-append directory "/" part)))
                       (unless (kind-is? fs next (Directory))
                         (fail-build (string-append
                                      "public path must contain only directories, not links: "
                                      next)))
                       next))
                   (● builder workspace)
                   (split-path text))))

    ;; Copies a public tree into the generation. Nothing in it may replace
    ;; a file the build made, use a name `reserved` holds, which are those
    ;; the build writes at the root and none below, or be anything but a
    ;; regular file or a directory.

    (define (copy-public (fs Fs) (source String) (output String) (reserved (List String)))
      (→ Unit) (! IO Suspend Build-Stop)
      (for-each (lambda (name)
                  (let ((from (string-append source "/" name)) (to (string-append output "/" name)))
                    (when (or (member? name reserved)
                              (exists? fs to)
                              (= name ".snail-publish"))
                      (fail-build
                       (string-append "public file conflicts with a build artifact: " from)))
                    (match (status-kind fs from)
                      ((Some (Symbolic-Link))
                       (fail-build (string-append "public files cannot be symbolic links: " from)))
                      ((Some (Directory))
                       (match (make-directory fs to)
                         ((Err error)
                          (fail-build
                           (string-append "cannot make " to ": " (file-error-message error))))
                         ((Ok _) (copy-public fs from to (Nil)))))
                      ((Some (Regular-File))
                       (copy-into fs from to (string-append "cannot copy " from)))
                      (_ (fail-build (string-append
                                      "public entry must be a regular file or directory: "
                                      from))))))
                (directory-names fs source)))

    ;; ---- Generations ----

    ;; A new generation for the target `name` beside its output link,
    ;; build/NAME, holding only its ownership marker. A script's target is
    ;; named for its path, so its link and generation may lie below build/.
    ;; The output link, if any, must be one a build published.

    (define (prepare-generation (fs Fs) (clock C) (builder Builder) (name String))
      (→ String) (! IO Suspend Build-Stop) (∀ (C)) (⊨ (Clock C))
      (let* ((build (string-append (● builder workspace) "/build"))
             (output (string-append build "/" name))
             (beside (directory-part output)))
        (when (kind-is? fs build (Symbolic-Link))
          (fail-build (string-append "the build directory cannot be a symbolic link: " build)))
        (expect-done (make-directories fs beside) (string-append "cannot make " beside))
        (check-output fs output name)
        (let ((directory (fresh-directory fs (string-append beside "/.snail-")
                                          (string-append "-" (base-name name))
                                          (monotonic-nanoseconds clock))))
          (let ((file (string-append directory "/.snail-target")))
            (expect-file (write-text-file fs file name (Create-Or-Replace)) file))
          directory)))

    ;; A directory `STEM N SUFFIX` that no other build has made, as mkdtemp
    ;; makes one: N starts at `token`, and goes up while the name is taken.

    (define (fresh-directory (fs Fs) (stem String) (suffix String) (token I64))
      (→ String) (! IO Suspend Build-Stop)
      (let ((directory (string-append stem (repr token) suffix)))
        (match (make-directory fs directory)
          ((Ok _) directory)
          ((Err (Already-Exists)) (fresh-directory fs stem suffix (+ token 1)))
          ((Err error)
           (fail-build (string-append "cannot make " directory ": " (file-error-message error)))))))

    ;; An output is replaced only when it is a link to a generation beside
    ;; it whose marker names the target.

    (define (check-output (fs Fs) (output String) (name String)) (→ Unit) (! IO Suspend Build-Stop)
      (match (status-kind fs output)
        ((None) (unit))
        ((Some (Symbolic-Link))
         (let ((marker (string-append output "/.snail-target")))
           (unless (and (match (read-symbolic-link fs output)
                          ((Ok link) (and (string-prefix? ".snail-" link)
                                          (match (string-index link #\/)
                                            ((Some _) #f)
                                            ((None) #t))))
                          ((Err _) #f))
                        (kind-is? fs marker (Regular-File))
                        (= (expect-file (read-text-file fs marker any-length) marker) name))
             (unmanaged output))))
        ((Some _) (unmanaged output))))

    (define (unmanaged (output String)) (→ A) (! Suspend Build-Stop) (∀ (A))
      (fail-build (string-append "refusing to replace an unmanaged build output: " output)))

    ;; ---- Publication ----

    ;; Publishes a generation by replacing its target's link in the
    ;; workspace's build/ with one to it: a new link is made beside the
    ;; generation, then renamed into place, which is atomic. A failure
    ;; removes the generation and leaves the link as it was.

    (define (publish (fs Fs) (workspace String) (output Output))
      (→ (Result Unit String))
      (! IO Suspend)
      (let ((directory (● output directory))
            (link (string-append workspace "/build/" (● output name))))
        (match (attempt (lambda ()
                          (check-output fs link (● output name))
                          (expect-done (make-symbolic-link fs (base-name directory)
                                                           (string-append directory
                                                                          "/.snail-publish"))
                                       (string-append "cannot link " directory))
                          (expect-done
                           (rename-file fs (string-append directory "/.snail-publish") link)
                           (string-append "cannot publish " (● output name)))))
          ((Ok _) (Ok (unit)))
          ((Err failure)
           (let ((_ (remove-tree fs directory)))
             (Err (failure->string failure)))))))

    ;; ---- Files ----

    ;; The kind of what is at `path`, not following a link, or None when
    ;; nothing is.

    (define (status-kind (fs Fs) (path String)) (→ (Option File-Kind)) (! IO)
      (match (file-status fs path)
        ((Ok status) (Some (● status kind)))
        ((Err _) (None))))

    (define (kind-is? (fs Fs) (path String) (kind File-Kind)) (→ Bool) (! IO)
      (match (Pair (status-kind fs path) kind)
        ((Pair (Some (Regular-File)) (Regular-File)) #t)
        ((Pair (Some (Directory)) (Directory)) #t)
        ((Pair (Some (Symbolic-Link)) (Symbolic-Link)) #t)
        (_ #f)))

    (define (exists? (fs Fs) (path String)) (→ Bool) (! IO)
      (match (status-kind fs path)
        ((Some _) #t)
        ((None) #f)))

    (define (directory-names (fs Fs) (path String)) (→ (List String)) (! IO Suspend Build-Stop)
      (match (list-directory fs path)
        ((Ok names) names)
        ((Err error)
         (fail-build
          (string-append "cannot read directory " path ": " (file-error-message error))))))

    ;; Copies a file's bytes to `to`, making its directory first.

    (define (copy-into (fs Fs) (from String) (to String) (failure String))
      (→ Unit)
      (! IO Suspend Build-Stop)
      (unless (kind-is? fs from (Regular-File))
        (fail-build (string-append failure ": there is no file at " from)))
      (expect-done (make-directories fs (directory-part to)) failure)
      (expect-file
       (write-binary-file fs to (expect-file (read-binary-file fs from any-length) from))
       to))

    (define (expect-done (result (Result T File-Error)) (failure String))
      (→ Unit) (! Suspend Build-Stop)
      (∀ (T))
      (match result
        ((Ok _) (unit))
        ((Err error) (fail-build (string-append failure ": " (file-error-message error))))))

    ;; ---- Text ----

    (define (first-component (path String)) (→ String)
      (match (string-index path #\/)
        ((Some index) (substring path 0 index))
        ((None) path)))

    (define (base-name (path String)) (→ String)
      (match (last (split-path path))
        ((Some name) name)
        ((None) path)))

    ;; The directory that holds `path`, which has at least one slash.

    (define (directory-part (path String)) (→ String)
      (substring path 0 (- (string-length path) (+ (string-length (base-name path)) 1))))

    ))
