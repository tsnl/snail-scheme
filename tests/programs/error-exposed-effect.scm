(import
 (snail core base))

(effect Ask ((ask (Fn → I64))))

(define (entry) (→ I64) (! Ask) (ask))

(expose entry "ask")
(define (main) (→ Unit) (unit))
