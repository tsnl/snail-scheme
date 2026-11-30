(import
 (snail core base)
 (snail core io)
 (sample representation))


(define (line (out Standard-Output) (value T)) (→ (Result Unit Io-Error))
  (∀ (T))
  (⊨ (Repr T))
  (result-let* ((_ (write out value)))
    (newline out)))

(enum Action
  (Rock)
  (Paper)
  (Scissors)
  (deriving Repr))

(instance (Show Action)
  (define (show (action Action)) (→ String)

    (match action
      ((Rock) "rock")
      ((Paper) "paper")
      ((Scissors) "scissors"))))

(enum (Tree T)
  (Leaf)
  (Node ((left (Tree T))
         (value T)
         (right (Tree T))))
  (deriving Repr))

(record Secret
  ((text String)))

(record (Batch T)
  ((items (Array T)))
  (deriving Repr))

(instance (Repr Secret)
  (define (repr (secret Secret)) (→ String)
    "#<secret>"))

;; A representation is pure, and write uses the active output-port handler.
(define (represented) (→ String) (repr (Some "pure")))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (result-let* ((_ (line out ""))
                (_ (line out "quote: \"; slash: \\; line:\nreturn:\rtab:\tλ😀"))
                (_ (line out #\space))
                (_ (line out #\newline))
                (_ (line out #\tab))
                (_ (line out #\λ))
                (_ (line out (unit)))
                (_ (line out (list #t #f)))
                (_ (line out -9223372036854775808))
                (_ (line out (ann -42 I32)))
                (_ (line out (ann 255 U8)))
                (_ (line out 1.5))
                (_ (line out (ann 2.5 F32)))
                (_ (line out (ann (Nil) (List String))))
                (_ (line out (ann (None) (Option String))))
                (_ (line out (Some "a\nb")))
                (_ (line out (list (Some "hello") (None))))
                (_ (line out (ann (Ok "success") (Result String I64))))
                (_ (line out (ann (Err "failure") (Result I64 String))))
                (_ (line out (new Pair (first "key") (second (Some "value")))))
                (_ (line out (list->array (list "a" "b\tc"))))
                (_ (line out (list->array (ann (Nil) (List String)))))
                (_ (line out (Rock)))
                (_ (display out (Rock)))
                (_ (newline out))
                (_ (line out (Node (ann (Leaf) (Tree String)) "root" (Node (Leaf) "child" (Leaf)))))
                (_ (line out (new Envelope (name "parcel") (contents (list "a" "b")))))
                (_ (line out (new Batch (items (list->array (list "one" "two"))))))
                (_ (line out (new Secret (text "private"))))
                (_ (write-line out (represented)))
                (_ (let ((output (byte-writer)))
                     (result-let* ((_ (write output (Some "captured"))))
                       (write-line out (written-text output))))))
    (Ok (unit))))
