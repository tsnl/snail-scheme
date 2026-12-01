;; `unmarked-writers` reports each top-level function that writes what it
;; is handed under a name without a `!`: by assigning a field of a
;; parameter, at any depth, or by storing into an array, a `Ref` or a
;; `Mut-Array` one holds, in its own body or a closure it makes. It reports nothing for a function named
;; with one, for a write to something the function made, for a name a
;; `let` or a pattern binds again, or for a write another function makes.
(import
 (snail core base)
 (snail core io)
 (only (snail shell compiler read) diagnostic->string)
 (snail shell format))

(define (source) (→ String)
  (string-join
   (list "(define-library (sample)"
         "  (export bump)"
         "  (begin"
         "    (define (bump (cell Cell)) (→ Unit) (set! (● cell count) 1))"
         "    (define (bump! (cell Cell)) (→ Unit) (set! (● cell count) 1))"
         "    (define (fresh) (→ Cell) (let ((cell (Cell 0))) (set! (● cell count) 1) cell))"
         "    (define (again (cell Cell)) (→ Cell) (let ((cell (Cell 0))) (set! (● cell count) 1) cell))"
         "    (define (fill (bytes Bytes)) (→ Unit) (array-set! bytes 0 (i32->u8 1)))"
         "    (define (deep (holder Holder)) (→ Unit) (set! (● holder cell count) 2))"
         "    (define (through (cell Cell)) (→ Unit) (bump! cell))"
         "    (define (matched (cell (Option Cell))) (→ Unit)"
         "      (match cell ((Some cell) (set! (● cell count) 3)) ((None) (unit))))"
         "    (define (later (cell Cell)) (→ (Fn → Unit)) (lambda () (set! (● cell count) 4)))"
         "    (define (store (cell (Ref I64))) (→ Unit) (! Mut) (ref-set! cell 1))"
         "    (define (poke (cells (Mut-Array U8))) (→ Unit) (! Mut) (mut-array-set! cells 0 (i32->u8 1)))"
         "    (define (move (to (Mut-Array U8)) (from (Mut-Array U8))) (→ Unit) (! Mut) (mut-array-copy! to 0 from 0 1))"
         "    (define (made) (→ (Ref I64)) (! Mut) (let ((cell (make-ref 0))) (ref-set! cell 1) cell))"
         "    (define (copied (bytes Bytes) (from Bytes)) (→ Bytes)"
         "      (let ((out (make-array 4 (i32->u8 0)))) (array-copy! out 0 from 0 4) out))))")
   "\n"))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (result-for-each (lambda (found) (write-line out (diagnostic->string found)))
                                    (unmarked-writers (source) "sample.sld")))
                (_ (write-line out
                               (string-append "unread: "
                                              (repr
                                               (length (unmarked-writers "(define (f" "x")))))))
    (write-line out
                (string-append "script: "
                               (repr (length (unmarked-writers
                                              "(define (poke (c Cell)) (→ Unit) (set! (● c n) 1))"
                                              "x.scm")))))))
