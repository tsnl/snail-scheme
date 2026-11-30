(import
 (snail core base)
 (snail shell gpu)
 (snail shell dom)
 (snail shell fetch)
 (only (snail shell graphics renderer) Handle))

;; A handle holds what no program reads with a field selection or changes:
;; a GPU object's, a DOM node's and a fetch stream's id, and a renderer
;; resource's state, which only `dispose!` turns into a tombstone.
(define (buffer-id (buffer Gpu-Buffer)) (→ I32)
  (● buffer id))

(define (node-of (node Node)) (→ I32)
  (● node handle))

(define (stream-of (stream Stream)) (→ I32)
  (● stream id))

(define (resource-of (h (Handle I64))) (→ I64)
  (● h id))
