;; The page's file pickers and drops as a `File-Picker`:
;; `page-file-picker` binds each operation to the browser host
;; (host/browser/files.mjs).
(define-library (snail shell files page)
  (export
   Page-File-Picker
   page-file-picker)
  (import
   (snail core base)
   (only (snail core io) Host)
   (prefix (snail runtime browser files) host-)
   (snail shell files))
  (begin

    ;; ---- Handling ----

    ;; The page's pickers and drops, which only a Host makes.
    (enum Page-File-Picker
      (The-File-Picker))

    (define (page-file-picker (host Host)) (→ Page-File-Picker)
      (The-File-Picker))

    (instance (File-Picker Page-File-Picker)
      (define (open-picker (picker Page-File-Picker) (choice Choice)) (→ Unit) (! IO)
        (host-open-picker (match choice
                            ((Some-Files) 0)
                            ((Folder) 1))))
      (define (chosen-files (picker Page-File-Picker)) (→ (List Chosen)) (! IO)
        (page-chosen))
      (define (download-text (picker Page-File-Picker) (name String)) (→ Download) (! IO)
        (let ((id (host-open-download (string->utf8 name))))
          (new Download
            (write (lambda (bytes)
                     (host-write-download id bytes)
                     (Ok (unit))))))))

    ;; The listing is each file's path and address, a NUL after each,
    ;; read as fields from the last back to the first.

    (define (page-chosen) (→ (List Chosen)) (! IO)
      (pairs (map list->string
                  (fold-right (lambda (index fields)
                                (let ((scalar (host-reply-scalar (i64->i32 index))))
                                  (match fields
                                    ((Cons field rest)
                                     (if (= scalar 0)
                                         (Cons (Nil) fields)
                                         (Cons (Cons (integer->char (i32->i64 scalar)) field)
                                               rest)))
                                    ((Nil) fields))))
                              (list (Nil))
                              (iota (i32->i64 (host-listing)))))))

    (define (pairs (fields (List String))) (→ (List Chosen))
      (match fields
        ((Cons path (Cons address rest))
         (Cons (new Chosen (path path) (address address)) (pairs rest)))
        (_ (Nil))))

    ))
