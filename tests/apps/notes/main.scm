(import
 (snail core base)
 (only (snail shell dom page) Page-Dom)
 (only (snail shell fetch page) Page-Fetch)
 (snail shell ui page)
 (notes application)


 (only (snail shell page) Host-Events Host-Storage))

(define (main (dom Page-Dom) (fetch Page-Fetch) (events Host-Events) (storage Host-Storage))
  (→ Unit) (! IO Suspend)
  (run-interface dom fetch events storage (notes))
  (unit))
