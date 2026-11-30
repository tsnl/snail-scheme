(import
 (snail core base)
 (only (snail shell dom page) Page-Dom)
 (only (snail shell fetch page) Page-Fetch)
 (requests application)


 (only (snail shell page) Host-Events Host-Storage))

(define (main (dom Page-Dom) (fetch Page-Fetch) (events Host-Events) (storage Host-Storage))
  (→ Unit) (! IO Suspend)
  (run-requests dom fetch events storage)
  (unit))
