# Task operations

`(snail core task)` defines tasks and the scheduler that runs them, both
in `snail-scheme`:

| Operation | Meaning |
| --- | --- |
| `(dispatch work)` | Run a thunk as an independent local task. |
| `(yield)` | Let every other ready task run first. |
| `(sleep milliseconds)` | Wait for an `I64` number of milliseconds. |
| `(ticket)` | A fresh `I64` ticket, naming one wait. |
| `(await tickets)` | Wait until every ticket in the list is woken. |
| `(tasks-wake! scheduler ticket)` | Cross the ticket off the task waiting on it, readying the task once none is left; a stale ticket does nothing. |
| `(tasks-close! scheduler)` | Forget every queued, sleeping and waiting task; none runs again. |
| `(through-host start finish)` | Wait on a host operation by ticket ([below](#waiting-on-the-host)). |

```scheme
(import
 (snail core base)
 (snail core io)
 (snail core task))

(define (main (out Standard-Output)) (→ Unit)
  (dispatch
   (lambda ()
     (yield)
     (ok-or-panic (write-line out "the child finishes after main returns")))))
```

A task waits by [suspending](../snail-scheme/suspension.md): `yield`,
`sleep` and `await` stop it where it is, however deep in its calls, and
the scheduler keeps the rest of it. Waiting needs no capability. The `Suspend` effect is checked even when
a task waits through a callback.

The host creates one explicit `Scheduler` for a program and passes it to
the program's `main` export, turns, wakes and closure. That export is the
entry's start, which calls its target library's `start` with the scheduler
and a thunk that calls the root `main` with its capabilities, so `main`
runs as the scheduler's first task and may
yield, sleep or await like any other task. A child starts when
the parent yields or returns. Every task runs until it finishes: nothing
cancels one. Tasks that should stop early agree on it between themselves,
for example by closing a channel. A trap
fails the run. The host reports it and closes the
scheduler, which forgets its queued work; Wasm traps do not unwind, so
nothing more runs in the trapping frame.
Whole-program and separately linked builds use this same explicit scheduler.
Libraries have no runtime initializers.

The operations are not actors: there are no request/reply protocols or
supervisors. A task's id names it to the host, which reports a trap under
it, and to an application, whose loop is a task ([applications](../snail-scheme/applications.md#task-lifetime)).

## How a task runs

A task is a function that runs one step of it. Its first step runs the
work under a `with-prompt` of the prompt every wait suspends to, `waiting`,
whose handler does not resume: it answers a `Step` holding the rest of the
task, to run when the wait is over.

```scheme
(enum Wait
  (Yield)
  (Sleep ((delay I64)))
  (Await ((tickets (List I64)))))

(define waiting (→ (Prompt Wait Unit)) (make-prompt))

(define (start-task (work (Fn → Unit))) (→ Step)
  (with-prompt waiting
               (lambda ()
                 (work)
                 (Finished))
               (lambda (wait resume) (Stopped wait (lambda () (resume (unit)))))))

(enum Step
  (Finished)
  (Stopped ((wait Wait) (next (Fn → Step)))))
```

The scheduler keeps every task that is not running in exactly one list:
the ready tasks, the timers, sorted by deadline, or the waiters, by
ticket. A turn takes the ready list whole and runs those tasks, so tasks
that yield to each other cannot keep the host from its events, files
each step where it says, then readies the sleepers whose deadline has
passed. `tests/programs/tasks.scm` shows the order: yields interleave,
sleepers with one deadline wake in the order they slept.

A task holds what it uses in its closures, so a child keeps the
capabilities its parent handed it after the parent returns, and at every
resumption. A waiting task holds no stack. Its `with-prompt` returned when
it waited, through each frame of the work, which saved the rest of itself
in the resumption ([resuming](../snail-scheme/suspension.md#resuming)).

A task asks for tickets and dispatches children without being handed its
scheduler: a turn notes the scheduler it runs each step for, and `ticket`,
`dispatch` and a channel reader read that. It is the library's one piece
of state outside a scheduler, set and restored around each step.

## Scheduling

The policy is cooperative first-in, first-out, with no priorities:

- `dispatch` adds a new task to the ready list. A turn begins by
  taking the whole list, leaving an empty one, and runs what it took in
  the order it became ready; a task that yields joins the new list, so it
  runs again only in the next turn. Tasks that yield to each other
  therefore cannot keep the host from its events.
- `sleep` moves the task to the timers, kept sorted by deadline, a new
  timer after every timer due no later, so sleepers with one deadline wake
  in the order they slept. After the ready tasks have run, every timer
  whose deadline has passed joins the ready list, in deadline order.
- `await` parks the task among the waiters, holding its tickets. When a
  host operation settles, the host calls `wake` with its ticket, which
  crosses it off; a waiter with none left moves to the ready list. A
  ticket nothing waits on wakes nothing, as after a trap or a close.
- Between turns, `turn` answers what the host should do next
  ([driving the scheduler](scheduling.md#turns)): 0 when a task is ready,
  the milliseconds until the earliest deadline, -2 when every live task
  waits on a ticket, and -1 when no task is live.
- After a trap, `running` still names the trapped task for the host's
  report, and the host closes the scheduler instead of running more tasks.

`Scheduler` is an ordinary record whose fields hold its lists as
immutable values. Closing marks the scheduler closed and empties every
list. A task that stops after its scheduler has closed is forgotten, as is
the rest of the turn's tasks, and a late wake finds nothing.

## Locality

Dispatched work is an `(Fn → Unit)`: what it may change is what it
closed over. It may suspend to any prompt whose `with-prompt` runs inside
it; a suspension to a `with-prompt` around the `dispatch` finds none
running when the task runs later, and panics there
([prompts](../snail-scheme/suspension.md#no-with-prompt-running)).

A program can run tasks itself, for a simulated clock in a test or a
scheduler of its own: `make-scheduler`, `dispatch-in!` and `tasks-turn!` are
ordinary functions, and a `with-prompt` of its own prompt gives it waits of
its own (`tests/programs/prompt-handoff.scm` hands the rest of a generator
from one task to another).

Local dispatch may capture shared mutable objects, because the work stays
in this single-threaded instance. Work for another instance travels
as bytes through a queue, never as a closure ([#553](https://github.com/tsnl/snail-scheme/issues/553), proposed).

Only `yield`, `sleep` and `await` let other tasks run, and the host
operations built on them: the standard streams, file ports and whole-file
reads and writes wait on the host ([waiting on the host](#waiting-on-the-host)),
while `Fs`'s path operations, such as `list-directory`, are done at once.
The scheduler does not preempt a CPU loop.

## Whole files a task waits for

`(snail core io)`'s `read-binary-file` reads an entire file up to a byte
limit and answers each failure as a `File-Error`: `Not-Found`,
`Permission-Denied`, `Too-Long` for a file past the limit, `Other-Error`
for a negative limit. It
suspends the calling task while the host reads, so other tasks run. A
task that has other work meanwhile dispatches the read and receives its
result through a [channel](#channels-and-streams).

```scheme
(let ((results (make-channel)))
  (dispatch (lambda ()
              (ok-or-panic (send (channel-sender results) (read-binary-file fs "notes.txt" 1048576)))))
  ;; Other work can happen here; dispatch did not wait.
  (consume-result (expect-item (channel-stream results))))
```

The dispatched task closes over the `Fs` it was handed
(`tests/binary-files/main.scm`). Node reads with its asynchronous file
system (`host/native/streams.mjs`): it opens the file, asks its size beside
the first read, reads to the end or past the limit, and closes it, while
the program's other tasks run. A read asked while no other task is live
holds up none, and is done at once. Reads of a changing file are not
snapshots. A page has no files to read.

## Channels and streams

`(snail runtime channel)` connects a producer to a consumer. A channel gives
its producer a `(Sender T)` and its consumer a `(Stream T)`. An iterator can
also supply a stream. Consumers use the same read operations for both.

| Operation | Result |
| --- | --- |
| `(make-channel)` | A fresh `(Channel T)` with endpoints obtained by `channel-sender` and `channel-stream`. |
| `(send sender item)` | Enqueues an item and returns `Ok` immediately. A closed sender returns `Err`. |
| `(close-sender sender)` | Closes the channel and wakes its readers. Repeated closes are safe. |
| `(stream-next stream)` | Returns `Some` with the next item. On an empty open channel it waits. At the end it returns `None`. |
| `(stream-poll stream)` | Returns `Stream-Item`, `Stream-Pending` or `Stream-End` immediately. |
| `(expect-item stream)` | Reads one item, trapping if the stream ends early. |

The shared runtime owns the queue and each cursor. Creating a channel or
a cursor, sending, closing, and polling require `IO`. `stream-next` and
`expect-item` also allow `Suspend` because a channel read can wait. An
iterator's step has an empty effect row. The checker enforces that
contract even when the step captures a capability.

Queued items are consumed in send order, including items buffered before
close. Each goes to one reader. A send wakes waiting readers, and the first
reader to run can take the item. A closed scheduler therefore cannot lose an
item reserved for one of its tasks. The queue has no size limit. A sender
that needs the consumer to keep pace must arrange that in its protocol.

```scheme
(let* ((channel (make-channel)) (sender (channel-sender channel)))
  (dispatch (lambda ()
              (ok-or-panic (send sender "hello"))
              (close-sender sender)))
  (expect-item (channel-stream channel)))
```

`(unfold-iterator state step)` builds an iterator from an initial state and
a function returning `Some (Pair item next-state)` or `None`. `iterator-next`
returns the item and the remaining iterator. Calling it twice on the original
iterator runs the step twice with the same state. Both calls yield the same
item when the step uses immutable data. In a program using legacy mutation,
a step can still observe changes to a captured record or array.

`iterator->stream` gives an iterator a private cursor. Reading or polling
the stream asks for one step and remembers the rest. Multiple readers share
the cursor. Converting the original iterator again starts an independent stream.

```scheme
(define (countdown (n I64)) (→ (Option (Pair I64 I64)))
  (if (> n 0) (Some (Pair n (- n 1))) (None)))

(let ((stream (iterator->stream (unfold-iterator 2 countdown))))
  (let* ((first (stream-next stream)) (second (stream-next stream)))
    (list first second (stream-next stream))))
;; (Some 2), (Some 1), (None)
```

## Waiting on the host

A host operation that completes later, such as a socket read, waits the
same way. The host's capability takes a ticket, starts the operation on the host,
which reads its arguments and returns at once, awaits the ticket, and
finishes by taking the result the host built for it:

```scheme
(define (through-host (start (Fn I64 → Unit)) (finish (Fn I64 → A))) (→ A)
  (∀ (A))
  (let ((id (ticket)))
    (start id)
    (await (list id))
    (finish id)))
```

`(snail core io)`'s standard streams and files, `(snail shell socket)`,
`(snail shell process)` and the application's event and storage waits
all wait through `through-host`, from whichever task called them. So a
program's reads and writes need a task, which every target's `main` is.
On Node the streams are `host/native/streams.mjs`: files and the standard
streams by their descriptors, read and written on libuv's threads, and
standard input through Node's own stream. A file operation asked while no
other task is live, as each of a compile's is, holds up none, so Node does
it at once rather than on those threads; on a page,
`host/browser/streams.mjs` prints standard output and error a line at a
time and has no files. Waiting needs no lock,
because a task runs until it waits: nothing else runs between taking a
ticket and awaiting it, so neither a post nor a host completion can come
first.

A task may also start several operations and await them together:
`(await tickets)` parks it until every one has completed, and each
completion only crosses its ticket off, so the order they settle in does
not matter. `read-resources` in `(snail shell resource)` reads a
program's linked files this way, so a page fetches them together rather
than one after another.

## The host boundary

The host sees the scheduler only through five exports of
`(snail core task)`:

| Export | Meaning |
| --- | --- |
| `tasks:turn now` | Run a turn at the host's clock, in milliseconds. Answers 0 when a task is ready, -1 when none is live, -2 when every live task waits on a ticket, and otherwise the milliseconds until the next deadline. |
| `tasks:wake ticket` | Ready the task waiting on a ticket, answering whether one was. |
| `tasks:close` | Forget every task, as ending a program does. |
| `tasks:running` | The id of the running task; after a trap, the task that trapped. |
| `tasks:live` | How many tasks have not finished. |

A host's loop calls `turn`, rests until the answer says, or until a
completion wakes a ticket, and calls it again until no task is live
(`host/browser/tasks.mjs`'s `drive`). A trap unwinds out of `turn`.
The host reports the trap under `tasks:running`, closes the scheduler and
ends the run. An
answer of -2 while no host operation is outstanding is a deadlock: no
completion will wake a ticket, so the run fails.

A host operation's start and finish are synchronous imports.
`host/browser/tasks.mjs` keeps each outcome under its ticket until the
finish takes it. The finish answers with numbers, from which the library
builds its result in the waiting task's own call; a host never builds a
managed value ([the native boundary](networking.md#wasm-boundary)). An outcome
whose ticket wakes nothing, because its task trapped or its run closed, or
that is still held when the run closes, is disposed of instead: an
accepted connection is closed.

Tickets count from 1 in each scheduler. Every wake names its scheduler as
well as its ticket: a host's through the scheduler it created, and a
waker's through the scheduler it closes over. A restarted run has a new
scheduler, so a waker that a channel in the application's state kept
from the old one finds that scheduler closed and wakes nothing in the
new one.

A task runs on the host's ordinary Wasm stack, and keeps none while it
waits. Deep non-tail recursion can overflow it; use tail calls for loops
requiring constant stack space.
