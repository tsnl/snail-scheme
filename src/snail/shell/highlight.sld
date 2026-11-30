;; Source text to classified tokens, for coloring code. The reader decides
;; where every token starts and ends: this library walks the text with the
;; lexical rules of (snail shell compiler read) and its classification of
;; tokens, and adds only what a reader discards, the comments and whitespace
;; between data. Text the reader would reject still classifies: a string the
;; text ends inside is a string to the end. Every character belongs to one
;; token, so the tokens tile the text. The book's preprocessor
;; (tools/highlight-book.sld) colors with these tokens, and `snail-scheme lsp`
;; (snail shell lsp) derives the range an editor marks for a compiler point
;; with the same lexical boundaries, and colours an editor's open text with
;; them as semantic tokens.
(define-library (snail shell highlight)
  (export
   Class
   Blank
   Comment
   Punctuation
   String-Literal
   Character-Literal
   Number-Literal
   Boolean-Literal
   Keyword
   Type-Name
   Defined-Name
   Identifier
   Invalid
   class-name
   Token
   highlight-tokens
   highlight-range)
  (import
   (snail core base)
   (only (snail shell compiler read)
         Source
         make-source
         source-text
         Whitespace
         Line-Comment
         Block-Comment
         Datum-Comment
         atmosphere-at
         Atmosphere
         Lexeme
         List-Open
         List-Close
         Quote-Mark
         Bytes-Open
         String-Lexeme
         Character-Lexeme
         Token-Lexeme
         End-Of-Text
         lexeme-at
         Boolean-Token
         Integer-Token
         Float-Token
         Name-Token
         Invalid-Token
         token-kind)
   (only (snail shell compiler core) core-keywords))
  (begin

    ;; ---- Classes ----

    ;; Punctuation is a list's brackets, a quote mark, and the `#u8(` that
    ;; opens a byte array. A defined name is the name a definition
    ;; introduces. An invalid token is one the reader rejects outright: `.`
    ;; or an unknown `#` syntax. Inside a literal, the classifier checks no
    ;; more than the lexeme does: escapes, character names and the range of
    ;; an integer are the reader's to check.
    (enum Class
      (Blank)
      (Comment)
      (Punctuation)
      (String-Literal)
      (Character-Literal)
      (Number-Literal)
      (Boolean-Literal)
      (Keyword)
      (Type-Name)
      (Defined-Name)
      (Identifier)
      (Invalid))

    ;; The name a page styles a class by.
    (define (class-name (class Class)) (→ String)
      (match class
        ((Blank) "whitespace")
        ((Comment) "comment")
        ((Punctuation) "punctuation")
        ((String-Literal) "string")
        ((Character-Literal) "character")
        ((Number-Literal) "number")
        ((Boolean-Literal) "boolean")
        ((Keyword) "keyword")
        ((Type-Name) "type")
        ((Defined-Name) "definition")
        ((Identifier) "identifier")
        ((Invalid) "invalid")))

    ;; ---- Keywords ----

    ;; The core forms are the compiler's own list. The rest are listed here,
    ;; once: (snail core base)'s derived syntax, then the words the expander
    ;; matches by name in libraries and signatures, then forms of
    ;; libraries that ship with the language.
    (define keywords (→ (List String))
      (append core-keywords
              (list "record" "let*" "letrec" "cond" "case" "when" "unless" "and" "or" "do" "else"
                    "define-library"
                    "import"
                    "export"
                    "only"
                    "except"
                    "prefix"
                    "rename"
                    "cond-expand"
                    "∀" "⊨" "deriving" "→"
                    "define-record-type" "guard")))

    ;; A definition names what follows `(define`, `(define-syntax` or `(:`.
    (define defining-forms (→ (List String))
      (list "define" "define-syntax" "declare"))

    ;; ---- Tokens ----

    ;; A token covers the characters from `start` up to `end`.
    (record Token
      ((start I64)
       (end I64)
       (class Class)))

    ;; What the next name means: after an opening bracket, `define`,
    ;; `define-syntax` or `:` starts a definition, and then the next name is
    ;; the one it defines, also when a list comes first, as in
    ;; `(define twice (lambda (x) ...))`. A quote mark and atmosphere leave this as it
    ;; is; any other lexeme ends it.
    (enum Naming
      (Plain)
      (Opened)
      (Defining))

    ;; ---- Classifying ----

    ;; The tokens of `text`, in order.
    (define (highlight-tokens (text String)) (→ (List Token))
      (let ((source (make-source "" text)))
        (let loop ((index 0) (naming (Plain)) (tokens (Nil)))
          (match (next-token source index naming)
            ((Some (Pair token next)) (loop (● token end) next (Cons token tokens)))
            ((None) (reverse tokens))))))

    ;; The token at `index` and the naming after it, or nothing at the end of
    ;; the text. Atmosphere comes first, as it does for the reader, and what
    ;; `#;` comments out is one comment with it.
    (define (next-token (source Source) (index I64) (naming Naming))
      (→ (Option (Pair Token Naming)))
      (match (atmosphere-at source index)
        ((Some (Pair (Datum-Comment) end))
         (Some (new Pair
                 (first (new Token (start index) (end (datum-end source end)) (class (Comment))))
                 (second naming))))
        ((Some (Pair atmosphere end))
         (Some (new Pair
                 (first (new Token (start index) (end end) (class (atmosphere-class atmosphere))))
                 (second naming))))
        ((None)
         (match (lexeme-at source index)
           ((Pair (End-Of-Text) _) (None))
           ((Pair lexeme end)
            (let ((classified (lexeme-class source index end lexeme naming)))
              (Some (new Pair
                      (first (new Token (start index) (end end) (class (● classified first))))
                      (second (● classified second))))))))))

    (define (atmosphere-class (atmosphere Atmosphere)) (→ Class)
      (match atmosphere
        ((Whitespace) (Blank))
        (_ (Comment))))

    ;; A lexeme's class, and the naming after it.
    (define (lexeme-class (source Source) (start I64) (end I64) (lexeme Lexeme) (naming Naming))
      (→ (Pair Class Naming))
      (match lexeme
        ((List-Open _)
         (new Pair
           (first (Punctuation))
           (second (match naming ((Defining) (Defining)) (_ (Opened))))))
        ((List-Close _) (new Pair (first (Punctuation)) (second (Plain))))
        ((Quote-Mark) (new Pair (first (Punctuation)) (second naming)))
        ((Bytes-Open) (new Pair (first (Punctuation)) (second (Plain))))
        ((String-Lexeme _) (new Pair (first (String-Literal)) (second (Plain))))
        ((Character-Lexeme) (new Pair (first (Character-Literal)) (second (Plain))))
        ((Token-Lexeme) (token-class (source-text source start end) naming))
        ;; `next-token` stops at the end of the text.
        ((End-Of-Text) (new Pair (first (Blank)) (second naming)))))

    (define (token-class (text String) (naming Naming)) (→ (Pair Class Naming))
      (match (token-kind text)
        ((Boolean-Token _) (new Pair (first (Boolean-Literal)) (second (Plain))))
        ((Integer-Token) (new Pair (first (Number-Literal)) (second (Plain))))
        ((Float-Token) (new Pair (first (Number-Literal)) (second (Plain))))
        ((Invalid-Token _) (new Pair (first (Invalid)) (second (Plain))))
        ((Name-Token) (name-class text naming))))

    (define (name-class (name String) (naming Naming)) (→ (Pair Class Naming))
      (match naming
        ((Defining) (new Pair (first (Defined-Name)) (second (Plain))))
        ((Opened)
         (if (member? name defining-forms)
             (new Pair (first (Keyword)) (second (Defining)))
             (new Pair (first (plain-name-class name)) (second (Plain)))))
        ((Plain) (new Pair (first (plain-name-class name)) (second (Plain))))))

    ;; A type's name starts with a capital letter.
    (define (plain-name-class (name String)) (→ Class)
      (cond ((member? name keywords) (Keyword))
            ((match (string->list name)
               ((Cons first _) (and (not (char<? first #\A)) (not (char<? #\Z first))))
               ((Nil) #f))
             (Type-Name))
            (else (Identifier))))

    ;; ---- Display ranges ----

    ;; A compiler point has no end. For display, mark its containing token;
    ;; an opening bracket or quote extends through its datum. These scalar
    ;; offsets are a half-open lexical range, not a compiler source span.
    ;; Whitespace keeps one cell, and EOF has an empty range for the view to
    ;; mark without borrowing the preceding token.
    (define (highlight-range (text String) (offset I64)) (→ (Pair I64 I64))
      (let* ((source (make-source "" text))
             (point (min (array-length (● source chars)) (max 0 offset))))
        (let loop ((index 0))
          (match (next-token source index (Plain))
            ((None) (new Pair (first point) (second point)))
            ((Some (Pair token _))
             (if (<= (● token end) point)
                 (loop (● token end))
                 (token-range source token point)))))))

    (define (token-range (source Source) (token Token) (point I64)) (→ (Pair I64 I64))
      (match (● token class)
        ((Blank) (new Pair (first point) (second (+ point 1))))
        ((Punctuation)
         (new Pair (first (● token start))
              (second (max (● token end) (datum-end source (● token start))))))
        (_ (new Pair (first (● token start)) (second (● token end))))))

    ;; ---- Datum boundaries ----

    ;; The index after the datum that `#;` comments out, found as the reader
    ;; finds it to skip it: a list or byte array runs to its closing
    ;; bracket, a quote mark goes on to the datum it quotes, and anything
    ;; else is one lexeme. Text the reader rejects still ends somewhere: a
    ;; closing bracket with no datum before it ends the comment, and so does
    ;; the end of the text.
    (define (datum-end (source Source) (index I64)) (→ I64)
      (let* ((start (atmosphere-end source index))
             (lexeme (lexeme-at source start))
             (end (● lexeme second)))
        (match (● lexeme first)
          ((End-Of-Text) start)
          ((List-Close _) start)
          ((Quote-Mark) (datum-end source end))
          ((List-Open _) (items-end source end))
          ((Bytes-Open) (items-end source end))
          (_ end))))

    ;; The index after the closing bracket of a list whose items start at
    ;; `index`.
    (define (items-end (source Source) (index I64)) (→ I64)
      (let* ((start (atmosphere-end source index)) (lexeme (lexeme-at source start)))
        (match (● lexeme first)
          ((End-Of-Text) start)
          ((List-Close _) (● lexeme second))
          (_ (items-end source (datum-end source start))))))

    ;; Skips atmosphere as the reader does, with the data `#;` comments out.
    (define (atmosphere-end (source Source) (index I64)) (→ I64)
      (match (atmosphere-at source index)
        ((Some (Pair (Datum-Comment) end)) (atmosphere-end source (datum-end source end)))
        ((Some (Pair _ end)) (atmosphere-end source end))
        ((None) index)))

    ))
