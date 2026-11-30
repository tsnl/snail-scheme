(import
 (snail core base)
 (only (snail shell fetch page) Page-Fetch)
 (snail shell ui page)
 (notes application)
 (only (snail shell dom) Dom)

 (only (snail shell page) Host-Events Host-Storage))

(define (main (dom Dom) (fetch Page-Fetch) (events Host-Events) (storage Host-Storage)) (→ Unit)
  (run-interface dom fetch events storage (notes))
  (unit))
