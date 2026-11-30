# Notable omissions

`snail-scheme` is deliberately smaller than its first plan. These parts were dropped
because they would cost more than they give the programs `snail-scheme` runs today.

## Cut from the plan

- **The dependent elaborator.** Generic code is served by Hindley–Milner
  checking with typeclasses and monomorphization. Normalization
  by evaluation and implicit arguments would add type-level computation
  no program uses.
- **Linear types and counted ownership.** We chose tracing GC so application
  code can share values freely and the collector can reclaim unreachable
  cycles. A linear-memory prototype gave selected locals stack storage and
  checked the lifetimes of `Ref` and `MutRef` parameters. It still traced
  shared values. Subsystems that need explicit ownership can manage their
  storage in Rust. [Values](values.md) ·
  [Linear-memory experiment (#934)](https://github.com/tsnl/snail-scheme/pull/934)

  The language omits `FnOnce`, `Rc`, `WeakRc`, `Drop`, `Copy` and
  finalizers. A resource has an explicit close operation. A second call of
  `resume` panics at run time. [One-shot suspension (#767)](https://github.com/tsnl/snail-scheme/issues/767)
- **Algebraic effects and effect rows.** Effect declarations, handlers
  and rows are gone
  ([#877](https://github.com/tsnl/snail-scheme/issues/877)). What they
  gave is had with less: a [capability](capabilities.md#capabilities) is a
  value a function is given, and [suspension](suspension.md) is three
  functions. What went with them: no type says whether a call writes,
  reaches the host or suspends. Reaching the host is in what a function is
  handed; [writing is not tracked at all](capabilities.md#what-a-signature-does-not-say),
  so that a function leaves its arguments unchanged is a convention.
  Divergence was never tracked; a row is the one way it could be, since
  nothing can be handed to a function to let it loop.
- **Incremental compiler state.** Every build expands, checks and emits its
  complete dependency closure. There is no retained compiler Session,
  interface hashing or checked-code/Wasm reuse.
- **Actor destinations.** Tasks schedule one-shot closures. Programs pass channel
  endpoints to the tasks that send or consume a stream. Request/reply
  protocols and network transports are application concerns.

## Simplifications made on the way

- Local bodies are sequential: a local function may call itself but not a
  later local definition.
- Every top-level definition states its type: a function annotates every
  parameter and its result, with its generic variables and class
  obligations, and a value states `(→ Type)`. Nothing is inferred for a
  top-level name, so nothing is generalized and definitions are checked in
  no particular order. A local lambda either takes that whole header or
  annotates nothing and is inferred.
- Classes have no superclasses and no higher-kinded parameters. A type
  that depends on the instance is an [associated
  type](types.md#associated-types), which may take parameters of its own.
- Wire TypeIds are 32 bits, and a value on the wire is written as its
  case's TypeId, then its fields. A value in memory carries no TypeId.

`snail-scheme` deliberately omits R7RS compatibility, `call/cc`, `dynamic-wind`,
a dynamic numeric tower, source borrows, callable classes, `dyn`, `impl`,
`FnMut` and inline records. These are design decisions, not compatibility
bugs waiting for implementation. A top level has no statements: a
program's entry is its `main`. A top-level value's initializer is handed
no capability. Instance
dispatch, named instance sets, plugins, code pointers, declaration metadata,
`Any` with `downcast`, and resizable arrays have also been removed: code
that holds values of several types holds an enum of them.

Mutually recursive local functions, class superclasses, literals at generic
numeric types and overflow-checked arithmetic remain possible future work.
The [roadmap](https://github.com/tsnl/snail-scheme/issues/729) tracks the
current priorities.
