(import
 (snail core base)
 (snail core io))

;; A port is a value of a type that reads or writes bytes, as `Read-Port`
;; and `Write-Port` say: a program makes its own by giving a type of its
;; own an instance, and gives it to the code that reads or writes.

;; ANCHOR: ports
;; A port over another one, which brackets each write.
(record (Bracketed P)
  ((inner P)))

(instance (Write-Port (Bracketed P))
  (⊨ (Write-Port P))
  (define (write-all (port (Bracketed P)) (bytes Bytes)) (→ (Result Unit Io-Error)) (! IO Suspend)
    (result-let* ((_ (write-string (● port inner) "["))
                  (_ (write-all (● port inner) bytes)))
      (write-string (● port inner) "]"))))

;; A port that reads nothing and keeps nothing.
(record Silent
  ())

(instance (Write-Port Silent)
  (define (write-all (port Silent) (bytes Bytes)) (→ (Result Unit Io-Error))
    (Ok (unit))))

(instance (Read-Port Silent)
  (define (read-some (port Silent) (maximum I64)) (→ (Result (Option Bytes) Io-Error))
    (Ok (None))))

;; What `action` writes, kept by a `Byte-Writer`.
(define (capture (action (Fn Byte-Writer → (Result Unit Io-Error) ! IO Suspend)))
  (→ String)
  (! IO Suspend)
  (let ((writer (byte-writer)))
    (ok-or-panic (action writer))
    (written-text writer)))

;; Lines of a text, read through a `Buffered-Reader` over its bytes.
(define (lines-of (text String)) (→ (Buffered-Reader Byte-Reader)) (! IO)
  (buffered-reader (byte-reader (string->utf8 text))))
;; ANCHOR_END: ports

(define (line (out Standard-Output) (value T)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (∀ (T))
  (⊨ (Repr T))
  (result-let* ((_ (write out value)))
    (newline out)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((in (lines-of "aλ😀\n\nlast")) (silent (new Silent)))
    (result-let* ((first (read-line! in))
                  (empty (read-line! in))
                  (last (read-line! in))
                  (after (read-line! in))
                  (_ (line out first))
                  (_ (line out empty))
                  (_ (line out last))
                  (_ (line out after))
                  ;; Each reader keeps its own place, and reading writes nothing.
                  (inner (read-line! (lines-of "inner")))
                  (_ (line out inner))
                  ;; A port's bytes may end inside a scalar; a line is whole.
                  (_ (line out (ok-or-panic (read-exactly! (lines-of "λx") 3))))
                  ;; Captured output goes to its own port, and the outer one is
                  ;; still there.
                  (_ (write-line out
                                 (capture (lambda (outer)
                                            (result-let* ((_ (write-string outer "before:"))
                                                          (_ (write outer (Some "inner"))))
                                              (write-string outer ":after"))))))
                  ;; A port made over another writes through it.
                  (_ (write-line out
                                 (capture (lambda (outer)
                                            (write (new Bracketed (inner outer)) "forwarded")))))
                  ;; Ports that read nothing and keep nothing touch no stream.
                  (_ (write silent "discarded"))
                  (nothing (read-some silent 16)))
      (line out nothing))))
