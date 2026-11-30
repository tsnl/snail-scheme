;; `link-file` ties a file to the library that names it: the build ships
;; the file beside the payload instead of in it, and the program holds a
;; Resource. A task reads the bytes with `read-resource`, which waits until
;; the host has read the file. A library links files beside its own
;; source, and the program beside its own.
(import
 (snail core base)
 (snail core io)
 (only (snail core task) dispatch)
 (snail shell resource)
 (sample linked))

(define (image) (→ Resource) (link-file "data/./pixel.png"))

(define (main (resources Host-Resources) (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO)
  (dispatch
   (lambda ()
     (ok-or-panic (write-line out (greeting-text resources)))
     (let ((bytes (read-resource resources (image))))
       (ok-or-panic (write out (array-length bytes)))
       (ok-or-panic (newline out))
       (ok-or-panic (write-string out (string-join
                                       (map
                                        (lambda (index) (repr (u8->i32 (array-ref bytes index))))
                                        (iota 8))
                                       " ")))
       (ok-or-panic (newline out)))))
  (Ok (unit)))
