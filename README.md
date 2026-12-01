# Resin

*Sketch 4, 1 December 2026. A proposal: no compiler exists. Each section
says which parts the owner has decided and which are proposed here. The
[examples](examples/) are the language as this sketch would have it.
Sketch 1 counted references; the later ones own.*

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

*Decided: dense structs, tuples written `(a, b)`, no collector, no
interior pointers, slices by index, `Box` and `Ref`. Proposed: the rest.*

| Type | Storage |
| --- | --- |
| `i8`…`i64`, `u8`…`u64`, `f16`, `f32`, `f64`, `bool`, `char` | Their bytes. |
| `struct` | Its fields in declaration order, each at its natural alignment, as in Go or C. A struct inside a struct or an array is inline. |
| `enum` | A tag, then room for its largest case, inline. |
| `(A, B)` | A tuple: its parts side by side, as a struct's fields are. `()` is the empty one. |
| `Box(T)` | One pointer to a `T` on the heap, which the box owns. |
| `Array(T)` | One pointer to a buffer of `T`, side by side, which the array owns. Its length is fixed when it is made. |
| `String` | UTF-8 bytes in a buffer it owns. |
| `Ref(T)` | One 64-bit word: 48 bits for the address of a heap object, 16 for the stamp it had. A reference checked when it is used. |
| `Slice(T)` | A `Ref` to an array, with a start, a length and a stride. |
| `Fn(A) E -> B`, `FnOnce(A) E -> B` | One pointer to a closure: its code and what it captured, which it owns. |

- **A type cannot contain itself inline.** Recursion goes through `Box`:
  `enum List(T: Type) = Empty | Cons(T, Box(List(T)))`.
- **No pointer points into the middle of anything.** A pointer is always
  to the start of a heap object. A view of part of an array is a `Slice`.
- **Both of WebAssembly's memories are targets**, the 32-bit and the
  64-bit. A pointer is as wide as the memory's addresses; a `Ref` is 64
  bits on both.
- **Layout is the interface to the GPU and the runtime.** An `Array` of a
  struct of scalars is those bytes, contiguous. `bytes_of(vertices)` is a
  `Slice(u8)` over the same storage, and an upload copies nothing
  ([gpu.resin](examples/gpu.resin)).

## 2. Owning and referring

*Decided: values are affine; `Box` owns; `Ref` is a borrow checked at run
time by a stamp, in one word of 48 and 16 bits; a stale `Ref` stops the
program and cannot be asked whether it is stale; only built-in operations
read through an owner; a `Box` and a `Ref` may both be sent to another
thread. Proposed: how the stamp is kept exact.*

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
  A `Copy` field comes out as a copy. Only these built-in operations read
  this way: a function a program defines takes a `Ref`.
- **Through a `Ref`.** `ref(b)` is a `Ref` to the object `b` owns. A `Ref`
  is `Copy`, may be stored, returned and captured, and keeps nothing
  alive. Every heap object begins with a 16-bit stamp, and a `Ref` is one
  64-bit word: 48 bits of the object's address and the stamp it saw. Using
  a `Ref` compares the two.
- **Consuming an object changes its stamp:** dropping it, updating it, or
  taking it apart. So a `Ref` always means the one value it was made
  from, or the program stops with `stale reference`. A debug build says
  where the object was consumed.
- **A function that only reads takes a `Ref`.** `sum(ref(xs))` leaves `xs`
  with its owner. Matching through a `Ref` gives copies of `Copy` fields
  and `Ref`s to the heap objects the value owns.
- **A `Ref` answers no question about itself.** Nothing asks whether one
  is stale. A function that answered differently before and after someone
  else dropped the object would not be a function of its arguments.

**The check is exact** *(proposed)*. Sixteen bits are enough, because a
stamp is safe at any width if the word that holds it never holds anything
else:

- The allocator divides memory into slots by size, and a slot freed is
  reused only for an object that begins at the same address. So the word a
  stale `Ref` compares against is always some object's stamp, never data.
- A stamp only goes up, one step each time its object is consumed. When
  it would wrap, the slot is never used again: a freed object's slot is
  left empty, and a live one being updated moves to a fresh slot. So a
  stale `Ref` never meets its own number a second time.
- Taking a `Ref` marks the object, in a bit beside the stamp, and only
  consuming a marked object changes the stamp. An object nobody has
  referred to keeps its stamp, so a loop of updates spends none.
- The cost of wrapping is one slot lost for every 65,536 referred-to
  objects that pass through it: a sixty-five-thousandth of the memory
  that such objects churn. No counter is kept anywhere but in the object.
- Linear memory is never unmapped and never shrinks. Comparing against a
  freed slot reads a word that is still there: there is no fault to catch.

So within one thread this is not a matter of odds: a stale `Ref` is
always caught.

**Across threads it is not exact.** A `Box` and a `Ref` may both be sent,
so one thread can use a `Ref` while another consumes its object. The
comparison can pass, the object be freed and its slot reused, and the read
that follows see something else. This is accepted for now: the stamp
catches every case but that race. It can be closed later without changing
the language, by comparing again after the read and by not reusing a freed
slot until every thread has passed a safe point.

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
or a loop that never ends is in no row.

Rows are checked as the Scheme prototype checks them (PR #1048,
`doc/book/snail-scheme/effects.md`): each top-level definition states its
row; a lambda's row is the least that its body needs; a function value
fits wherever a row with at least its labels is expected; a row ends in at
most one row variable, `E: Effect`.

## 4. Effects and handlers

*Decided: cheap tail resumption; `fun` and `ctl` are written on the
clause, and an effect's declaration does not say which its handlers use;
`resume` runs at most once. Proposed: handler state and its spelling.*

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
answers `(answer, next)`, a `ctl` clause calls `resume(answer, next)`,
and `return(value) = e` sees the last one.

```
for (A: Type)
def counted(body: FnOnce() Counter -> A) -> (A, i64) =
    handle Counter with
        state count = 0
        fun next() = (count, count + 1)
        return(value) = (value, count)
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

1. **A `Ref` to part of an object.** A `Ref` could hold a root and an
   offset: the stamp is compared at the root and the value read at the
   offset. That is sound, since a part can neither move nor change while
   its root's stamp holds, and it would let a function be handed one
   element of an array or one inline field. It makes every `Ref` two
   words. Without it a part is still reached: `at(r, i).position.x` reads
   through a `Ref` in place, and a run of elements is a `Slice`, which is
   this idea for arrays already. I would keep `Ref` one word and add the
   two-word form when an example needs it, since adding is easy and
   narrowing is not. A local is no obstacle either way: taking `ref` of a
   local keeps that local in a heap object for as long as it lives.
2. **Which memory by default.** Engines check every access to a 64-bit
   memory by hand, where a 32-bit one is guarded by the page table, so the
   same program runs slower on it today. I would build and test both and
   ship 32-bit until a program needs more than four gigabytes.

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
