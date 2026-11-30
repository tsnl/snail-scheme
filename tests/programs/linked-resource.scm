(import
 (snail core base)
 (snail core io)
 (snail core task)
 (snail shell resource))

(define (asset) (→ Resource) (link-file "linked-resource.txt"))

(define (main (resources Host-Resources) (out Standard-Output))
  (→ (Result Unit Io-Error))
  (! IO Suspend)
  (result-let* ((_ (write-line out "before"))
                (_ (let ((bytes (read-resource resources (asset))))
                     (result-let* ((_ (write out (array-length bytes)))
                                   (_ (newline out))
                                   (_ (write out (u8->i32 (array-ref bytes 0)))))
                       (newline out)))))
    (sleep 1)
    (write-line out "after")))
