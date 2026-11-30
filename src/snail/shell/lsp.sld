;; `snail-scheme lsp`, the language server editors start: the Language Server
;; Protocol over standard input and output, for one workspace, the folder the
;; editor opened. Zed and VS Code start it through
;; editors/zed and editors/vscode; any editor that speaks the protocol can.
;;
;; It answers from checking each document the editor has open, in this
;; process, as a build would, whenever the editor opens or saves a file: a
;; script for the platform it is built for, a page when a public/ folder is
;; beside it and Node otherwise, and a library under src/ as the program
;; that imports it. A check reads the disk, so what it reports is what was
;; saved:
;;
;; - diagnostics: each failure a check met, at its place;
;; - hover: a name's type where it is used, as the checker instantiated it;
;; - definition: where a name used is defined, a global's definition or
;;   the form that binds a local;
;; - formatting: the open text as (snail shell format) formats it, which
;;   needs no check;
;; - colours: the open text's tokens as (snail shell highlight) classes
;;   them, which needs no check either.
;;
;; The server does one thing at a time: a request that arrives during a
;; check waits for it. Only messages from the editor drive it, and it ends
;; when its input does or the editor says to exit.
(define-library (snail shell lsp)
  (export
   serve-language)
  (import
   (snail core base)
   (snail core io)
   (snail core table)
   (snail shell json)
   (only (snail shell format) format-source format-width)
   (only (snail shell highlight)
         Class
         Comment
         String-Literal
         Character-Literal
         Number-Literal
         Boolean-Literal
         Keyword
         Type-Name
         Defined-Name
         Token
         highlight-tokens
         highlight-range)
   (only (snail shell compiler read)
         Loc
         Source-Diagnostic
         diagnostics->list
         diagnostic->string)
   (only (snail shell compiler core)
         Type
         type->string
         Expr
         Term
         Var
         Lambda
         Let
         Item
         Define
         expr-children
         short-name
         local-name
         name-owner)
   (only (snail shell compiler check) Typed)
   (only (snail shell process) Processes)
   (snail shell project build))
  (begin

    ;; ---- Messages ----

    ;; What standard input held next: a message, text that was not one, or
    ;; its end. Each message is headers, a blank line, and a body of as many
    ;; bytes of UTF-8 JSON as its Content-Length says.
    (enum Incoming
      (Message ((json Json)))
      (Malformed)
      (Ended))

    (define (read-message (in (Buffered-Reader P))) (→ (Result Incoming Io-Error)) (! IO Suspend)
      (∀ (P))
      (⊨ (Read-Port P))
      (result-let* ((length (read-headers in (None))))
        (match length
          ((None) (Ok (Ended)))
          ((Some length)
           (result-let* ((body (read-exactly! in length)))
             (Ok (match (utf8->string body)
                   ((Ok text) (match (string->json text)
                                ((Some json) (Message json))
                                ((None) (Malformed))))
                   ((Err _) (Malformed)))))))))

    ;; The Content-Length, once the blank line after the headers is read,
    ;; or None if the input ends first. Each header line ends in CR LF.

    (define (read-headers (in (Buffered-Reader P)) (length (Option I64)))
      (→ (Result (Option I64) Io-Error)) (! IO Suspend)
      (∀ (P))
      (⊨ (Read-Port P))
      (result-let* ((line (read-line! in)))
        (match line
          ((None) (Ok (None)))
          ((Some line)
           (let ((header (without-return line)))
             (cond
              ((= header "")
               (match length ((Some _) (Ok length)) ((None) (read-headers in length))))
              ((string-prefix? "content-length:" (ascii-downcase header))
               (read-headers in
                             (string->i64 (trimmed (substring header 15 (string-length header))))))
              (else (read-headers in length))))))))

    ;; ASCII letters lowered and every other scalar kept: header names
    ;; are ASCII, and Unicode's mapping would also lower the Kelvin sign.

    (define (ascii-downcase (text String)) (→ String)
      (list->string (map (lambda (char)
                           (if (and (>= char #\A) (<= char #\Z))
                               (integer->char (+ (char->integer char) 32))
                               char))
                         (string->list text))))

    (define (write-message (out P) (json Json)) (→ (Result Unit Io-Error)) (! IO Suspend)
      (∀ (P))
      (⊨ (Write-Port P))
      (let ((text (json->string json)))
        (write-string out (string-append "Content-Length: "
                                         (repr (string-length text))
                                         "\r\n\r\n"
                                         text))))

    (define (respond (out P) (id Json) (result Json)) (→ (Result Unit Io-Error)) (! IO Suspend)
      (∀ (P))
      (⊨ (Write-Port P))
      (write-message out (object (list (field "jsonrpc" (Json-String "2.0"))
                                       (field "id" id)
                                       (field "result" result)))))

    (define (refuse (out P) (id Json) (code I64) (message String))
      (→ (Result Unit Io-Error))
      (! IO Suspend)
      (∀ (P))
      (⊨ (Write-Port P))
      (write-message out
                     (object (list (field "jsonrpc" (Json-String "2.0"))
                                   (field "id" id)
                                   (field "error" (object (list (field "code" (Json-Integer code))
                                                                (field "message"
                                                                       (Json-String message)))))))))

    (define (notify (out P) (method String) (params Json)) (→ (Result Unit Io-Error)) (! IO Suspend)
      (∀ (P))
      (⊨ (Write-Port P))
      (write-message out (object (list (field "jsonrpc" (Json-String "2.0"))
                                       (field "method" (Json-String method))
                                       (field "params" params)))))

    ;; ---- JSON ----

    (define (object (members (List (Pair String Json)))) (→ Json)
      (Json-Object members))

    (define (field (name String) (value Json)) (→ (Pair String Json))
      (Pair name value))

    (define (member-at (json Json) (path (List String))) (→ (Option Json))
      (match path
        ((Nil) (Some json))
        ((Cons name rest)
         (match (json-member json name)
           ((Some inner) (member-at inner rest))
           ((None) (None))))))

    (define (text-at (json Json) (path (List String))) (→ (Option String))
      (match (member-at json path)
        ((Some (Json-String text)) (Some text))
        (_ (None))))

    (define (integer-at (json Json) (path (List String))) (→ I64)
      (match (member-at json path)
        ((Some (Json-Integer value)) value)
        (_ 0)))

    ;; ---- Text ----

    (define (without-return (line String)) (→ String)
      (if (string-suffix? "\r" line) (substring line 0 (- (string-length line) 1)) line))

    (define (trimmed (text String)) (→ String)
      (list->string (filter (lambda (char) (not (char-whitespace? char))) (string->list text))))

    ;; ---- Documents ----

    ;; A file the editor has open, by its path, with the text it holds,
    ;; which formatting reads and positions are counted in.
    (record Document
      ((path String)
       (text String)))

    ;; A file URI's path: `file://` and then the path, with each `%XX` the
    ;; byte it stands for.

    (define (uri->path (uri String)) (→ (Option String))
      (if (string-prefix? "file://" uri)
          (match (utf8->string (list->array (percent-decoded (string->list (substring uri
                                                                                      7
                                                                                      (string-length
                                                                                       uri))))))
            ((Ok path) (Some path))
            ((Err _) (None)))
          (None)))

    (define (percent-decoded (chars (List Char))) (→ (List U8))
      (match chars
        ((Nil) (Nil))
        ((Cons #\% (Cons high (Cons low rest)))
         (match (Pair (hex-value high) (hex-value low))
           ((Pair (Some high) (Some low))
            (Cons (i32->u8 (+ (* high 16) low)) (percent-decoded rest)))
           (_ (append (array->list (string->utf8 "%"))
                      (percent-decoded (Cons high (Cons low rest)))))))
        ((Cons char rest)
         (append (array->list (string->utf8 (make-string 1 char))) (percent-decoded rest)))))

    (define (hex-value (char Char)) (→ (Option I32))
      (let ((code (char->i32 char)))
        (cond ((and (>= code 48) (<= code 57)) (Some (- code 48)))
              ((and (>= code 65) (<= code 70)) (Some (- code 55)))
              ((and (>= code 97) (<= code 102)) (Some (- code 87)))
              (else (None)))))

    ;; A path's URI, each byte that is not unreserved, nor a slash, as `%XX`.

    (define (path->uri (path String)) (→ String)
      (string-append "file://"
                     (string-concatenate (map uri-byte (array->list (string->utf8 path))))))

    (define (uri-byte (byte U8)) (→ String)
      (let ((code (u8->i32 byte)))
        (if (or (and (>= code 48) (<= code 57))
                (and (>= code 65) (<= code 90))
                (and (>= code 97) (<= code 122))
                (member? code (list 45 46 47 95 126)))
            (make-string 1 (i32->char code))
            (string-append "%" (hex-digit (quotient code 16)) (hex-digit (remainder code 16))))))

    (define (hex-digit (value I32)) (→ String)
      (let ((digit (i32->i64 value)))
        (substring "0123456789ABCDEF" digit (+ digit 1))))

    (define (document-text (fs Fs) (documents (List Document)) (path String))
      (→ (Option String)) (! IO)
      (match (find (lambda (document) (= (● document path) path)) documents)
        ((Some document) (Some (● document text)))
        ((None)
         (match (read-text-file fs path 67108864)
           ((Ok text) (Some text))
           ((Err _) (None))))))

    ;; ---- Positions ----

    ;; The protocol counts a line's characters in UTF-16 code units; the
    ;; compiler counts a Loc's columns in characters from 1, and its lines
    ;; from 1. These convert between those and an index into the text.

    (define (code-units (char Char)) (→ I64)
      (if (>= (char->i32 char) 65536) 2 1))

    (define (line-start (chars (Array Char)) (line I64)) (→ I64)
      (let loop ((index 0) (line line))
        (cond ((<= line 0) index)
              ((>= index (array-length chars)) index)
              ((= (array-ref chars index) #\newline) (loop (+ index 1) (- line 1)))
              (else (loop (+ index 1) line)))))

    ;; The index of a position's character, at most the end of its line.

    (define (position->index (chars (Array Char)) (line I64) (units I64)) (→ I64)
      (let loop ((index (line-start chars line)) (left units))
        (cond ((<= left 0) index)
              ((>= index (array-length chars)) index)
              ((= (array-ref chars index) #\newline) index)
              (else (loop (+ index 1) (- left (code-units (array-ref chars index))))))))

    (define (index->position (chars (Array Char)) (index I64)) (→ Json)
      (let loop ((at 0) (line 0) (units 0))
        (cond ((or (>= at index) (>= at (array-length chars)))
               (object
                (list (field "line" (Json-Integer line)) (field "character" (Json-Integer units)))))
              ((= (array-ref chars at) #\newline) (loop (+ at 1) (+ line 1) 0))
              (else (loop (+ at 1) line (+ units (code-units (array-ref chars at))))))))

    (define (loc->index (chars (Array Char)) (loc Loc)) (→ I64)
      (min (array-length chars)
           (+ (line-start chars (- (● loc line) 1)) (max 0 (- (● loc column) 1)))))

    (define (index->loc (chars (Array Char)) (file String) (index I64)) (→ Loc)
      (let loop ((at 0) (line 1) (column 1))
        (cond ((>= at index) (new Loc (file file) (line line) (column column)))
              ((= (array-ref chars at) #\newline) (loop (+ at 1) (+ line 1) 1))
              (else (loop (+ at 1) line (+ column 1))))))

    (define (range (chars (Array Char)) (start I64) (end I64)) (→ Json)
      (object (list (field "start" (index->position chars start))
                    (field "end" (index->position chars end)))))

    ;; The token a compiler point names, as the editor should mark it: the
    ;; name, literal or bracketed datum that starts there.

    (define (loc-range (text String) (loc Loc)) (→ Json)
      (let* ((chars (string->utf32-array text))
             (marked (highlight-range text (loc->index chars loc))))
        (range chars (● marked first) (● marked second))))

    ;; ---- Diagnostics ----

    ;; A failure as the editor shows it: in a file, at a point or at its
    ;; start, with a message.
    (record Report
      ((file String)
       (loc (Option Loc))
       (message String)))

    ;; A diagnostic about no file, or a file that is not there, or a failure
    ;; of the check's own work, shows on the document checked. One in line 0
    ;; is about its file as a whole.

    (define (failure-reports (fs Fs) (document String) (failure Failure)) (→ (List Report)) (! IO)
      (match failure
        ((Compile-Failure diagnostics)
         (map (lambda (diagnostic) (diagnostic-report fs document diagnostic))
              (diagnostics->list diagnostics)))
        ((Build-Failure message) (list (whole-report document message)))))

    (define (diagnostic-report (fs Fs) (document String) (diagnostic Source-Diagnostic))
      (→ Report) (! IO)
      (let* ((loc (● diagnostic loc)) (file (● loc file)))
        (cond ((or (= (string-length file) 0) (not (file-exists? fs file)))
               (whole-report document (diagnostic->string diagnostic)))
              ((> (● loc line) 0)
               (new Report (file file) (loc (Some loc)) (message (● diagnostic message))))
              (else (whole-report file (diagnostic->string diagnostic))))))

    (define (whole-report (file String) (message String)) (→ Report)
      (new Report (file file) (loc (None)) (message message)))

    ;; Documents that share a library report its failures once.

    (define (distinct-reports (reports (List Report))) (→ (List Report))
      (let ((key (lambda (report)
                   (string-append (● report file)
                                  (match (● report loc) ((Some loc) (loc-key loc)) ((None) ""))
                                  " "
                                  (● report message)))))
        (delete-duplicates (lambda (a b) (= (key a) (key b))) reports)))

    ;; Each file's reports, and an empty list for each file reported before
    ;; that has none now, so the editor clears it. Answers the files
    ;; reported.

    (define (publish (fs Fs)
                     (out P)
                     (documents (List Document))
                     (before (List String))
                     (reports (List Report)))
      (→ (Result (List String) Io-Error)) (! IO Suspend)
      (∀ (P))
      (⊨ (Write-Port P))
      (let ((files (delete-duplicates = (map (lambda (report) (● report file)) reports))))
        (result-let* ((_ (result-for-each
                          (lambda (file)
                            (publish-file fs out documents
                                          file
                                          (filter (lambda (report) (= (● report file) file))
                                                  reports)))
                          (append files
                                  (filter (lambda (file) (not (member? file files))) before)))))
          (Ok files))))

    (define (publish-file (fs Fs)
                          (out P)
                          (documents (List Document))
                          (file String)
                          (reports (List Report)))
      (→ (Result Unit Io-Error)) (! IO Suspend)
      (∀ (P))
      (⊨ (Write-Port P))
      (let ((text (match (document-text fs documents file) ((Some text) text) ((None) ""))))
        (notify out "textDocument/publishDiagnostics"
                (object (list (field "uri" (Json-String (path->uri file)))
                              (field "diagnostics"
                                     (Json-Array (map (lambda (report) (report->json text report))
                                                      reports))))))))

    (define (report->json (text String) (report Report)) (→ Json)
      (object (list (field "range" (match (● report loc)
                                     ((Some loc) (loc-range text loc))
                                     ((None) (range (string->utf32-array text) 0 0))))
                    (field "severity" (Json-Integer 1))
                    (field "source" (Json-String "snail-scheme"))
                    (field "message" (Json-String (● report message))))))

    ;; ---- Names ----

    ;; What the checker knows of each name in the checked programs: each
    ;; use, by the point it is at, with its type there, and where each name
    ;; is bound. Names are the checker's unique ones, `library:name` for a
    ;; global and `name.N` for a local, so a use leads to one binding.
    (record Use
      ((name String)
       (type Type)))

    (record Index
      ((uses (Table Use))
       (bindings (Table Loc))))

    (define empty-index (→ Index)
      (new Index (uses (empty-table)) (bindings (empty-table))))

    (define (loc-key (loc Loc)) (→ String)
      (string-append (● loc file) ":" (repr (● loc line)) ":" (repr (● loc column))))

    ;; A definition's name is bound at its value, which starts at the form
    ;; that defines it; a local at the form that binds it.

    (define (index-programs (programs (List Typed))) (→ Index)
      (fold-left (lambda (index typed) (fold-left index-item index (● typed items)))
                 empty-index
                 programs))

    (define (index-item (index Index) (item (Item Expr))) (→ Index)
      (match item
        ((Define name value) (index-expr (bound index name (● value loc)) value))
        (_ index)))

    (define (bound (index Index) (name String) (loc Loc)) (→ Index)
      (Index-bindings-set index (table-set (● index bindings) name loc)))

    (define (index-expr (index Index) (expr Expr)) (→ Index)
      (let ((index (match (● expr term)
                     ((Var name _ _)
                      (Index-uses-set index
                                      (table-set (● index uses)
                                                 (loc-key (● expr loc))
                                                 (new Use (name name) (type (● expr type))))))
                     ((Let name _ _) (bound index name (● expr loc)))
                     ((Lambda params _)
                      (fold-left (lambda (index param) (bound index param (● expr loc)))
                                 index
                                 params))
                     (_ index))))
        (fold-left index-expr index (expr-children expr))))

    ;; The use whose name starts at or runs through `index` in `text`. The
    ;; text there must still spell it: an open text edited since the check
    ;; may have moved another token to the point the use was at.

    (define (use-at (names Index) (path String) (text String) (index I64)) (→ (Option Use))
      (let* ((chars (string->utf32-array text)) (start (name-start chars index)))
        (match (table-ref (● names uses) (loc-key (index->loc chars path start)))
          ((Some use)
           (if (written-at? chars start (string->utf32-array (source-name (● use name))))
               (Some use)
               (None)))
          ((None) (None)))))

    (define (name-start (chars (Array Char)) (index I64)) (→ I64)
      (if (and (> index 0) (not (delimiter? (array-ref chars (- index 1)))))
          (name-start chars (- index 1))
          index))

    (define (delimiter? (char Char)) (→ Bool)
      (or (char-whitespace? char) (member? char (string->list "()[]\";'"))))

    (define (source-name (name String)) (→ String)
      (if (= (name-owner name) "") (local-name name) (short-name name)))

    ;; ---- The server ----

    ;; The workspace is the folder the editor opened, once it says which;
    ;; `reported` the files whose diagnostics were last published; `names`
    ;; those of the programs the last checks typed.
    (record Server
      ((tools Tools)
       (workspace (Option String))
       (documents (List Document))
       (reported (List String))
       (names Index)
       (exiting Bool)))

    (define (serve-language (processes R)
                            (fs Fs)
                            (clock C)
                            (in Q)
                            (out P)
                            (tools Tools))
      (→ (Result Unit Io-Error)) (! IO Suspend)
      (∀ (Q P C R))
      (⊨ (Read-Port Q) (Write-Port P) (Clock C) (Processes R))
      (serve processes
             fs
             clock
             (buffered-reader in)
             out
             (new Server (tools tools) (workspace (None)) (documents (Nil)) (reported (Nil))
                  (names empty-index) (exiting #f))))

    (define (serve (processes R)
                   (fs Fs)
                   (clock C)
                   (in (Buffered-Reader Q))
                   (out P)
                   (server Server))
      (→ (Result Unit Io-Error)) (! IO Suspend)
      (∀ (Q P C R))
      (⊨ (Read-Port Q) (Write-Port P) (Clock C) (Processes R))
      (result-let* ((incoming (read-message in)))
        (match incoming
          ((Ended) (Ok (unit)))
          ((Malformed)
           (result-let* ((_ (refuse out (Json-Null) -32700 "the message is not JSON")))
             (serve processes fs clock in out server)))
          ((Message json)
           (result-let* ((next (receive processes fs clock out server json)))
             (if (● next exiting) (Ok (unit)) (serve processes fs clock in out next)))))))

    ;; A message with an id is a request, answered; one without, a
    ;; notification. A reply to a request of the server's has no method,
    ;; and the server sends none.

    (define (receive (processes Q)
                (fs Fs)
              (clock C)
              (out P)
              (server Server)
              (json Json))
      (→ (Result Server Io-Error)) (! IO Suspend)
      (∀ (P C Q))
      (⊨ (Write-Port P) (Clock C) (Processes Q))
      (let ((params
             (match (json-member json "params") ((Some params) params) ((None) (Json-Null)))))
        (match (Pair (json-member json "id") (text-at json (list "method")))
          ((Pair (Some id) (Some method)) (request fs out server id method params))
          ((Pair (None) (Some method)) (notified processes fs clock out server method params))
          (_ (Ok server)))))

    (define (request (fs Fs)
                     (out P)
                     (server Server)
                     (id Json)
                     (method String)
                     (params Json))
      (→ (Result Server Io-Error)) (! IO Suspend)
      (∀ (P))
      (⊨ (Write-Port P))
      (let ((answered
             (lambda ((result Json) (next Server)) (→ (Result Server Io-Error)) (! IO Suspend)
               (result-let* ((_ (respond out id result))) (Ok next)))))
        (cond ((= method "initialize")
               (answered capabilities (Server-workspace-set server (opened-folder params))))
              ((= method "shutdown") (answered (Json-Null) server))
              ((= method "textDocument/formatting")
               (answered (formatting server params) server))
              ((= method "textDocument/hover") (answered (hover server params) server))
              ((= method "textDocument/definition")
               (answered (definition fs server params) server))
              ((= method "textDocument/semanticTokens/full")
               (answered (colours server params) server))
              (else
               (result-let* ((_ (refuse out id -32601
                                        (string-append "snail-scheme lsp does not answer "
                                                       method))))
                 (Ok server))))))

    (define (notified (processes Q)
                      (fs Fs)
                      (clock C)
                      (out P)
                      (server Server)
                      (method String)
                      (params Json))
      (→ (Result Server Io-Error)) (! IO Suspend)
      (∀ (P C Q))
      (⊨ (Write-Port P) (Clock C) (Processes Q))
      (cond ((= method "initialized") (checked processes fs clock out server))
            ((= method "textDocument/didOpen")
             (checked processes fs clock out (opened server
                                                     (text-at params
                                                              (list "textDocument" "uri"))
                                                     (text-at params
                                                              (list "textDocument" "text")))))
            ((= method "textDocument/didChange")
             (Ok
              (opened server (text-at params (list "textDocument" "uri")) (changed-text params))))
            ((= method "textDocument/didClose") (Ok (closed server params)))
            ((= method "textDocument/didSave") (checked processes fs clock out server))
            ((= method "exit") (Ok (Server-exiting-set server #t)))
            (else (Ok server))))

    ;; Full text in every change, as the capabilities ask: the last change
    ;; holds the document.

    (define capabilities (→ Json)
      (object
       (list (field "capabilities"
                    (object (list (field "textDocumentSync"
                                         (object (list (field "openClose" (Json-Bool #t))
                                                       (field "change" (Json-Integer 1))
                                                       (field "save" (Json-Bool #t)))))
                                  (field "documentFormattingProvider" (Json-Bool #t))
                                  (field "hoverProvider" (Json-Bool #t))
                                  (field "definitionProvider" (Json-Bool #t))
                                  (field "semanticTokensProvider"
                                         (object (list (field "legend" legend)
                                                       (field "full" (Json-Bool #t))))))))
             (field "serverInfo" (object (list (field "name" (Json-String "snail-scheme"))))))))

    ;; The folder opened: the first workspace folder, the root URI, or the
    ;; root path, the protocol's names for it from newest to oldest.

    (define (opened-folder (params Json)) (→ (Option String))
      (match (member-at params (list "workspaceFolders"))
        ((Some (Json-Array (Cons folder _)))
         (match (text-at folder (list "uri")) ((Some uri) (uri->path uri)) ((None) (None))))
        (_
         (match (text-at params (list "rootUri"))
           ((Some uri) (uri->path uri))
           ((None) (text-at params (list "rootPath")))))))

    (define (changed-text (params Json)) (→ (Option String))
      (match (member-at params (list "contentChanges"))
        ((Some (Json-Array changes))
         (match (reverse changes)
           ((Cons change _) (text-at change (list "text")))
           ((Nil) (None))))
        (_ (None))))

    (define (opened (server Server) (uri (Option String)) (text (Option String))) (→ Server)
      (match (Pair (match uri ((Some uri) (uri->path uri)) ((None) (None))) text)
        ((Pair (Some path) (Some text))
         (Server-documents-set server
                               (Cons (new Document (path path) (text text))
                                     (without-document (● server documents) path))))
        (_ server)))

    (define (closed (server Server) (params Json)) (→ Server)
      (match (match (text-at params (list "textDocument" "uri"))
               ((Some uri) (uri->path uri))
               ((None) (None)))
        ((Some path) (Server-documents-set server (without-document (● server documents) path)))
        ((None) server)))

    (define (without-document (documents (List Document)) (path String)) (→ (List Document))
      (filter (lambda (document) (not (= (● document path) path))) documents))

    ;; ---- Checking ----

    ;; What a document is checked as: a script, for the platform it is
    ;; built for, or a library of a workspace, by its name.
    (enum Check
      (Script-Check
       ((script Script)
        (platform Platform)))
      (Library-Check
       ((workspace String)
        (name (List String)))))

    ;; A .scm file is a script, a page when a public/ folder is beside it;
    ;; an .sld file under its workspace's src/ is the library its path
    ;; there names. A document uses the same workspace discovery as a build.

    (define (document-check (fs Fs) (workspace String) (path String)) (→ (Option Check)) (! IO)
      (if (and (string-prefix? (string-append workspace "/") path) (file-exists? fs path))
          (match (find-script fs path)
            ((Some script) (check-in-workspace fs script))
            ((None) (None)))
          (None)))

    (define (check-in-workspace (fs Fs) (script Script)) (→ (Option Check)) (! IO)
      (let* ((path (● script file)) (root (● script workspace)) (src (string-append root "/src/")))
        (cond ((string-suffix? ".scm" path) (Some (Script-Check script (platform-beside fs path))))
              ((and (string-suffix? ".sld" path) (string-prefix? src path))
               (Some (Library-Check root (split-name (substring path (string-length src)
                                                                (- (string-length path) 4))))))
              (else (None)))))

    (define (platform-beside (fs Fs) (path String)) (→ Platform) (! IO)
      (if (file-exists? fs (string-append (parent path) "/public")) (Browser) (Node)))

    (define (parent (path String)) (→ String)
      (match (string-index-right path #\/)
        ((Some index) (substring path 0 index))
        ((None) "")))

    (define (split-name (path String)) (→ (List String))
      (match (string-index path #\/)
        ((Some index)
         (Cons (substring path 0 index)
               (split-name (substring path (+ index 1) (string-length path)))))
        ((None) (list path))))

    ;; A document's check: what failed, at its places, or the program as
    ;; the checker typed it.

    (define (check-document (processes P)
                            (fs Fs)
                            (clock C)
                            (tools Tools)
                            (workspace String)
                            (path String))
      (→ (Pair (List Report) (Option Typed))) (! IO Suspend) (∀ (C P)) (⊨ (Clock C) (Processes P))
      (match (document-check fs workspace path)
        ((None) (Pair (Nil) (None)))
        ((Some check)
         (match (match check
                  ((Script-Check script platform)
                   (check-script processes fs clock tools script platform))
                  ((Library-Check owner name)
                   (check-library processes fs clock tools owner name)))
           ((Ok typed) (Pair (Nil) (Some typed)))
           ((Err failure) (Pair (failure-reports fs path failure) (None)))))))

    ;; Checks every open document, then publishes what failed and keeps the
    ;; checked programs' names; when every check failed, those of the last
    ;; that did not stay.

    (define (checked
             (processes Q)
             (fs Fs)
             (clock C)
             (out P)
             (server Server))
      (→ (Result Server Io-Error)) (! IO Suspend)
      (∀ (P C Q))
      (⊨ (Write-Port P) (Clock C) (Processes Q))
      (match (● server workspace)
        ((None) (Ok server))
        ((Some workspace)
         (let* ((results (map (lambda (document)
                                (check-document processes
                                                fs
                                                clock
                                                (● server tools)
                                                workspace
                                                (● document path)))
                              (● server documents)))
                (programs (fold-right (lambda (result programs)
                                        (match (● result second)
                                          ((Some typed) (Cons typed programs))
                                          ((None) programs)))
                                      (Nil)
                                      results))
                (reports (distinct-reports (concatenate (map (lambda (result) (● result first))
                                                             results)))))
           (result-let* ((reported
                          (publish fs out (● server documents) (● server reported) reports)))
             (Ok (Server-reported-set (if (null? programs)
                                          server
                                          (Server-names-set server (index-programs programs)))
                                      reported)))))))

    ;; ---- Requests ----

    ;; The document a request names, with its path, if the editor has it
    ;; open.

    (define (requested (server Server) (params Json)) (→ (Option Document))
      (match (match (text-at params (list "textDocument" "uri"))
               ((Some uri) (uri->path uri))
               ((None) (None)))
        ((Some path) (find (lambda (document) (= (● document path) path))
                           (● server documents)))
        ((None) (None))))

    ;; One edit that replaces the whole text, or none when it is formatted.

    (define (formatting (server Server) (params Json)) (→ Json)
      (match (requested server params)
        ((Some document)
         (let* ((text (● document text)) (formatted (format-source text format-width)))
           (if (= text formatted)
               (Json-Array (Nil))
               (Json-Array
                (list (object (list (field "range"
                                           (let ((chars (string->utf32-array text)))
                                             (range chars 0 (array-length chars))))
                                    (field "newText" (Json-String formatted)))))))))
        ((None) (Json-Null))))

    (define (requested-use (server Server) (params Json)) (→ (Option Use))
      (match (requested server params)
        ((Some document)
         (let ((chars (string->utf32-array (● document text))))
           (use-at (● server names)
                   (● document path)
                   (● document text)
                   (position->index chars
                                    (integer-at params (list "position" "line"))
                                    (integer-at params (list "position" "character"))))))
        ((None) (None))))

    ;; A global shows the library it is from.

    (define (hover (server Server) (params Json)) (→ Json)
      (match (requested-use server params)
        ((Some use)
         (let ((name (● use name)))
           (object
            (list (field "contents"
                         (object (list (field "kind" (Json-String "markdown"))
                                       (field "value"
                                              (Json-String
                                               (string-append "```snail\n" (source-name name) " : "
                                                              (type->string (● use type)) "\n```"
                                                              (if (= (name-owner name) "")
                                                                  ""
                                                                  (string-append "\n\nfrom `"
                                                                                 (name-owner name)
                                                                                 "`"))))))))))))
        ((None) (Json-Null))))

    (define (definition (fs Fs) (server Server) (params Json)) (→ Json) (! IO)
      (match (requested-use server params)
        ((Some use)
         (match (table-ref (● (● server names) bindings) (● use name))
           ((Some loc)
            (match (document-text fs (● server documents) (● loc file))
              ((Some text)
               (object (list (field "uri" (Json-String (path->uri (● loc file))))
                             (field "range" (name-range text loc (source-name (● use name)))))))
              ((None) (Json-Null))))
           ((None) (Json-Null))))
        ((None) (Json-Null))))

    ;; A binding's point is the form that binds the name; the editor marks
    ;; the name itself, the first token in the form that is written as it.

    (define (name-range (text String) (loc Loc) (name String)) (→ Json)
      (let* ((chars (string->utf32-array text))
             (form (highlight-range text (loc->index chars loc)))
             (written (string->utf32-array name)))
        (match (find (lambda (start) (written-at? chars start written))
                     (map (lambda (offset) (+ (● form first) offset))
                          (iota (max 0 (- (● form second) (● form first))))))
          ((Some start) (range chars start (+ start (array-length written))))
          ((None) (range chars (● form first) (● form second))))))

    ;; Whether the token at `start` is `written`, delimited on both sides.

    (define (written-at? (chars (Array Char)) (start I64) (written (Array Char))) (→ Bool)
      (let ((end (+ start (array-length written))))
        (and (<= end (array-length chars))
             (or (= start 0) (delimiter? (array-ref chars (- start 1))))
             (or (= end (array-length chars)) (delimiter? (array-ref chars end)))
             (every? (lambda (offset)
                       (= (array-ref chars (+ start offset)) (array-ref written offset)))
                     (iota (array-length written))))))

    ;; ---- Colours ----

    ;; Each token (snail shell highlight) classes, as the protocol's
    ;; semantic tokens: a type from the legend, by its index, and whether the
    ;; token declares the name. Names used, brackets and blanks take the
    ;; editor's plain colour.

    (define legend (→ Json)
      (object (list (field "tokenTypes"
                           (Json-Array (map Json-String
                                            (list "comment" "string" "number" "keyword" "type"
                                                  "function"))))
                    (field "tokenModifiers" (Json-Array (list (Json-String "declaration")))))))

    (define (token-type (class Class)) (→ (Option I64))
      (match class
        ((Comment) (Some 0))
        ((String-Literal) (Some 1))
        ((Character-Literal) (Some 1))
        ((Number-Literal) (Some 2))
        ((Boolean-Literal) (Some 3))
        ((Keyword) (Some 3))
        ((Type-Name) (Some 4))
        ((Defined-Name) (Some 5))
        (_ (None))))

    ;; A token's piece on one line, since a client need not take a token
    ;; that spans lines: where it starts, in UTF-16 units, its length, its
    ;; type and modifiers.
    (record Span
      ((line I64)
       (column I64)
       (length I64)
       (type I64)
       (modifiers I64)))

    ;; Where a walk of the text has reached: an index, and the line and
    ;; UTF-16 column it is at.
    (record Cursor
      ((at I64)
       (line I64)
       (column I64)))

    (define (colours (server Server) (params Json)) (→ Json)
      (match (requested server params)
        ((Some document)
         (object
          (list
           (field "data" (Json-Array (map Json-Integer (encoded (spans (● document text)))))))))
        ((None) (Json-Null))))

    ;; The tokens tile the text, so walking each one's characters in turn
    ;; keeps the cursor at the next one's start; a token with no colour
    ;; moves it and adds no span.

    (define (spans (text String)) (→ (List Span))
      (let ((chars (string->utf32-array text)))
        (let loop ((tokens (highlight-tokens text))
                   (cursor (new Cursor (at 0) (line 0) (column 0)))
                   (out (Nil)))
          (match tokens
            ((Nil) (reverse out))
            ((Cons token rest)
             (let ((walked (token-spans chars cursor token)))
               (loop rest (● walked first) (append (reverse (● walked second)) out))))))))

    (define (step (chars (Array Char)) (cursor Cursor)) (→ Cursor)
      (let ((char (array-ref chars (● cursor at))))
        (if (= char #\newline)
            (new Cursor (at (+ (● cursor at) 1)) (line (+ (● cursor line) 1)) (column 0))
            (new Cursor (at (+ (● cursor at) 1)) (line (● cursor line))
                 (column (+ (● cursor column) (code-units char)))))))

    ;; The token's pieces, a line each, and the cursor at its end. A
    ;; newline ends a piece and is in none.

    (define (token-spans (chars (Array Char)) (start Cursor) (token Token))
      (→ (Pair Cursor (List Span)))
      (let ((type (token-type (● token class)))
            (modifiers (match (● token class) ((Defined-Name) 1) (_ 0))))
        (let loop ((from start) (cursor start) (out (Nil)))
          (let ((piece (lambda () (spanned from cursor type modifiers out))))
            (cond
             ((>= (● cursor at) (● token end)) (Pair cursor (reverse (piece))))
             ((= (array-ref chars (● cursor at)) #\newline)
              (let ((next (step chars cursor))) (loop next next (piece))))
             (else (loop from (step chars cursor) out)))))))

    (define (spanned (from Cursor)
                     (to Cursor)
                     (type (Option I64))
                     (modifiers I64)
                     (out (List Span)))
      (→ (List Span))
      (let ((length (- (● to column) (● from column))))
        (match type
          ((Some type)
           (if (and (= (● to line) (● from line)) (> length 0))
               (Cons (new Span (line (● from line)) (column (● from column)) (length length)
                          (type type) (modifiers modifiers))
                     out)
               out))
          ((None) out))))

    ;; Five numbers a span: its line and column relative to the span before,
    ;; the column only on the same line, then its length, type and modifiers.

    (define (encoded (spans (List Span))) (→ (List I64))
      (let loop ((spans spans) (line 0) (column 0) (out (Nil)))
        (match spans
          ((Nil) (reverse out))
          ((Cons span rest)
           (let ((same (= (● span line) line)))
             (loop rest (● span line) (● span column)
                   (append (reverse (list (- (● span line) line)
                                          (if same (- (● span column) column) (● span column))
                                          (● span length) (● span type) (● span modifiers)))
                           out)))))))))
