;; A host may keep a snapshot and subscribe to its replacements separately.
(import
 (snail core base)
 (snail runtime channel))

(record Snapshot
  ((value I64)))

(define (initial) (→ Snapshot) (Snapshot 42))
(define (snapshot-value (snapshot Snapshot)) (→ I64) (● snapshot value))
(define (updates) (→ (Channel Snapshot)) (! IO) (make-channel))
(define (writer (feed (Channel Snapshot))) (→ (Sender Snapshot)) (channel-sender feed))
(define (changes (feed (Channel Snapshot))) (→ (Stream Snapshot)) (channel-stream feed))
(define (publish (out (Sender Snapshot)) (old Snapshot) (value I64)) (→ Snapshot) (! IO)
  (let ((next (Snapshot-value-set old value)))
    (ok-or-panic (send out next))
    next))
(define (take-update (stream (Stream Snapshot))) (→ Snapshot) (! IO)
  (match (stream-poll stream)
    ((Stream-Item value) value)
    (_ (panic "expected a published snapshot"))))

(expose initial "initial")
(expose snapshot-value "value")
(expose updates "updates")
(expose writer "writer")
(expose changes "changes")
(expose publish "publish")
(expose take-update "take-update")
