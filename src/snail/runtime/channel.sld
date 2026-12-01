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
          generator
          next
          collect)
  (import
   (snail core base)
   (only (snail core forms) %Bindings)
   (only (snail core primitive) generator-scope start-producer attach-producer check-yield)
   (only (snail core task) await ticket current-scheduler tasks-wake!))
  (begin

    ;; ---- Generators ----

    (enum (Pull T)
      (Fresh)
      (Pulling ((caller (Resume (Option T)))))
      (At-Yield ((producer (Resume Unit))))
      (Ended))

    (record (Position T)
      ((pull (Pull T))
       (scope %Bindings)))

    (define (return-to-pull (position (Position T))) (→ (Resume (Option T))) (∀ (T))
      (match (● position pull)
        ((Pulling caller) caller)
        (_ (panic "generator has no outstanding pull"))))

    (define (give! (position (Position T)) (item T)) (→ Unit) (! Suspend) (∀ (T))
      (let ((caller (return-to-pull position)))
        (check-yield (● position scope) caller)
        (call/cc (lambda (producer)
                   (set! (● position pull) (At-Yield producer))
                   (resume caller (Some item))))))

    (define (end! (position (Position T))) (→ Never) (! Suspend) (∀ (T))
      (let ((caller (return-to-pull position)))
        (set! (● position pull) (Ended))
        (resume caller (None))))

    ;; Construction does no producer work. Each outstanding pull owns a
    ;; single return token. A wait parks that pull with the running task.
    (define (generator (produce (Fn (Fn T → Unit ! Suspend) → Unit ! E)))
      (→ (Fn → (Option T) ! IO Suspend E)) (! IO) (∀ (T E))
      (let ((position (new Position (pull (Fresh)) (scope (generator-scope)))))
        (lambda ()
          (match (● position pull)
            ((Ended) (None))
            ((Pulling _) (panic "generator already has an outstanding pull"))
            ((Fresh)
             (call/cc (lambda (caller)
                        (set! (● position pull) (Pulling caller))
                        (start-producer (● position scope))
                        (produce (lambda (item) (give! position item)))
                        (end! position))))
            ((At-Yield producer)
             (call/cc (lambda (caller)
                        (attach-producer (● position scope) producer)
                        (set! (● position pull) (Pulling caller))
                        (resume producer (unit)))))))))

    (define (next (pull (Fn → (Option T) ! E))) (→ (Option T)) (! E) (∀ (T E))
      (pull))

    (define (collect (pull (Fn → (Option T) ! E))) (→ (List T)) (! E) (∀ (T E))
      (let loop ((items (Nil)))
        (match (next pull)
          ((None) (reverse items))
          ((Some item) (loop (Cons item items))))))

    ;; ---- Endpoints ----

    (record (Pipe T)
      ((front (List T))
       (back (List T))
       (readers (List (Fn → Unit ! IO)))
       (closed Bool)))

    (enum (Sender T) (Sending ((pipe (Pipe T)))))
    (enum (Stream T) (Receiving ((pipe (Pipe T)))))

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

    (define (stream-poll (stream (Stream T))) (→ (Stream-Poll T)) (! IO) (∀ (T))
      (match stream ((Receiving pipe) (poll-pipe! pipe))))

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
      (match stream ((Receiving pipe) (read-pipe! pipe))))

    (define (expect-item (stream (Stream T))) (→ T) (! IO Suspend) (∀ (T))
      (match (stream-next stream)
        ((Some item) item)
        ((None) (panic "stream ended before an expected item"))))))
