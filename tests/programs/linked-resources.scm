;; `read-resources` reads several linked files together: it starts every
;; read, waits once for all of them, and answers the bytes in the order
;; asked. The same file asked for twice is one read on the host, under
;; two tickets, which complete together.
(import
 (snail core base)
 (snail core io)
 (snail core table)
 (snail shell static-resource)
 (snail shell static-resource serve)
 (only (snail shell http) header-values)
 (snail core task)
 (snail shell resource))

(define (text) (→ Resource) (link-file "linked-resource.txt"))

(define (image) (→ Resource) (link-file "data/pixel.png"))

;; A store that reads nothing: it logs the file it was asked for, reports one
;; byte of progress, and answers two bytes.
(record Logged-Store
  ((out Standard-Output)))

(instance (Static-Resources Logged-Store)
  (define (read-static-file (store Logged-Store)
                            (catalog String)
                            (file Static-File)
                            (progress (Fn I64 → Unit ! IO Suspend)))
    (→ (Result Static-Body String)) (! IO Suspend)
    (ok-or-panic (write-line (● store out) (string-append "read " (● file name))))
    (progress 1)
    (Ok (new Static-Body (bytes (make-array 2 (i32->u8 7))) (cached #f)))))

(define (alias-progress (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let* ((file (lambda (name) (new Static-File (name name) (digest (make-string 64 #\a)) (size 2))))
         (store (Logged-Store out)))
    (match (acquire-files store "resources.json" (list (file "first") (file "alias"))
                          (lambda (p)
                            (ok-or-panic (write-line out (string-append (repr (● p downloaded)) "/"
                                                                        (repr (● p total)))))))
      ((Err why) (panic why) (Ok (unit)))
      ((Ok files) (write-line out (string-append (repr (table-count files)) " names"))))))

(define (serve-parts (resources Host-Resources) (out Standard-Output))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  (let* ((digest (make-string 64 #\a))
         (tail (list "aa" digest))
         (old (append (list "store" "chunks") tail))
         (current (append (list "store" "chunks" "26214400") tail))
         (paths (list (append old (list "1")) (append current (list "1"))
                      (append current (list "01")) (append old (list "-1"))
                      (append current (list "one"))
                      (list "store" "chunks" "25000001" "aa" digest "1")))
         (files (map (lambda (p) (Pair (string-join p "/") (text))) paths))
         (serve (static-resource-service resources files)))
    (result-for-each (lambda (p)
                       (match (serve "GET" p)
                         ((Some r)
                          (write-line out
                                      (list-ref (header-values (● r headers) "cache-control") 0)))
                         ((None) (write-line out "no part"))))
                     paths)))

(define (main (resources Host-Resources) (out Standard-Output))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  (result-let* ((_ (result-for-each (lambda (bytes)
                                      (write-line out (string-append (repr (array-length bytes))
                                                                     " bytes, starting "
                                                                     (repr (u8->i32
                                                                            (array-ref bytes 0))))))
                                    (read-resources resources (list (text) (text) (image)))))
                (_ (alias-progress out)))
    (serve-parts resources out)))
