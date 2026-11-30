# Suspension

A computation can stop at a declared operation. An error handler can end a
parse, a generator can yield a value, and a scheduler can keep a waiting
task's resumption until a timer fires. A function's effect row names the
operations it can perform. See [declared effects](#declared-effects) for
the source syntax and handling rules.

The implementation builds declared handlers on the one-shot delimited
prompts available from `(snail core base)`. These three primitives also
support writing a handler directly.

```scheme
(make-prompt)                        ; (Prompt S R)
(with-prompt prompt body handler)    ; A
(suspend prompt value)               ; R
```

`(with-prompt prompt body handler)` calls `body`, a function of no
arguments, and answers its value. If the body, or anything it calls,
however deep, calls `(suspend prompt value)`, the body stops there, and the
call answers `(handler value resume)` instead. `resume` is the rest of the
body: `(resume answer)` goes on from the `suspend`, whose value is
`answer`, to the body's end, and answers the body's value.

A `Prompt S R` is what ties the two together: a suspension carries an `S`
out and is resumed with an `R`. Calling the raw primitive requires `Suspend` in the function’s row. The
same requirement propagates through calls and callback types.

Every example is part of a program under `tests/programs/`, which
`make test` runs, and the output shown is that program's.

## Stopping

### Exceptions

A handler need not call `resume`. One that never does is an exception
handler (`tests/programs/prompts.scm`):

```scheme
{{#include ../../../tests/programs/prompts.scm:exception}}
```

```scheme
{{#include ../../../tests/programs/prompts.scm:run-exception}}
```

```text
123
not a digit: x
0
```

The handler's value is the value of the whole `with-prompt`, here
`default`. Nothing after the `fail` runs, in `digit`, in `number`'s fold,
or anywhere between them and the `with-prompt`. A procedure held across an
abandoned suspension is never called; there is no `finally` clause.

`failing` answers `Never`, the type with no values, so nothing could be
passed to its `resume`, and `(absurd never)`, of type
`(∀ (A) (Fn Never → A))`, gives the suspension whatever type the code
around it needs. Since nothing resumes such a suspension, it costs less:
it saves nothing of the computation it leaves, and only unwinds
(`tests/programs/prompt-exception.scm`). The compiler reports every source
error this way (`compile-error` in `(snail shell compiler read)`).

### The handler runs outside

A handler runs outside its `with-prompt`, so a suspension it makes goes to
the next `with-prompt` of that prompt, further out. A handler that fails
again is caught there:

```scheme
{{#include ../../../tests/programs/prompt-exception.scm:again}}
```

```text
failed: again, negative: -7
```

## Resuming

### Generators

`(resume answer)` runs the rest of the body, with `answer` as the
suspension's value, to the body's end, and answers the body's value, so
the handler may build on it:

```scheme
{{#include ../../../tests/programs/prompts.scm:collect}}
```

```scheme
{{#include ../../../tests/programs/prompts.scm:run-collect}}
```

```text
1 2 3 4 5
```

Each `yield` stops `range` and hands its value to the handler, which
conses it onto whatever the rest of the body produces. The body ends with
`(Nil)`, the answer when nothing more is yielded. A handler may also
choose, value by value, whether to resume:

```scheme
{{#include ../../../tests/programs/prompts.scm:first-above}}
```

```text
4
-1
```

### The `with-prompt` is around the rest again

Resumed, the body runs under its `with-prompt` again: its next suspension
reaches the same handler, with a new `resume` for what is left then.
`collect` above depends on it: each `(resume (unit))` runs to the next
`yield`, whose handler conses again.

### Keeping `resume`

`resume` is an ordinary function. A handler may return it inside a value,
and whoever holds that value may call it later, after the `with-prompt`
has returned:

```scheme
{{#include ../../../tests/programs/prompts.scm:step}}
```

```text
1 10 2 11 3 12 13 14
```

`start` runs a generator to its first `yield`, and the handler returns the
value with `resume` instead of calling it. `interleave` calls each `next`
long after `start` returned. Another task may call it just as well
(`tests/programs/prompt-handoff.scm`).

### Resuming once

The frames `resume` holds run at most once. The checker does not track
this: to it, `resume` is an `Fn` like any other. Instead the continuation
records that it has run, and a second call panics
(`tests/programs/prompt-resume-twice.scm`):

```scheme
{{#include ../../../tests/programs/prompt-resume-twice.scm}}
```

```text
{{#include ../../../tests/programs/prompt-resume-twice.out}}
```

A handler that never calls `resume` leaves its frames to the collector;
nothing in them runs. Multi-shot continuations are out of scope: they
would need every frame to be reachable twice, a cost paid by code that
never captures one.

### Loops in constant stack

A handler that calls `resume` in tail position runs in constant stack
(`tests/programs/prompt-tail-loop.scm`):

```scheme
{{#include ../../../tests/programs/prompt-tail-loop.scm:count-down}}
```

```text
10000100000
```

A hundred thousand suspensions grow neither the loop's stack nor the
handler's.

## Prompts

### Which `with-prompt` catches

A suspension goes to the nearest `with-prompt` of its own prompt that is
running around it, past those of other prompts. A `with-prompt` it passes
is kept with the rest of the body and is around it again when the body
resumes, so the two nest as calls do
(`tests/programs/prompt-nested.scm`):

```scheme
{{#include ../../../tests/programs/prompt-nested.scm:nested}}
```

```scheme
{{#include ../../../tests/programs/prompt-nested.scm:run-nested}}
```

```text
asking
doubling 1
doubling 20
42
```

Of two `with-prompt`s of one prompt, the inner one catches.

### A prompt is a value

A prompt made at the top level is one prompt for the whole program, which
any code that can name it may suspend to: `failing` and `yielding` above,
and the prompt every task waits on ([tasks](../runtimes/tasks.md)). A
prompt made inside a function is that call's own
(`tests/programs/prompt-local.scm`):

```scheme
{{#include ../../../tests/programs/prompt-local.scm:local}}
```

```text
("a" "b" "c")
(1 2 10 20 3)
```

The collection inside sees only its own values, though both prompts carry
an `I64`: nothing but the function a prompt was handed to can suspend to
it. `find-first` in the same file makes a prompt of its own for an early
exit that no caller's handler can intercept.

### No `with-prompt` running

A suspension needs a `with-prompt` of its prompt running around it. With
none, nothing could catch it, so `suspend` panics where it is called
(`tests/programs/prompt-unhandled.scm`):

```text
{{#include ../../../tests/programs/prompt-unhandled.out}}
```

## What a suspension passes through

A suspension unwinds through the calls between it and its `with-prompt`,
and resuming runs what they had left. Anything written in `snail-scheme`
can be left and resumed, the library's own loops among them: a function
an array is generated by may suspend, and the array goes on from that
element when it is resumed (`tests/programs/prompt-generate.scm`). Two
places are the backend's own:

- **A top-level value** keeps a result. An initializer that suspended
  kept none: the next read of the value runs it again
  (`tests/programs/prompt-kept.scm`).
- **The host.** A suspension cannot leave through a function the host
  called to reach a `with-prompt` running beneath it; that panics.

## How the compiler knows

An effect row gives an upper bound. To identify the precise frames a
resumption needs, the backend also analyzes specialized calls. After
specialization, when every function is concrete, it computes what each
definition's call may suspend to, given the functions that call hands it,
and what a call of any other function value may, and tests for a
suspension only after the calls that may have one
([the compiler tour](compilers.md#suspension-and-frames)). So a function
that is handed one that suspends suspends at that call and no other. A
prompt is known by its type alone: nothing resumes a suspension to one
whose answer is `Never`, so code that only stops, as the compiler's passes
do, pays for no frames. A program that never suspends is compiled as if
suspension did not exist.

Suspension is this translation, ordinary calls and explicit frames, and
not stack switching, so any WasmGC engine runs it and both hosts agree.
`call/cc`, `dynamic-wind` and multi-shot continuations are not language
features ([notable omissions](omissions.md)).

## Declared effects

An `effect` introduces a nominal label and a family of operations. An
operation is an ordinary function value. Calling it requires its label in
the enclosing function's effect row. This applies when a closure carries the
operation across a call or a library boundary. Constructing a closure can
itself be pure.

```scheme
(effect Ask
  ((ask (Fn I64 → I64))
   (ctl stop (Fn I64 → I64))))

(define (offset-reader (n I64)) (→ (Fn I64 → I64 ! Ask))
  (lambda (x) (+ n (ask x))))

(define (invoke (f (Fn I64 → I64 ! E)) (x I64)) (→ I64) (! E) (∀ (E))
  (f x))
```

The last name in a row can be a quantified row variable. Passing a reader
to `invoke` gives that call the reader's row. A `handle` provides one
clause for each operation and discharges the label in its body. Calling a
function operation resumes with its clause's return value. A `ctl` clause
receives the one-shot resumption as its last argument and can call it,
save it, or return without it. Clauses run outside their own handler.
These rules are exercised together in
[the nested handler program](../../../tests/programs/effects.scm).

Each declared family lowers to one private prompt. Requests and answers
are private sum types with one case per operation. This lets different
operations in a family take and return different types while sharing a
delimiter. The prototype accepts monomorphic operation signatures. Foreign calls carry `IO` and raw suspension carries `Suspend`. A host
entry accepts those two effects. Programs handle each declared effect before
crossing that boundary.
