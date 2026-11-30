(import
 (snail core base)
 (snail core io))

(legacy-mutation)

;; ANCHOR: literals
;; `(array item ...)` is an array of its items, each of the element type
;; its place gives. A table defined at the top level is built once, on its
;; first read, and every read shares it.
(define powers (→ (Array I32)) (array 1 10 100 1000))

(define (bytes) (→ Bytes) (array 0 1 127 255))

(define (none) (→ (Array String)) (array))
;; ANCHOR_END: literals

(define (numbers (items (Array T)) (text (Fn T → String))) (→ String)
  (∀ (T))
  (string-join (map text (array->list items)) " "))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (numbers powers repr)))
                (_ (write-line out (numbers (bytes) repr)))
                (_ (write-line out (repr (array-length (none)))))
                (_ (write-line out (numbers (array "a" "b") (lambda (text) text)))))
    (array-set! powers 0 7)
    (write-line out (repr (array-ref powers 0)))))
