;; Syntax a program builds for the compiler. A `generate-library` recipe
;; returns the `define-library` form of the library it generates as Syntax,
;; and its producer writes that form as bytes the compiler decodes, so no
;; text is printed or parsed in between and a byte array travels as the
;; bytes it holds. Syntax here has no locations: the compiler places every
;; generated form at the recipe.
;;
;; `files-library` is the library a producer writes to embed a build: one
;; that links every file of the build's output.
(define-library (snail shell syntax)
  (export
   Syntax
   List-Syntax
   Symbol-Syntax
   Integer-Syntax
   Float-Syntax
   String-Syntax
   Char-Syntax
   Boolean-Syntax
   Bytes-Syntax
   form
   library-syntax
   linked-files
   syntax->bytes
   write-generated-library
   files-library)
  (import
   (snail core base)
   (snail core io)
   (only (snail shell resource) Resources))
  (begin

    ;; ---- Syntax ----

    ;; A float keeps the text the reader would read, with a point or an
    ;; exponent, as the compiler's literals do.
    (enum Syntax
      (List-Syntax ((items (List Syntax))))
      (Symbol-Syntax ((name String)))
      (Integer-Syntax ((value I64)))
      (Float-Syntax ((text String)))
      (String-Syntax ((value String)))
      (Char-Syntax ((value Char)))
      (Boolean-Syntax ((value Bool)))
      (Bytes-Syntax ((value Bytes))))

    ;; `(head item ...)`.

    (define (form (head String) (items (List Syntax))) (→ Syntax)
      (List-Syntax (Cons (Symbol-Syntax head) items)))

    ;; The form a recipe returns: `(define-library (name ...) (export ...)
    ;; (import (library ...) ...) (begin definition ...))`.

    (define (library-syntax (name (List String))
                            (exports (List String))
                            (imports (List (List String)))
                            (definitions (List Syntax)))
      (→ Syntax)
      (let ((library-name (lambda (parts) (List-Syntax (map Symbol-Syntax parts)))))
        (form "define-library"
              (list (library-name name)
                    (form "export" (map Symbol-Syntax exports))
                    (form "import" (map library-name imports))
                    (form "begin" definitions)))))

    ;; The definition of `name`, each file of `files` by a path of its own,
    ;; linked from where the file is, for a library that imports
    ;; (snail shell resource):
    ;;
    ;;   (define name (→ (List (Pair String Resource)))
    ;;     (list (Pair "PATH" (link-file "FILE")) ...))

    (define (linked-files (name String) (files (List (Pair String String)))) (→ Syntax)
      (form "define"
            (list (Symbol-Syntax name)
                  (form "→"
                        (list (form "List"
                                    (list (form "Pair"
                                                (list (Symbol-Syntax "String")
                                                      (Symbol-Syntax "Resource")))))))
                  (form "list"
                        (map (lambda (file)
                               (form "Pair"
                                     (list (String-Syntax (● file first))
                                           (form "link-file"
                                                 (list (String-Syntax (● file second)))))))
                             files)))))

    ;; ---- Encoding ----

    ;; Each form is a tag byte and its contents:
    ;;
    ;;   0 list     a count, then that many forms
    ;;   1 symbol   a text
    ;;   2 number   a text the reader reads as an integer or a float
    ;;   3 string   a text
    ;;   4 char     a scalar's code
    ;;   5 #f, 6 #t
    ;;   7 bytes    a count, then that many bytes as they are
    ;;
    ;; A count or a code is unsigned, seven bits to a byte with the low bits
    ;; first, and the high bit set on every byte but the last. A text is a
    ;; count of bytes, then its UTF-8. src/snail/shell/compiler/read.sld
    ;; decodes this.

    (define (syntax->bytes (syntax Syntax)) (→ Bytes)
      (array-concatenate (reverse (encode syntax (Nil)))))

    ;; The pieces of `syntax` before `pieces`, last first. A byte array is
    ;; its own piece, so its bytes are copied only when the pieces join.

    (define (encode (syntax Syntax) (pieces (List Bytes))) (→ (List Bytes))
      (match syntax
        ((List-Syntax items)
         (fold-left (lambda (pieces item) (encode item pieces))
                    (Cons (counted 0 (length items)) pieces)
                    items))
        ((Symbol-Syntax name) (Cons (text-piece 1 name) pieces))
        ((Integer-Syntax value) (Cons (text-piece 2 (i64->string value)) pieces))
        ((Float-Syntax text) (Cons (text-piece 2 text) pieces))
        ((String-Syntax value) (Cons (text-piece 3 value) pieces))
        ((Char-Syntax c) (Cons (counted 4 (char->integer c)) pieces))
        ((Boolean-Syntax value) (Cons (list->array (list (i32->u8 (if value 6 5)))) pieces))
        ((Bytes-Syntax bytes) (Cons bytes (Cons (counted 7 (array-length bytes)) pieces)))))

    ;; A tag and one count.

    (define (counted (tag I32) (count I64)) (→ Bytes)
      (list->array (Cons (i32->u8 tag) (count-bytes count))))

    ;; A tag and a text.

    (define (text-piece (tag I32) (text String)) (→ Bytes)
      (array-append (list->array (Cons (i32->u8 tag) (count-bytes (string-length text))))
                    (string->utf8 text)))

    (define (count-bytes (count I64)) (→ (List U8))
      (if (< count 128)
          (list (i32->u8 (i64->i32 count)))
          (Cons (i32->u8 (i64->i32 (+ 128 (remainder count 128))))
                (count-bytes (quotient count 128)))))

    ;; ---- Producers ----

    ;; Writes the syntax a recipe's expression returns to the file the
    ;; driver names as the producer's argument. The expression runs in a
    ;; task, so it may read the files its recipe links with `read-resource`,
    ;; and do what else it needs, such as building another script
    ;; ((snail shell project build)'s `build-script`), whose files the
    ;; library it writes can link.

    (define (write-generated-library (fs Fs)
                                     (arguments Arguments)
                                     (library (Fn → Syntax ! IO Suspend)))
      (→ Unit) (! IO Suspend)
      (match (command-line arguments)
        ((Cons _ (Cons path _))
         (expect-file (write-binary-file fs path (syntax->bytes (library))) path))
        (_ (panic "a producer writes its library to the path given as its argument"))))

    ;; ---- Embedding a build ----

    ;; What a producer that embeds a build writes: a library whose accessor
    ;; links every file of the build's output, by its path there.

    ;; `(define-library NAME (export ACCESSOR) ... (define (ACCESSOR) (→
    ;; (List (Pair String Resource))) (list (Pair PATH (link-file FILE))
    ;; ...)))`, one pair for each file under `directory`.

    (define (files-library (fs Fs) (name (List String)) (accessor String) (directory String))
      (→ Syntax) (! IO)
      (library-syntax name
                      (list accessor)
                      (list (list "snail" "core" "base") (list "snail" "shell" "resource"))
                      (list (form "define"
                                  (list (form accessor (Nil))
                                        (form "→" (list (form "List" (list (pair-type)))))
                                        (form "list"
                                              (map (lambda (path) (file-entry directory path))
                                                   (files-under fs directory ""))))))))

    (define (pair-type) (→ Syntax)
      (form "Pair" (list (Symbol-Syntax "String") (Symbol-Syntax "Resource"))))

    (define (file-entry (directory String) (path String)) (→ Syntax)
      (form "Pair"
            (list (String-Syntax path)
                  (form "link-file" (list (String-Syntax (string-append directory "/" path)))))))

    ;; Every file under `directory`/`prefix`, by its path from `directory`,
    ;; in name order. The root may name a published generation through its
    ;; output link. Its entries are directories or regular files.

    (define (files-under (fs Fs) (directory String) (prefix String)) (→ (List String)) (! IO)
      (match (list-directory fs (string-append directory "/" prefix))
        ((Ok names)
         (concatenate (map (lambda (name) (file-or-files fs directory (string-append prefix name)))
                           (list-sort < names))))
        ((Err _) (panic (string-append "cannot list " directory "/" prefix)))))

    (define (file-or-files (fs Fs) (directory String) (path String)) (→ (List String)) (! IO)
      (match (file-status fs (string-append directory "/" path))
        ((Ok status)
         (match (● status kind)
           ((Directory) (files-under fs directory (string-append path "/")))
           ((Regular-File) (list path))
           (_ (panic (string-append "cannot embed a special file: " path)))))
        ((Err _) (panic (string-append "cannot read " directory "/" path)))))

    ))
