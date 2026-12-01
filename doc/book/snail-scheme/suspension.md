# Suspension

`call/cc` captures the continuation at its call site. The callback receives an
opaque `(Resume A)` and must produce `Never`. It can transfer control, exit or
diverge. The checker rejects a callback that falls through with a value.

```scheme
(define (answer) (→ I64) (! Suspend)
  (+ 1 (call/cc (lambda (k) (resume k 41)))))
```

Here `answer` returns 42. Applying `resume` abandons the invoking computation's
suffix. At the original capture site the supplied value becomes the result
of `call/cc`. The source signatures are:

```scheme
(∀ (A E) (Fn (Fn (Resume A) → Never ! Suspend E) → A ! Suspend E))
(∀ (A) (Fn (Resume A) A → Never ! Suspend))
```

The callback's ordinary effects propagate through `call/cc`. A callback
that writes to a port still requires `IO` even when it immediately resumes.
The suffix has already been checked with its capture site's bindings. The
token restores those bindings when it transfers control. [Handler restoration test](../../../tests/programs/call-cc-bindings.scm)

## Resuming once

All aliases refer to the same managed token. It owns the saved frames until
its first successful invocation, which clears the token before entering any
frame. Invoking an alias received in the first result therefore also traps.
An unused token and its frames are eligible for collection together.
[Alias regression](../../../tests/programs/call-cc-alias.scm)

A task owns its continuations across scheduler turns. A token transfer across
tasks traps. A direct host call has its own boundary for that invocation.
A reentrant host call opens a fresh boundary. The caller's frames on the
native or JavaScript stack are outside it. A refused cross-boundary
transfer leaves the token available to its owner. Managed objects held by
frames keep their identity. [Host boundary test](../../../tests/host-boundary/transfers.mjs)

## Declared effects

An `effect` introduces a nominal label and ordinary operations with closed,
monomorphic signatures. An operation can be called through a closure. Its
label stays in the closure's function type. An open row such as `! E` forwards
the effects of invoking a supplied function.

```scheme
(effect Reading ((read-number (Fn → I64))))

(define (apply-reader (read (Fn → I64 ! E))) (→ I64) (! E) (∀ (E))
  (read))

(define (example) (→ I64)
  (handle Reading ((read-number (lambda () 7))) (+ 1 (apply-reader read-number))))
```

Each clause accepts the operation's arguments and returns its declared
result. Clauses run with the bindings outside their handler. Checking a
`handle` discharges its family from the body and checks all clause effects
against the enclosing row. A clause that needs an early exit can explicitly
`resume` a token captured with `call/cc`. The compiler's diagnostic boundary
uses this pattern. [Compiler failures](../../../src/snail/shell/compiler/read.sld)

## Generators

`generator` constructs a single-pass producer. `(next g)` returns
`Some` or `None`. Each yield exchanges two one-shot tokens, the caller's
return point and the rest of the producer. Ordinary residual effects are
part of the pull's function type. A generator retains handlers installed
inside its body and resolves the remaining effects at the current pull.
Collecting the rest into a list gives the caller a replayable value.
[Generators and channels](../runtimes/tasks.md#channels-and-streams)

## Lowering

Calls normally use the Wasm stack. After specialization the compiler
distinguishes ordinary calls, transfers that only unwind, and calls that
may capture. Only a capture builds a chain of frames with the locals
read by each remaining suffix. Resumption consumes the chain from the
inside out. A further capture splices the unused suffix onto the new
frames. Node and the browser run the same WasmGC translation.
[Compiler tour](compilers.md#suspension-and-frames)
