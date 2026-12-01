;; The shared cooperative runtime owns queued items, wait registrations
;; and stream positions. The two endpoint types expose only their own
;; operations, and the host never holds Scheme values in a channel.
(define-library (snail runtime channel)
  (export Channel
          Sender
          Stream
          make-channel
          channel-sender
          channel-stream
          send
          close-sender
          expect-item
          stream-next
          stream-poll
          Stream-Poll
          Stream-Pending
          Stream-Item
          Stream-End
          Iterator
          unfold-iterator
          iterator-next
          iterator->stream)
  (import
   (snail core base)
   (only (snail core task) await ticket current-scheduler tasks-wake!))
  (begin

    ;; ---- Iterators ----

    ;; A step answers the item and the iterator for the remaining items.
    ;; Repeating a step on the same iterator starts at the same position.
    (enum (Iterator T)
      (Iterate ((step (Fn → (Option (Pair T (Iterator T))))))))

    (define (iterator-next (iterator (Iterator T))) (→ (Option (Pair T (Iterator T)))) (∀ (T))
      (match iterator ((Iterate step) (step))))

    (define (unfold-iterator (state S) (step (Fn S → (Option (Pair T S)))))
      (→ (Iterator T)) (∀ (S T))
      (Iterate (lambda ()
                 (match (step state)
                   ((None) (None))
                   ((Some (Pair item after)) (Some (Pair item (unfold-iterator after step))))))))

    ;; ---- Endpoints ----

    (record (Pipe T)
      ((front (List T))
       (back (List T))
       (readers (List (Fn → Unit ! IO)))
       (closed Bool)))

    (record (Position T)
      ((remaining (Option (Iterator T)))))

    (enum (Sender T) (Sending ((pipe (Pipe T)))))
    (enum (Stream T)
      (Receiving ((pipe (Pipe T))))
      (Iterating ((position (Position T)))))

    ;; An endpoint pair is an immutable value. Its constructor and the
    ;; mutable queue it connects are private to the runtime.
    (enum (Channel T)
      (Endpoints ((sender (Sender T))
                  (stream (Stream T)))))

    (define (channel-sender (channel (Channel T))) (→ (Sender T)) (∀ (T))
      (match channel ((Endpoints sender _) sender)))

    (define (channel-stream (channel (Channel T))) (→ (Stream T)) (∀ (T))
      (match channel ((Endpoints _ stream) stream)))

    (enum (Stream-Poll T)
      (Stream-Item ((item T)))
      (Stream-Pending)
      (Stream-End))

    (define (make-channel) (→ (Channel T)) (! IO) (∀ (T))
      (let ((pipe (new Pipe (front (Nil)) (back (Nil)) (readers (Nil)) (closed #f))))
        (Endpoints (Sending pipe) (Receiving pipe))))

    (define (iterator->stream (iterator (Iterator T))) (→ (Stream T)) (! IO) (∀ (T))
      (Iterating (new Position (remaining (Some iterator)))))

    ;; ---- Sending ----

    ;; Items belong to the queue until consumed. A stale wake after a
    ;; scheduler closes cannot take an item away from another reader.
    (define (wake-readers! (pipe (Pipe T))) (→ Unit) (! IO) (∀ (T))
      (let ((readers (reverse (● pipe readers))))
        (set! (● pipe readers) (Nil))
        (for-each (lambda (wake) (wake)) readers)))

    (define (send (sender (Sender T)) (item T)) (→ (Result Unit String)) (! IO) (∀ (T))
      (match sender
        ((Sending pipe)
         (if (● pipe closed) (Err "the channel is closed")
             (begin (set! (● pipe back) (Cons item (● pipe back)))
                    (wake-readers! pipe)
                    (Ok (unit)))))))

    (define (close-sender (sender (Sender T))) (→ Unit) (! IO) (∀ (T))
      (match sender
        ((Sending pipe)
         (set! (● pipe closed) #t)
         (wake-readers! pipe))))

    ;; ---- Reading ----

    (define (poll-pipe! (pipe (Pipe T))) (→ (Stream-Poll T)) (! IO) (∀ (T))
      (match (● pipe front)
        ((Cons item rest) (set! (● pipe front) rest) (Stream-Item item))
        ((Nil)
         (match (● pipe back)
           ((Nil) (if (● pipe closed) (Stream-End) (Stream-Pending)))
           (items (set! (● pipe front) (reverse items))
                  (set! (● pipe back) (Nil))
                  (poll-pipe! pipe))))))

    (define (read-iterator! (position (Position T))) (→ (Option T)) (! IO) (∀ (T))
      (match (● position remaining)
        ((None) (None))
        ((Some iterator)
         (match (iterator-next iterator)
           ((None) (set! (● position remaining) (None)) (None))
           ((Some (Pair item rest))
            (set! (● position remaining) (Some rest)) (Some item))))))

    (define (stream-poll (stream (Stream T))) (→ (Stream-Poll T)) (! IO) (∀ (T))
      (match stream
        ((Receiving pipe) (poll-pipe! pipe))
        ((Iterating position) (match (read-iterator! position)
                                ((Some item) (Stream-Item item))
                                ((None) (Stream-End))))))

    ;; A task cannot be preempted between observing an empty channel and
    ;; registering its ticket. Wakeups schedule it for a later turn.
    (define (wait-for-item! (pipe (Pipe T))) (→ Unit) (! IO Suspend) (∀ (T))
      (let ((id (ticket)) (scheduler (current-scheduler)))
        (set! (● pipe readers)
              (Cons (lambda () (tasks-wake! scheduler id) (unit)) (● pipe readers)))
        (await (list id))))

    (define (read-pipe! (pipe (Pipe T))) (→ (Option T)) (! IO Suspend) (∀ (T))
      (match (poll-pipe! pipe)
        ((Stream-Item item) (Some item))
        ((Stream-End) (None))
        ((Stream-Pending) (wait-for-item! pipe) (read-pipe! pipe))))

    (define (stream-next (stream (Stream T))) (→ (Option T)) (! IO Suspend) (∀ (T))
      (match stream
        ((Receiving pipe) (read-pipe! pipe))
        ((Iterating position) (read-iterator! position))))

    (define (expect-item (stream (Stream T))) (→ T) (! IO Suspend) (∀ (T))
      (match (stream-next stream)
        ((Some item) item)
        ((None) (panic "stream ended before an expected item"))))))
