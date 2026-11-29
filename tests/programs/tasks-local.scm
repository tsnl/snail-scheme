(import
 (snail core base)
 (snail core io)
 (snail shell task))

(record Task-Value
  ((value I64)))

(define (main (out Output-Port)) (→ Unit)

  (let ((cell (new Task-Value (value 0))))
    (dispatch
     (lambda ()
       (set! (● cell value) 42)
       (yield)
       (display out (● cell value))
       (newline out))))
  (unit))
