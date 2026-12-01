# Resin

*Sketch 1, 30 November 2026. A proposal: no compiler exists. Each section
says which parts the owner has decided and which are proposed here. The
[examples](examples/) are the language as this sketch would have it.*

Resin is a pure functional language with effect handlers, compiled to
WebAssembly's linear memory. Three sentences carry it:

1. **Values never change.** There is no assignment, no cell and no mutable
   field. An update makes a new value, in the old one's storage when
   nothing else holds the old one.
2. **A function's row says what it asks of the world.** No row means pure:
   the result depends on the arguments alone, though the call may not
   return.
3. **Memory is laid out as written, and counted.** A struct's fields lie
   side by side; a heap object lives until its last holder lets go. There
   is no collector.

Mutation and effects live in the runtime, which is Rust. Business logic
lives in Resin.

```
def fibonacci(n: i32) -> i32 =
    if n <= 1 then n else fibonacci(n - 1) + fibonacci(n - 2)
```

## 1. Values and their layout

*Decided: dense structs, no collector, no interior pointers, slices by
index. Proposed: the rest.*

| Type | Storage |
| --- | --- |
| `i8`…`i64`, `u8`…`u64`, `f16`, `f32`, `f64`, `bool`, `char` | Their bytes. |
| `struct` | Its fields in declaration order, each at its natural alignment, as in Go or C. A struct inside a struct or an array is inline. |
| `enum` | A tag, then room for its largest case, inline. |
| `Ref(T)` | One pointer to a counted `T` on the heap. |
| `Array(T)` | One pointer to a counted buffer of `T`, side by side. Its length is fixed when it is made. |
| `String` | UTF-8 bytes in a counted buffer. |
| `Slice(T)` | An `Array(T)` with a start, a length and a stride. |
| `Fn(A) E -> B` | One pointer to a counted closure: its code and what it captured. |

- **A type cannot contain itself inline.** Recursion goes through `Ref`:
  `enum List(T: Type) = Empty | Cons(T, Ref(List(T)))`.
- **No pointer points into the middle of anything.** A pointer is always
  to the start of a counted object. A view of part of an array is a
  `Slice`, which holds the array and three numbers, so it keeps the array
  alive and needs no lifetime.
- **Layout is the interface to the GPU and the runtime.** An `Array` of a
  struct of scalars is those bytes, contiguous. `bytes_of(vertices)` is a
  `Slice(u8)` over the same storage, and an upload copies nothing
  ([gpu.resin](examples/gpu.resin)).
- **A `Ref(T)` reads as a `T`** *(proposed)*. Values have no identity and
  never change, so whether a `T` is inline or behind a `Ref` cannot be
  observed. A field access or a `match` goes through a `Ref` without being
  told to; `ref(e)` is written, because it allocates.

## 2. Counting

*Decided: reference counts, with `Ref` and `Weak`; a debug build finds
stuck cycles and exits with a non-zero status. Proposed: the rest, after
Koka and Lean.*

- **The compiler counts.** Holding a counted object twice increments it,
  and letting go decrements it; at zero its storage is freed, after
  letting go of what it held. No program writes either.
- **A parameter the callee only reads is lent**, so a call that just looks
  costs no counting. The compiler works this out; no signature says it.
- **The last use of a value hands it over.** So in
  `set(counts, i, at(counts, i) + 1)` the read comes first, `set` receives
  the only holding, and the store happens in place.
- **An update reuses storage when the count is one.** That covers
  `{ v with x = e }`, `set` on an array, and a constructor that follows a
  `match` on a value of the same size: `map` over a list nobody else holds
  allocates nothing. When something else holds the value, the update
  copies. The meaning is the same either way.
- **`[in_place]`** *(proposed)* on a function asks a debug build to stop
  with a report when an update inside it copies. It changes no release
  build. This is the guard against the silent copy.
- **Cycles.** A value is finished before anything can point to it, so
  immutable values cannot form a cycle. A local function does not capture
  itself: it is handed its own code when called. A debug build keeps a
  list of live objects, and at exit, once the program's roots are let go,
  reports every object still alive with its type and where it was made,
  and exits with a non-zero status.
- **`Weak(T)`** holds an object without keeping it alive;
  `upgrade(weak)` is an `Option(Ref(T))`. The one way to build what a
  `Weak` exists for, a child that names its parent, is
  `ref_cyclic(fun(self: Weak(T)) = ...)`, which hands the object's weak
  self to the expression that builds it. See open question 1.
- **Threads** *(later)*. A value handed to another thread is counted
  atomically from then on, as in Lean and Koka. Nothing a thread holds can
  change, so there is nothing to lock.

## 3. Purity and rows

*Decided.*

`def f(x: A) IO + Exn -> B` may perform `IO` and `Exn`. No row is the
empty row. `IO`, reaching the host through the runtime, is the only
built-in label; every other is declared by an `effect`. There is no `Mut`
and no way to write one.

Rows are checked as the Scheme prototype checks them (PR #1048,
`doc/book/snail-scheme/effects.md`): each top-level definition states its
row; a lambda's row is the least that its body needs; a function value
fits wherever a row with at least its labels is expected; a row ends in at
most one row variable, `E: Effect`.

## 4. Effects and handlers

*Decided: cheap tail resumption; `ctl` marks a clause that takes the
continuation; `resume` is one-shot. Proposed: handler state and its
spelling.*

```
effect Exn =
    raise: Fn(message: String) -> Never

effect Yield(T: Type) =
    yield: Fn(item: T) -> ()
```

`handle Label with clauses in body` gives each operation one clause:

