;; A publisher serves resources.json and immutable objects beside it. The
;; application chooses which named files to acquire and owns its loading UI.
(define-library (snail shell static-resource)
  (export Static-File
          Static-Body
          Static-Resources
          read-static-file
          Static-Progress
          resource-digest?
          fetch-catalog
          acquire-files)
  (import
   (snail core base)
   (only (snail shell compiler digest) blob-digest?)
   (snail core table)
   (snail shell fetch)
   (snail shell json))
  (begin

    ;; ---- The published catalog ----

    (record Static-File
      ((name String)
       (digest String)
       (size I64)))

    (define (resource-digest? (text String)) (→ Bool)
      (blob-digest? text))

    (define (catalog-entry (name String) (value Json)) (→ (Result Static-File String))
      (match (list (json-member value "sha256") (json-member value "size"))
        ((Cons (Some (Json-String digest)) (Cons (Some (Json-Integer size)) (Nil)))
         (if (and (resource-digest? digest) (>= size 0) (<= size 2147483647))
             (Ok (new Static-File (name name) (digest digest) (size size)))
             (Err (string-append "invalid digest or byte length for " name))))
        (_ (Err (string-append "missing digest or byte length for " name)))))

    (define (catalog-files (members (List (Pair String Json))))
      (→ (Result (List Static-File) String))
      (let loop ((left members) (files (Nil)) (names (empty-table)) (sizes (empty-table)))
        (match left
          ((Nil) (Ok (reverse files)))
          ((Cons (Pair name value) rest)
           (match (catalog-entry name value)
             ((Err why) (Err why))
             ((Ok file)
              (cond ((table-contains? names name) (Err (string-append "duplicate resource " name)))
                    ((match (table-ref sizes (● file digest))
                       ((Some size) (not (= size (● file size)))) ((None) #f))
                     (Err (string-append "conflicting byte lengths for " name)))
                    (else (loop rest (Cons file files) (table-set names name #t)
                                (table-set sizes (● file digest) (● file size)))))))))))

    (define (fetch-catalog (fetch F) (url String))
      (→ (Result (List Static-File) String)) (! IO Suspend)
      (∀ (F))
      (⊨ (Fetch F))
      (match (fetch-request fetch "GET" url (Nil) "")
        ((Err why) (Err why))
        ((Ok reply)
         (if (and (>= (● reply status) 200) (< (● reply status) 300))
             (match (string->json (● reply body))
               ((Some (Json-Object members)) (catalog-files members))
               (_ (Err (string-append "invalid static resource catalog at " url))))
             (Err (string-append "HTTP " (repr (● reply status)) " fetching " url))))))

    ;; ---- Acquiring files ----

    (record Static-Body
      ((bytes Bytes)
       (cached Bool)))

    ;; read-static-file receives the catalog URL, a file, and the count of decoded body
    ;; bytes received so far. Its result has passed the size and digest checks.
    (typeclass (Static-Resources S)
      (declare (read-static-file (store S)
                                 (catalog String)
                                 (file Static-File)
                                 (progress (Fn I64 → Unit ! IO Suspend)))
        (→ (Result Static-Body String)) (! IO Suspend)))

    (record Static-Progress
      ((downloaded I64)
       (cached I64)
       (total I64)))

    ;; Keep request order. Two names for one digest share both its transfer and
    ;; its byte array. Large catalogs can contain thousands of such aliases.
    (define (distinct-files (files (List Static-File))) (→ (List Static-File))
      (let loop ((left files) (seen (empty-table)) (kept (Nil)))
        (match left
          ((Nil) (reverse kept))
          ((Cons file rest)
           (let ((digest (● file digest)))
             (if (table-contains? seen digest) (loop rest seen kept)
                 (loop rest (table-set seen digest #t) (Cons file kept))))))))

    (define (named-bytes (files (List Static-File)) (objects (Table Bytes))) (→ (Table Bytes))
      (fold-left (lambda (by-name f)
                   (match (table-ref objects (● f digest))
                     ((Some bytes) (table-set by-name (● f name) bytes))
                     ((None) (panic "acquired object missing"))))
                 (empty-table) files))

    (define (acquire-files (store S) (catalog String) (files (List Static-File))
                           (progress (Fn Static-Progress → Unit ! IO Suspend)))
      (→ (Result (Table Bytes) String)) (! IO Suspend) (∀ (S)) (⊨ (Static-Resources S))
      (let* ((unique (distinct-files files))
             (total (fold-left (lambda (n f) (+ n (● f size))) 0 unique))
             (report (lambda (net local)
                       (progress
                        (new Static-Progress (downloaded net) (cached local) (total total))))))
        (report 0 0)
        (let loop ((left unique) (objects (empty-table)) (net 0) (local 0))
          (match left
            ((Nil) (Ok (named-bytes files objects)))
            ((Cons file rest)
             (match (read-static-file store catalog file (lambda (n) (report (+ net n) local)))
               ((Err why) (Err (string-append (● file name) ": " why)))
               ((Ok body)
                (let ((n (+ net (if (● body cached) 0 (● file size))))
                      (c (+ local (if (● body cached) (● file size) 0))))
                  (report n c)
                  (loop rest (table-set objects (● file digest) (● body bytes)) n c)))))))))))
