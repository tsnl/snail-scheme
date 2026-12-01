;; Cooperative tasks run on a scheduler that the host creates, passes to
;; each turn or wake, and closes. A task runs until it finishes: nothing
;; cancels one, and tasks that want to stop each other arrange it between
;; themselves, as through a channel.
;;
;; A task waits by suspending: `yield`, `sleep` and `await` stop it where
;; it is, however deep in its calls, and its scheduler keeps the rest of
;; it to run later. A function that may wait carries Suspend in its effect
;; row. The scheduler installs a fresh return token for each step.
(define-library (snail core task)
  (export
   yield sleep await ticket current-scheduler
   Scheduler make-scheduler dispatch-in!
   dispatch through-host
   tasks-turn! tasks-wake! tasks-close! tasks-running tasks-live)
  (import
   (snail core base)
   (only (snail core primitive) run-task task-context))
  (begin

    ;; ---- Waiting ----

    ;; What a task tells its scheduler when it stops to wait: for its next
    ;; turn, for a delay, or for the host's answers to tickets.
    (enum Wait
      (Yield)
      (Sleep ((delay I64)))
      (Await ((tickets (List I64)))))

    ;; The scheduler receives one fresh token for this wait.
    (define (waiting (wait Wait)) (→ Unit) (! Suspend)
      (call/cc (lambda (again) (finish-step (Stopped wait (lambda () (resume again (unit))))))))

    (define (yield) (→ Unit) (! Suspend) (waiting (Yield)))

    (define (sleep (delay I64)) (→ Unit) (! Suspend) (waiting (Sleep delay)))

    (define (await (tickets (List I64))) (→ Unit) (! Suspend) (waiting (Await tickets)))

    ;; ---- Steps ----

    ;; What running a task as far as it goes comes to: its end, or the wait
    ;; it stopped at, with the rest of it.
    (enum Step
      (Finished)
      (Stopped
       ((wait Wait)
        (next (Fn → Never ! IO Suspend)))))

    (type Run (Fn → Never ! IO Suspend))

    ;; A task that is ready, under its id.
    (record Task-Identity
      ((id I64)
       (scheduler Scheduler)
       (return (Option (Resume Step)))))

    (record Runnable
      ((owner Task-Identity)
       (next Run)))

    ;; A sleeping task, by its deadline.
    (record Pending
      ((key I64)
       (task Runnable)))

    ;; A task awaiting tickets, with those it still waits for.
    (record Waiter
      ((tickets (List I64))
       (task Runnable)))

    ;; ---- The scheduler ----

    ;; A stopped task is in exactly one list: the ready tasks, newest first;
    ;; the rest of the turn's batch; the timers, by deadline; or the
    ;; waiters. The running task is in none. Tickets and task ids count from 1 in each scheduler, and the
    ;; host addresses every wake to its own scheduler.
    (enum Scheduler (Scheduled ((state Queues))))

    (define (queues (scheduler Scheduler)) (→ Queues)
      (match scheduler ((Scheduled state) state)))

    (record Queues
      ((ready (List Runnable))
       (batch (List Runnable))
       (timers (List Pending))
       (waiters (List Waiter))
       (running I64)
       (last-task I64)
       (last-ticket I64)
       (closed Bool)))

    (define (make-scheduler) (→ Scheduler) (! IO)
      (Scheduled (new Queues
                   (ready (Nil))
                   (batch (Nil))
                   (timers (Nil))
                   (waiters (Nil))
                   (running 0)
                   (last-task 0)
                   (last-ticket 0)
                   (closed #f))))

    (define (push-ready! (scheduler Queues) (task Runnable)) (→ Unit)
      (set! (● scheduler ready) (Cons task (● scheduler ready))))

    ;; ---- The running scheduler ----

    ;; The boundary installed by run-task owns the active task. A host
    ;; callback opens another boundary, even when it interrupts this task.
    (define (active-task) (→ Task-Identity) (task-context))

    (define (current-scheduler) (→ Scheduler) (! IO) (● (active-task) scheduler))

    (define (ticket) (→ I64) (! IO)
      (let* ((scheduler (queues (current-scheduler))) (ticket (+ (● scheduler last-ticket) 1)))
        (set! (● scheduler last-ticket) ticket)
        ticket))

    ;; A task waking on a later turn completes into that turn's return
    ;; token. Its own continuation holds no host or scheduler batch frames.
    (define (finish-step (step Step)) (→ Never) (! Suspend)
      (match (● (active-task) return)
        ((Some exit) (resume exit step))
        ((None) (panic "no scheduler step is running"))))

    (define (run-step! (task Task-Identity) (run Run)) (→ Step) (! IO Suspend)
      (let ((step (run-task task
                            (lambda () (call/cc (lambda (exit)
                                                  (set! (● task return) (Some exit))
                                                  (run)))))))
        (set! (● task return) (None))
        step))

    ;; ---- Dispatching ----

    (define (start-task (work (Fn → Unit ! IO Suspend))) (→ Never) (! IO Suspend)
      (work)
      (finish-step (Finished)))

    (define (dispatch (work (Fn → Unit ! IO Suspend))) (→ Unit) (! IO)
      (dispatch-in! (current-scheduler) work)
      (unit))

    (define (dispatch-in! (owner Scheduler) (work (Fn → Unit ! IO Suspend))) (→ I64) (! IO)
      (let ((scheduler (queues owner)))
        (when (● scheduler closed)
          (panic "cannot dispatch to a closed scheduler"))
        (let ((id (+ (● scheduler last-task) 1)))
          (set! (● scheduler last-task) id)
          (push-ready! scheduler
                       (new Runnable
                         (owner (new Task-Identity (id id) (scheduler owner) (return (None))))
                         (next (lambda () (start-task work)))))
          id)))

    ;; ---- Turns ----

    ;; 0 means ready work, -1 completed, -2 waiting only on tickets, and a
    ;; positive answer is the delay until the earliest timer. A turn takes
    ;; the ready list whole, so a task readied during the turn, by yielding
    ;; or by a wake, runs in the next one, and tasks that yield to each
    ;; other cannot keep the host from its events. Waking merely queues a
    ;; task: it never invokes one synchronously.
    (define (tasks-turn! (owner Scheduler) (now I64)) (→ I64) (! IO Suspend)
      (let ((scheduler (queues owner)))
        (if (● scheduler closed) -1
            (let ((batch (reverse (● scheduler ready))))
              (when (> (● scheduler running) 0) (panic "a scheduler turn is already running"))
              (set! (● scheduler ready) (Nil))
              (run-batch! scheduler now batch)
              (set!
               (● scheduler timers)
               (wake-due! scheduler now (● scheduler timers)))
              (outlook scheduler now)))))

    ;; Once the scheduler closes, the rest of the batch is forgotten.
    (define (run-batch! (scheduler Queues) (now I64) (batch (List Runnable)))
      (→ Unit) (! IO Suspend)
      (match batch
        ((Nil) (unit))
        ((Cons (Runnable task run) rest)
         (unless (● scheduler closed)
           (set! (● scheduler batch) rest)
           (set! (● scheduler running) (● task id))
           (record! scheduler now task (run-step! task run))
           (set! (● scheduler running) 0)
           (run-batch! scheduler now (● scheduler batch))))))

    ;; A task that stops after its scheduler has closed is forgotten. A
    ;; sleeper's deadline counts from the turn it slept in.
    (define (record! (scheduler Queues) (now I64) (task Task-Identity) (step Step)) (→ Unit)
      (unless (● scheduler closed)
        (match step
          ((Finished) (unit))
          ((Stopped wait next)
           (park! scheduler now (new Runnable (owner task) (next next)) wait)))))

    ;; A stopped task goes in the one list its wait names. Awaiting no
    ;; tickets is a yield.
    (define (park! (scheduler Queues) (now I64) (task Runnable) (wait Wait)) (→ Unit)
      (match wait
        ((Yield) (push-ready! scheduler task))
        ((Await (Nil)) (push-ready! scheduler task))
        ((Sleep delay)
         (set! (● scheduler timers)
               (insert-timer (new Pending (key (+ now delay)) (task task))
                             (● scheduler timers))))
        ((Await tickets)
         (set! (● scheduler waiters)
               (Cons (new Waiter (tickets tickets) (task task)) (● scheduler waiters))))))

    (define (insert-timer (timer Pending) (timers (List Pending))) (→ (List Pending))
      (match timers
        ((Nil) (Cons timer (Nil)))
        ((Cons first rest)
         (if (< (● timer key) (● first key))
             (Cons timer (Cons first rest))
             (Cons first (insert-timer timer rest))))))

    (define (wake-due! (scheduler Queues) (now I64) (timers (List Pending)))
      (→ (List Pending))
      (match timers
        ((Nil) (Nil))
        ((Cons first rest)
         (if (<= (● first key) now)
             (begin
               (push-ready! scheduler (● first task))
               (wake-due! scheduler now rest))
             (Cons first rest)))))

    (define (outlook (scheduler Queues) (now I64)) (→ I64)
      (match (● scheduler ready)
        ((Cons _ _) 0)
        ((Nil)
         (match (● scheduler timers)
           ((Cons first _) (- (● first key) now))
           ((Nil) (if (null? (● scheduler waiters)) -1 -2))))))

    ;; ---- Waking and closing ----

    ;; A completion crosses its ticket off the waiter holding it, and a
    ;; waiter with none left is ready. A ticket no waiter holds, one woken
    ;; already or after a close, wakes nothing.
    (define (tasks-wake! (owner Scheduler) (ticket I64)) (→ Bool) (! IO)
      (let ((scheduler (queues owner)))
        (if (● scheduler closed) #f
            (match (holding ticket (● scheduler waiters))
              ((Pair (Some waiter) others)
               (let ((left (filter (lambda (held) (not (= held ticket))) (● waiter tickets))))
                 (if (null? left)
                     (begin
                       (set! (● scheduler waiters) others)
                       (push-ready! scheduler (● waiter task)))
                     (set!
                      (● scheduler waiters)
                      (Cons (Waiter-tickets-set waiter left) others))))
               #t)
              ((Pair (None) _) #f)))))

    ;; The waiter holding `ticket`, and the others.
    (define (holding (ticket I64) (waiters (List Waiter)))
      (→ (Pair (Option Waiter) (List Waiter)))
      (match waiters
        ((Nil) (Pair (None) (Nil)))
        ((Cons first rest)
         (if (member? ticket (● first tickets))
             (Pair (Some first) rest)
             (match (holding ticket rest)
               ((Pair found others) (Pair found (Cons first others))))))))

    ;; Closing is idempotent. It forgets every stopped task, which nothing
    ;; then finishes, and a late wake sees closed.
    (define (tasks-close! (owner Scheduler)) (→ Unit) (! IO)
      (let ((scheduler (queues owner)))
        (set! (● scheduler closed) #t)
        (set! (● scheduler ready) (Nil))
        (set! (● scheduler batch) (Nil))
        (set! (● scheduler timers) (Nil))
        (set! (● scheduler waiters) (Nil))))

    (define (tasks-running (owner Scheduler)) (→ I64) (! IO)
      (● (queues owner) running))

    ;; The stopped tasks, which a closed scheduler has none of. Asked while
    ;; a task runs, 0 means no other task could run before it waits again.
    (define (tasks-live (owner Scheduler)) (→ I64) (! IO)
      (let ((scheduler (queues owner)))
        (+ (+ (length (● scheduler ready)) (length (● scheduler batch)))
           (+ (length (● scheduler timers)) (length (● scheduler waiters))))))

    (expose make-scheduler "tasks:create")
    (expose tasks-turn! "tasks:turn")
    (expose tasks-wake! "tasks:wake")
    (expose tasks-close! "tasks:close")
    (expose tasks-running "tasks:running")
    (expose tasks-live "tasks:live")

    ;; ---- Waiting on the host ----

    ;; No suspension occurs between allocating a ticket and starting its
    ;; operation. Completion is delivered between turns, after await parks.
    (define (through-host (start (Fn I64 → Unit ! IO)) (finish (Fn I64 → A ! IO)))
      (→ A) (! IO Suspend)
      (∀ (A))
      (let ((id (ticket)))
        (start id)
        (await (list id))
        (finish id)))

    ))
