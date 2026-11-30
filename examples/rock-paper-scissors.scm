;; Play with ./snail-scheme run --target node examples/rock-paper-scissors.scm
(import
 (snail core base)
 (snail core io)
 (snail shell random))

(enum Action
  (Rock)
  (Paper)
  (Scissors))

(enum Outcome
  (Win)
  (Tie)
  (Loss))

(define (action-name (action Action)) (→ String)
  (match action
    ((Rock) "Rock")
    ((Paper) "Paper")
    ((Scissors) "Scissors")))

(define (string->action (text String)) (→ (Option Action))
  (match (string->list text)
    ((Nil) (None))
    ((Cons first _)
     (case first
       ((#\r #\R) (Some (Rock)))
       ((#\p #\P) (Some (Paper)))
       ((#\s #\S) (Some (Scissors)))
       (else (None))))))

(define (random-action (rng Random)) (→ Action)
  (case (modulo (random-value rng) 3)
    ((0) (Rock))
    ((1) (Paper))
    (else (Scissors))))

(define (compute-outcome (player-action Action) (computer-action Action)) (→ Outcome)
  (match (Pair player-action computer-action)
    ((Pair (Rock) (Scissors)) (Win))
    ((Pair (Paper) (Rock)) (Win))
    ((Pair (Scissors) (Paper)) (Win))
    ((Pair (Rock) (Rock)) (Tie))
    ((Pair (Paper) (Paper)) (Tie))
    ((Pair (Scissors) (Scissors)) (Tie))
    (_ (Loss))))

(define (outcome->string (outcome Outcome)) (→ String)
  (match outcome
    ((Win) "You won")
    ((Tie) "You tied")
    ((Loss) "You lost")))

(define (read-action (in (Buffered-Reader Standard-Input)) (out Standard-Output))
  (→ (Result (Option Action) Io-Error)) (! IO Suspend)
  (let loop ((attempt 1))
    (result-let* ((_ (write-string out (string-append "["
                                                      (repr attempt)
                                                      "] Choose: rock (r), paper (p), or scissors (s): ")))
                  (line (read-line! in)))
      (match line
        ((None) (Ok (None)))
        ((Some text)
         (match (string->action text)
           ((Some action) (Ok (Some action)))
           ((None)
            (result-let* ((_ (write-line out "Invalid choice, try again")))
              (loop (+ attempt 1))))))))))

(define (report-turn (out Standard-Output) (player Action) (computer Action))
  (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (write-line out (string-append "You chose: " (action-name player))))
                (_ (write-line out (string-append "Computer chose: " (action-name computer)))))
    (write-line out
                (string-append "Outcome: " (outcome->string (compute-outcome player computer))))))

(define (main (in Standard-Input) (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (let ((lines (buffered-reader in)))
    (let loop ((game 1)
               (rng (make-random 42)))
      (result-let* ((_ (write-line out (string-append "Game " (repr game))))
                    (action (read-action lines out)))
        (match action
          ((None) (Ok (unit)))
          ((Some player)
           (result-let* ((_ (report-turn out player (random-action rng))))
             (loop (+ game 1) (random-next rng)))))))))
