(import
 (snail core base)
 (snail core io))

;; A port of the host's holds nothing a program can take: a standard
;; stream holds no Host, and a file's stream is not a number a program
;; reads. Neither type's case is exported, so no program makes one.
(define (host-of (out Standard-Output)) (→ Host)
  (● out host))

(define (stream-of (file File-Output)) (→ I32)
  (● file stream))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (write-line out "not reached"))
