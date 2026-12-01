# Resin

*Sketch 2, 30 November 2026. A proposal: no compiler exists. Each section
says which parts the owner has decided and which are proposed here. The
[examples](examples/) are the language as this sketch would have it.
Sketch 1 counted references; this one owns.*

Resin is a pure functional language with effect handlers, compiled to
WebAssembly's linear memory. Three sentences carry it:

1. **Values never change.** There is no assignment, no cell and no mutable
   field. An update takes a value and gives back a new one, in the same
   storage.
2. **A function's row says what it asks of the world.** No row means pure:
   the result depends on the arguments alone, though the call may not
   return.
3. **Every value has one owner, and memory is laid out as written.** A
   struct's fields lie side by side; a heap object is freed when its owner
   lets it go. There is no collector and nothing is counted.

Mutation and effects live in the runtime, which is Rust. Business logic
lives in Resin.

```
def fibonacci(n: i32) -> i32 =
    if n <= 1 then n else fibonacci(n - 1) + fibonacci(n - 2)
```

## 1. Values and their layout

*Decided: dense structs, no collector, no interior pointers, slices by
index, `Box` and `Ref`. Proposed: the rest.*

| Type | Storage |
| --- | --- |
| `i8`…`i64`, `u8`…`u64`, `f16`, `f32`, `f64`, `bool`, `char` | Their bytes. |
| `struct` | Its fields in declaration order, each at its natural alignment, as in Go or C. A struct inside a struct or an array is inline. |
| `enum` | A tag, then room for its largest case, inline. |
| `Box(T)` | One pointer to a `T` on the heap, which the box owns. |
| `Array(T)` | One pointer to a buffer of `T`, side by side, which the array owns. Its length is fixed when it is made. |
| `String` | UTF-8 bytes in a buffer it owns. |
| `Ref(T)` | The address of a heap object and its stamp: a reference checked when it is used. |
| `Slice(T)` | A `Ref` to an array, with a start, a length and a stride. |
| `Fn(A) E -> B`, `FnOnce(A) E -> B` | One pointer to a closure: its code and what it captured, which it owns. |

- **A type cannot contain itself inline.** Recursion goes through `Box`:
  `enum List(T: Type) = Empty | Cons(T, Box(List(T)))`.
- **No pointer points into the middle of anything.** A pointer is always
  to the start of a heap object. A view of part of an array is a `Slice`.
- **Layout is the interface to the GPU and the runtime.** An `Array` of a
  struct of scalars is those bytes, contiguous. `bytes_of(vertices)` is a
  `Slice(u8)` over the same storage, and an upload copies nothing
  ([gpu.resin](examples/gpu.resin)).

## 2. Owning and referring

*Decided: values are affine; `Box` owns; `Ref` is a borrow checked at run
time; reading through a box needs no type the programmer can write.
Proposed: the rules below.*

**Owning.**

- **Small values copy.** A scalar, and a struct or enum made only of
  scalars, is `Copy`: using it copies it.
- **Everything else moves.** Using a `Box`, an `Array`, a `String`, a
  closure, or anything that holds one hands it over, and the old name is
  finished. Using it again does not compile.
- **Letting go frees.** A value that is never handed over is dropped where
  its name ends: its storage is freed, after what it owns. Dropping is not
  an effect, and no program writes it.
- **An update is always a store.** `{ v with x = e }` and `set(xs, i, v)`
  take the value and give it back. It had one owner, so nothing else could
  be looking, so the store happens where it lies. There is no count to
  consult and no copy to fall back to.
- **`copy(x)`** makes a second one, as deep as `x` owns. Nothing else
  duplicates a heap object.

**Reading without owning.**

- **Through its owner.** `b.x`, `at(xs, i)` and `match b with` read a
  value where it lies without taking it. The compiler lends the place to
  that one operation; no type names the loan and nothing can keep it.
  A `Copy` field comes out as a copy.
