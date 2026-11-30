(import
 (snail core base)
 (only (snail shell fetch page) Page-Fetch)
 (requests application)
 (only (snail shell dom) Dom)

 (only (snail shell page) Host-Events Host-Storage))

(define (main (dom Dom) (fetch Page-Fetch) (events Host-Events) (storage Host-Storage)) (→ Unit)
  (run-requests dom fetch events storage)
  (unit))
