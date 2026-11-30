(import
 (snail core base)
 (snail shell gpu)
 (snail shell dom)
 (snail shell fetch))

;; A host handle holds an id no program reads with a field selection or
;; changes: a GPU object's, a DOM node's and a fetch stream's.
(define (buffer-id (buffer Gpu-Buffer)) (→ I32)
  (● buffer id))

(define (node-of (node Node)) (→ I32)
  (● node handle))

(define (stream-of (stream Stream)) (→ I32)
  (● stream id))