- **Through a `Ref`.** `ref(b)` is a `Ref` to the object `b` owns. A `Ref`
  is `Copy`, may be stored, returned and captured, and keeps nothing
  alive. Every heap object carries a 64-bit stamp, and a `Ref` holds the
  stamp it saw. Using a `Ref` compares the two.
- **Consuming an object changes its stamp:** dropping it, updating it, or
  taking it apart. So a `Ref` always means the one value it was made
  from, or the program stops with `stale reference`. A debug build says
  where the object was consumed.
- **A function that only reads takes a `Ref`.** `sum(ref(xs))` leaves `xs`
  with its owner. Matching through a `Ref` gives copies of `Copy` fields
  and `Ref`s to the heap objects the value owns.

There is no borrow checker, no lifetime and no count. What a borrow
checker refuses at compile time, a stale `Ref` reports at run time.

**No shared ownership.** One owner holds a value and everyone else refers
to it. A table of resources owns them and hands out `Ref`s; when it drops
one, every `Ref` to it is stale. Two structures that need the same data
either refer to a third that owns it, or one of them copies.

## 3. Purity and rows

*Decided.*

`def f(x: A) IO + Exn -> B` may perform `IO` and `Exn`. No row is the
empty row. `IO`, reaching the host through the runtime, is the only
built-in label; every other is declared by an `effect`. There is no `Mut`
and no way to write one.

Using a stale `Ref` stops the program, which no row records, as a `panic`
or a loop that never ends is in no row. See open question 1.

Rows are checked as the Scheme prototype checks them (PR #1048,
`doc/book/snail-scheme/effects.md`): each top-level definition states its
row; a lambda's row is the least that its body needs; a function value
fits wherever a row with at least its labels is expected; a row ends in at
most one row variable, `E: Effect`.

## 4. Effects and handlers

*Decided: cheap tail resumption; `ctl` marks a clause that takes the
continuation; `resume` runs at most once. Proposed: handler state and its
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
- **`ctl op(args) = e`** takes the rest of the body as `resume`, an
  `FnOnce`: calling it hands it over, so a second call does not compile. A
  clause that never calls it drops it, and the frames it owned are freed
  with everything they owned. An operation that answers `Never` can only
  have a `ctl` clause.
- Handlers are deep, the nearest `handle` of a label answers, and a clause
  runs outside its own `handle`.

**A handler may carry state** *(proposed)*. `state name = e` gives the
handler a value it owns, threaded through its clauses: a `fun` clause
answers `Pair(answer, next)`, a `ctl` clause calls `resume(answer, next)`,
and `return(value) = e` sees the last one.

```
for (A: Type)
def counted(body: FnOnce() Counter -> A) -> Pair(A, i64) =
    handle Counter with
        state count = 0
        fun next() = Pair(count, count + 1)
        return(value) = Pair(value, count)
    in body()
```

This is ordinary state passing, written once in the handler, so nothing is
mutated and no rule has an exception. The handler owns its state, so an
update to it is a store. A function that uses such a handler inside
itself has the empty row: local state costs purity nothing. A buffering
writer is a handler whose state is the buffer
([effects.resin](examples/effects.resin)).

**References and suspension.** A frame saved by a `ctl` clause may hold a
`Ref`. It is checked when the frame runs again, like any other use, so no
rule relates borrows to suspension.

**Lowering.** A captured continuation owns a chain of frames, each the
live values of one function at the call it was waiting on. The frame
layout, one prompt per effect, and the rule that a `Never` operation only
unwinds come from the Scheme prototype.

## 5. The runtime boundary

*Decided: mutation and effects stay in Rust. Proposed: the details.*

- `extern name: Fn(...) IO -> ... = ("module", "import")` declares a
  function of the runtime. The runtime shares the program's memory, so it
  reads a `Slice(u8)` where it lies.
- **The runtime owns everything that changes:** the task queues and
  timers, random number generators, the stamps, ports and their buffers,
  GPU objects. A program holds `Ref`s or opaque handles to them, and every
  operation on one has `IO` in its row. Nothing in a program must be
  released by hand: a resource is released by an operation on what owns
  it.
