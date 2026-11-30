;; Give the publisher each oversized regular file's physical address. The
;; shared blob writer owns the representation, including its exact cutoff.
(import
 (snail core base)
 (snail core io)
 (snail shell blob-store)
 (snail shell json)
 (snail shell json read))

(define (field (name String) (value Json)) (→ (Pair String Json))
  (new Pair (first name) (second value)))

(define (store-file (fs Fs) (root String) (path String)) (→ (List Json))
  (match (followed-status fs path)
    ((Err why) (panic (string-append path ": " (show why))))
    ((Ok status)
     (if (<= (● status size) blob-part-size) (Nil)
         (match (store-file! fs root path (● status size) (None))
           ((Err why) (panic why))
           ((Ok digest)
            (list (Json-Object (list (field "path" (Json-String path))
                                     (field "size" (Json-Integer (● status size)))
                                     (field "sha256" (Json-String digest))
                                     (field "directory"
                                            (Json-String (blob-directory digest))))))))))))

(define (file-path (value Json)) (→ String)
  (match value ((Json-String path) path) (_ (panic "expected a file path"))))

(define (input-paths (in Input-Port)) (→ (List String))
  (match (read-line in)
    ((Some line) (match (string->json line)
                   ((Some (Json-Array paths)) (map file-path paths))
                   (_ (panic "expected an array of file paths"))))
    ((None) (panic "missing file paths"))))

(define (main (fs Fs) (in Input-Port) (out Output-Port) (args Arguments)) (→ Unit)
  (match (command-line args)
    ((Cons _ (Cons root (Nil)))
     (let ((files (concatenate (map (lambda (p) (store-file fs root p)) (input-paths in)))))
       (write-line out (json->string
                        (Json-Object (list (field "partSize" (Json-Integer blob-part-size))
                                           (field "files" (Json-Array files))))))))
    (_ (panic "expected a destination object store"))))