- **`fun op(args) = e`** answers the operation with `e`. It runs where the
  operation was called, like a function call. Nothing is captured and no
  frame is saved.
- **`ctl op(args) = e`** takes the rest of the body as `resume`.
  `resume(answer)` runs it and returns what the body then returns; a
  clause that never calls it abandons the body. A second call stops the
  program with `resume called twice`. An operation that answers `Never`
  can only have a `ctl` clause.
- Handlers are deep, the nearest `handle` of a label answers, and a clause
  runs outside its own `handle`.

**A handler may carry state** *(proposed)*. `state name = e` gives the
handler a value that is threaded through its clauses: a `fun` clause
answers `Pair(answer, next)`, a `ctl` clause calls `resume(answer, next)`,
and `return(value) = e` sees the last one.

```
def counted(body: Fn() Counter -> A) -> Pair(A, i64) =
    handle Counter with
        state count = 0
        fun next() = Pair(count, count + 1)
        return(value) = Pair(value, count)
    in body()
```

This is ordinary state passing, written once in the handler, so nothing is
mutated and no rule has an exception. Because `resume` runs at most once,
a handler's state has one holder, and the compiler keeps it in the
handler's frame and updates it in place. A function that uses such a
handler inside itself has the empty row: local state costs purity nothing.
A buffering writer is a handler whose state is the buffer
([effects.resin](examples/effects.resin)).

**Lowering.** A captured continuation is a chain of counted frames, each
the live values of one function at the call it was waiting on. Letting a
continuation go lets go of what its frames hold, by the counting every
other object uses. The frame layout, one prompt per effect, and the rule
that a `Never` operation only unwinds come from the Scheme prototype.

## 5. The runtime boundary

*Decided: mutation and effects stay in Rust. Proposed: the details.*

- `extern name: Fn(...) IO -> ... = ("module", "import")` declares a
  function of the runtime. The runtime shares the program's memory, so it
  reads a `Slice(u8)` where it lies and may hold a counted object as long
  as it likes.
- **The runtime owns everything that changes:** the task queues and
  timers, random number generators, ports and their buffers, GPU objects.
  A program holds opaque handles to them, and every operation on a handle
  has `IO` in its row.
- **Waiting** *(proposed)*. A task waits by an operation whose handler is
  the runtime: the runtime takes the task's continuation and resumes it on
  a later turn. Nothing else about tasks is in the language.
- **Arenas.** `Arena(T)` holds values of `T`; adding one gives back the
  new arena and a `Handle(T)`, which is an index and the arena's
  64-bit id. A handle is a plain value: it may outlive its arena, and a
  lookup that finds the wrong id fails loudly. The id comes from the
  runtime, so making an arena has `IO` in its row. See open question 6.

## 6. Traits, functions and the rest of the surface

The syntax, modules, traits with `Self` and associated types, `for (...)
where (...)`, `[derive(...)]`, `?` and generated libraries are the signed
resin spec, unchanged.

**`Fn` stays a type** *(proposed)*. Every closure of one signature has the
type `Fn(A) E -> B`, as today. Rust makes callables traits because its
closures differ in size and in whether calling consumes them. Here every
closure is one counted pointer and nothing is move-only, so a call-once
kind is not needed: `resume` is the one function that runs at most once,
and it is checked when it is called.

## Left out on purpose

- Assignment, cells, mutable fields, and a `Mut` effect.
- A collector.
- Pointers into objects, borrowed references, lifetimes, and a borrow
  checker.
- Macros, quotation and symbols.
- Continuations that run twice.
- Trait objects, supertraits and method-call syntax.

## Open questions

1. **Is `Weak` wanted now?** Without mutation the only way to make a cycle
   is `ref_cyclic`, and without `ref_cyclic` there is nothing for a `Weak`
   to break. I would leave both out until a program needs a child that
   names its parent, and keep the debug report either way.
2. **Reading through `Ref` without writing it.** The alternative is an
   explicit `get(r)` at every use, which is noise in list code.
3. **Tuples.** A stateful clause answers two things. I wrote `Pair(a, b)`;
   `(a, b)` would read better and is not in the spec.
4. **`fun`/`ctl` on the clause**, as written here, or on the operation's
   declaration. On the clause is more flexible. On the declaration lets a
   reader, and the compiler, know at the call whether an operation can
   capture.
5. **`[in_place]`**, or another way to see a copy that was meant to be a
   store.
6. **An arena that is copied keeps its id**, so a handle made by one copy
   passes the check on the other. The id catches a handle used with a
   different arena, not with a diverged version of the same one. Is that
   enough?

## The order of work

1. This sketch, reviewed by the owner and then read adversarially.
2. The tree-sitter grammar, with a corpus.
3. The compiler in Rust, a slice at a time, each ending in programs that
   run on Node and print what they should:
   1. scalars, functions and tail calls;
   2. structs, enums and `match`, with their layout;
   3. `Ref`, arrays, strings and slices, counting, and the debug report;
   4. closures;
   5. generics and traits, by one copy per use;
   6. rows, then handlers: `fun`, `ctl`, state;
   7. `extern`, the runtime, and tasks.
4. The standard library, brought over as programs need it.
5. The GPU, and the first application.

**What comes over from `snail-scheme`:** its test programs' expected
output as fixtures; the row rules and the handler lowering of PR #1048;
the Rust runtime crates and the wgpu host; the WGSL kernels and the tensor
library's design; the hosts' JavaScript. Last Mile, Hearsay and IYGTW are
not ported, and neither is the sockets stack.