- **Waiting** *(proposed)*. A task waits by an operation whose handler is
  the runtime: the runtime is handed the task's continuation, owns it, and
  resumes it on a later turn. Nothing else about tasks is in the language.
- **Arenas.** `Arena(T)` owns values of `T` in one buffer; adding one
  gives back the arena and a `Handle(T)`, an index and the arena's stamp.
  A handle is to an arena's element what a `Ref` is to a heap object.

## 6. Functions, traits and the rest of the surface

The syntax, modules, traits with `Self` and associated types, `for (...)
where (...)`, `[derive(...)]`, `?` and generated libraries are the signed
resin spec, unchanged.

**Two function types** *(proposed)*. Calling an `Fn(A) E -> B` reads it,
so it may be called any number of times, through its owner or a `Ref`.
Calling an `FnOnce(A) E -> B` hands it over. An `Fn` fits where an
`FnOnce` is expected. A closure that gives away something it captured is
an `FnOnce`, and so is `resume`. Both are types, not traits: every
closure is one pointer, so one type serves all closures of a signature,
and a list of callbacks needs no trait objects.

A closure owns what it captures. Capturing a `Copy` value copies it,
capturing anything else moves it in, and a closure that should only look
captures a `Ref`.

## Left out on purpose

- Assignment, cells, mutable fields, and a `Mut` effect.
- A collector, and reference counts: no `Arc`, no `Weak`.
- A borrow checker and lifetimes.
- Pointers into objects.
- Macros, quotation and symbols.
- Continuations that run twice.
- Trait objects, supertraits and method-call syntax.

## Open questions

1. **May a program ask whether a `Ref` is still good?** A pure function
   that answers differently before and after someone else consumed the
   object is no longer a function of its arguments. So I give `Ref` no
   such question: using a stale one stops the program. A manager that
   wants "gone" as an answer can offer it as an operation with `IO`.
2. **May a user's function take a parameter the way `at` does?** That is,
   lent for the call, with no `Ref` and no check. The rule is one
   sentence: while a call holds a loan of a value, that value is not
   handed over. Without it every reader takes a `Ref` and pays the
   comparison; with it there is a second way to pass an argument.
3. **Is `Box` affine?** I assume so: dropping is silent and frees. Nothing
   then must be consumed by hand, because resources live with whatever
   owns them in the runtime.
4. **Tuples.** A stateful clause answers two things. I wrote `Pair(a, b)`;
   `(a, b)` would read better and is not in the spec.
5. **`fun`/`ctl` on the clause**, as written here, or on the operation's
   declaration.
6. **Threads.** A `Box` can be handed to another thread whole. A `Ref`
   cannot be checked safely against a free on another thread, so either
   `Ref`s stay in the thread that made them, or shared read-only data is
   where a counted `Arc` earns its place.

## The order of work

1. This sketch, reviewed by the owner and then read adversarially.
2. The tree-sitter grammar, with a corpus.
3. The compiler in Rust, a slice at a time, each ending in programs that
   run on Node and print what they should:
   1. scalars, functions and tail calls;
   2. structs, enums and `match`, with their layout;
   3. `Box`, arrays, strings, moves and drops;
   4. `Ref`, stamps and slices;
   5. closures, `Fn` and `FnOnce`;
   6. generics and traits, by one copy per use;
   7. rows, then handlers: `fun`, `ctl`, state;
   8. `extern`, the runtime, and tasks.
4. The standard library, brought over as programs need it.
5. The GPU, and the first application.

**What comes over from `snail-scheme`:** its test programs' expected
output as fixtures; the row rules and the handler lowering of PR #1048;
the Rust runtime crates and the wgpu host; the WGSL kernels and the tensor
library's design; the hosts' JavaScript. Last Mile, Hearsay and IYGTW are
not ported, and neither is the sockets stack.
