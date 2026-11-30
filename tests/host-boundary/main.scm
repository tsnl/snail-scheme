(import
 (snail core base)
 (boundary value))

(legacy-mutation)

(extern note-text "snail.test" "text" (Fn String → I32 ! IO))
(extern note-bytes "snail.test" "bytes" (Fn I32 Bytes → I32 ! IO))
(extern receive-managed "snail.test" "managed" (Fn → (Result Payload String) ! IO))

;; The host holds a reference it cannot open, and hands it back.
(record State
  ((value I64)))

(record Checkpoint
  ((value State)))

(define (create) (→ Checkpoint) (new Checkpoint (value (new State (value 42)))))
(expose create "create")

(define (state (checkpoint Checkpoint)) (→ State)
  (● checkpoint value))

(define (echo (handover State)) (→ State)
  handover)

(define (value (handover State)) (→ I64)
  (● handover value))

(define (binary) (→ I32) (! IO)
  (note-bytes (note-text "λ") #u8(0 255 128 1)))

(define (empty) (→ I32) (! IO)
  (note-bytes 0 #u8()))

(define (updated) (→ I32) (! IO)
  (let ((bytes #u8(1 0)))
    (array-set! bytes 1 (ann 2 U8))
    (note-bytes 9 bytes)))

(define (discard (handover State)) (→ Unit)
  (unit))

(define (fail) (→ Unit)
  (panic "a deliberate boundary trap"))

(expose state "state")
(expose echo "echo")
(expose value "value")
(expose binary "binary")
(expose empty "empty")
(expose updated "updated")
(expose discard "discard")
(expose fail "fail")

(define (managed) (→ (Result Payload String)) (! IO)
  (receive-managed))

(define (result-number (value (Result Payload String))) (→ I32)
  (match value
    ((Ok payload) (● payload number))
    ((Err _) -1)))

(define (result-bytes (value (Result Payload String))) (→ Bytes)
  (match value
    ((Ok payload) (● payload bytes))
    ((Err _) #u8())))

(define (inspect-bytes (bytes Bytes)) (→ I32)
  (u8->i32 (array-ref bytes 2)))

(expose managed "managed")
(expose result-number "result-number")
(expose result-bytes "result-bytes")
(expose inspect-bytes "inspect-bytes")

;; An entry that writes what the host holds: the host sees the change
;; through the reference it kept.
(define (replace! (checkpoint Checkpoint) (value I64)) (→ State)
  (set! (● checkpoint value) (new State (value value)))
  (state checkpoint))
(expose replace! "replace")

;; A library's function, handed the target's clock.
(expose later "later")
