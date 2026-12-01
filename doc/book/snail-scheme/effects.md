# Effects

A function type ends in a row, the effects a call may perform besides
computing its result: `(Fn I64 → I64 ! Ask)`. A definition writes the same
row after its result, `(! Ask)`. No row is the empty row.

## Purity

A function with the empty row is pure. Its result depends only on its
arguments. It reads no mutable cell and writes none, reaches nothing of the
host, and performs no operation. It may allocate immutable data, and it may
fail to return: a loop that never ends and a `panic` are in no row.

A top-level value's initializer has the empty row, so the value it caches
is the only one it could have computed.

Records, enum cases and arrays are immutable. Nothing writes a field or an
element of one, so a pure function may read them freely.

## The two built-in labels

| Label | What performs it |
| --- | --- |
| `Mut` | Every operation on a mutable cell: making, reading and writing a `Ref` or a `Mut-Array`. |
| `IO` | Reaching the host: an `extern` that touches the world declares it. |

Neither has a handler. `IO` implies `Mut`: a row that holds `IO` allows
`Mut` as well, and such a row is written without it. Until tasks are an
effect of their own, `Suspend` is built in too ([Tasks](#tasks)).

```scheme
(make-ref value)                 ; (Ref T) ! Mut
(ref-get cell)                   ; T ! Mut
(ref-set! cell value)            ; Unit ! Mut
(make-mut-array count item)      ; (Mut-Array T) ! Mut
(mut-array-ref cells index)      ; T ! Mut
(mut-array-set! cells index item)
(mut-array-length cells)         ; I64, pure: the length never changes
(mut-array-copy! to at from start count)
(array->mut-array items)         ; a copy
(mut-array->array cells)         ; a copy
```

There is no other mutable state: no field assignment, no `array-set!` on
an `Array`, and no top-level cell, since making one is not pure.

## Declaring an effect

```scheme
(effect Ask
  ((ask (Fn I64 → I64))))

(effect (Yield T)
  ((yield (Fn T → Unit))))

(effect Stop
  ((stop (Fn String → Never))))
```

An effect is a label and its operations. Each operation is a function
whose row is its label: `ask` is `(Fn I64 → I64 ! Ask)` and `yield` is
`(Fn T → Unit ! (Yield T))` for every `T`. An operation's signature is
written without a row.

## Handling

```scheme
(handle Ask ((ask (lambda (x resume) (resume (+ x 1)))))
  (+ (ask 1) (ask 10)))                               ; 13
```

`(handle Label ((operation clause) ...) body ...)` runs its body with a
clause for each operation of the label, every one exactly once. A label
with parameters is named alone: `(handle Yield ...)` handles whichever
`(Yield T)` its body performs. Each clause is evaluated once, in the order
written, before the body runs. The formatter lays a `handle` out as a
named `let`.

- **A clause** is a function of the operation's arguments and `resume`. For
  an operation `(Fn A ... → B)`, a body of type `R` and a row `E` around
  the `handle`, it has the type `(Fn A ... (Fn B → R ! E) → R ! E)`. A
  clause written as a `lambda` must take one parameter more than the
  operation does.
- **`resume`** is the rest of the body from the operation's call.
  `(resume answer)` runs it with `answer` as that call's value and returns
  what the body then returns. A clause that returns without calling it
  abandons the rest of the body: nothing in it runs again, and the
  collector takes its frames.
- **The handler is deep.** The rest of the body runs under the same
  `handle`, so its next operation reaches the same clauses.
- **`resume` runs at most once.** A second call panics with
  `resume called twice`. It is an ordinary function otherwise: a clause may
  return it, keep it in a cell, and call it after the `handle` has
  returned. The rest of the body then runs under the handlers around that
  call, and under its own `handle` again.
- **The nearest handler answers.** An operation goes to the nearest
  `handle` of its label around it. A clause runs outside its `handle`, so
  an operation it performs goes to the next one out.
- **The row.** The body may perform the label and `E`; the `handle`
  expression performs `E`. There is no return clause: wrap the body.

A row holds a label's name once, so `(Yield I64)` and `(Yield String)`
cannot both be in one row; the arguments of one name are unified.

An operation that answers `Never` is an exception. Its `resume` takes a
`Never`, which nothing can make, so the frames between the call and its
`handle` only unwind and none is saved.

```scheme
(define (parsed (text String)) (→ (Result I64 String))
  (handle Stop ((stop (lambda (why resume) (Err why))))
    (Ok (parse text))))
```

## Rows in types

A row ends in at most one row variable, quantified like a type variable:

```scheme
(define (map (f (Fn A → B ! E)) (items (List A))) (→ (List B)) (! E) (∀ (A B E))
  ...)
```

Every top-level definition states its row. Inside a definition rows are
inferred, and inference does not depend on the order of a body's
expressions:

- A lambda's row is the least one: the labels its body performs, and the
  row variable of each function it calls that has one.
- A call's row is included in the row around it. A function value fits
  wherever a row with at least its labels is expected: parameters fit the
  other way, results the same way. Inside any other type a function's row
  must match exactly.
- A row variable is instantiated with the least row that holds what its
  uses perform.

A refusal names the labels the context does not allow, at the expression
that performs them: `this performs effects its context does not allow:
Ask`.

## Host entries

The host calls a program's `start` and what it exposes. An exposed
function's row holds at most `IO`. `main` may also perform `Suspend`,
which its target's `start` handles by running it as a task.

## Tasks

Proposed: `Suspend` is the effect a task performs to wait, declared by
`(snail core task)`. A scheduler handles it: its clause keeps `resume` in
a queue and calls it on a later turn. Nothing else about waiting is
built in.

Today `Suspend` is a built-in label, which `yield`, `sleep` and `await`
of `(snail core task)` perform. That library alone builds on the prompt
primitives `effect` and `handle` are lowered onto, importing them from
`(snail core primitive)`. A clause may wait, and so may a body under a
`handle`: the task waits with the `handle` among its frames.

## Lowering

An effect has one prompt at each instantiation of its parameters: a
top-level value of the effect's own, which preparation copies and caches
once for each set of types it is used at, so an operation and the
handlers of its label agree on it. Performing an operation records a
yield aimed at that prompt, carrying a request, the case of a sum the
effect declares for the operation, holding its arguments. Each call
between it and its `handle` returns after it, saving the rest of its
function as a frame; the `handle` matches the request and calls the
clause with its arguments and a `resume` that holds the frames, which
carries the operation's result back as the case of a second sum. An
operation that answers `Never` records a yield that says nothing resumes
it instead, so the frames it passes only unwind, whatever the effect's
other operations do. Preparation decides which calls can be reached by a
yield and so need the test, and which yields can be resumed and so need
frames ([compiler tour](compilers.md)). Node and the browser run the
same translation, with no support from the engine.
