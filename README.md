# Resin

*Sketch 12, 1 December 2026. A proposal. Each section says which parts
the owner has decided and which are proposed here. The
[examples](examples/) are the language as this sketch would have it.
Earlier sketches are in this branch's history. Of the compiler there is
the front end, in [crates](crates/): the grammar, the parser and each
module's top level. The type checker is a sketch of its own,
[doc/checker.md](doc/checker.md).*

Resin is a pure functional language with effect handlers. Its compiler
emits Rust, and `rustc` builds that for WebAssembly's linear memory or
for the machine. The aim is C's control over memory with pure functions,
effect handlers and coroutines, and the ease of a language that has a
collector. Three sentences carry it:

1. **Values never change.** There is no assignment, no cell and no
   mutable field. An update takes a value and gives back a new one, in
   the same storage.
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

*Decided: dense structs, tuples written `(a, b)`, arrays whose length is
known when the program is compiled, no collector, no bare pointer into an
object, `Box` and `Ref`, `Span` as the read-only view of a run of values
in a `Vec` or an `Array` alike, the 64-bit memory, the names `Vec` and
`Str`. Proposed: the rest.*

| Type | Storage |
| --- | --- |
| `i8`…`i64`, `u8`…`u64`, `f16`, `f32`, `f64`, `bool`, `char` | Their bytes. |
| `struct` | Its fields in declaration order, each at its natural alignment, as in Go or C. A struct inside a struct or an array is inline. |
| `enum` | A tag, then room for its largest case, inline. |
| `(A, B)` | A tuple: its parts side by side, as a struct's fields are. `()` is the empty one. |
| `Array(T, n)` | `n` values of `T` side by side, inline, where `n` is known when the program is compiled. |
| `Box(T)` | One pointer to a `T` on the heap, which the box owns. It is laid out as a `Vec` of one. |
| `Vec(T)` | One pointer to a buffer of `T`, side by side, which it owns. Its length is known when it is made. |
| `Ref(T)` | Two 64-bit words: 48 bits for the address of a stamped object (a `Box`'s, a `Vec`'s, or a spilled local), 48 for the offset of a `T` in it, 32 for the stamp the object had. A reference checked when it is used. |
| `Span(T)` | A `Ref` to its first element, a length and a stride: thirty-two bytes. A read-only view of a run of `T` inside one stamped object. |
| `String`, `Str` | Library structs around a `Vec(u8)` and a `Span(u8)`, made only from bytes checked to be UTF-8. |
| `Fn(A) E -> B`, `FnOnce(A) E -> B` | One pointer to a closure: its code and what it captured, which it owns. |

- **A type cannot contain itself inline.** Recursion goes through `Box`:
  `enum List(T: Type) = Empty | Cons(T, Box(List(T)))`.
- **An array's length is part of its type**, written as a number or as a
  parameter, `for (T: Type, n: usize)`. A function over arrays of any
  length is copied once for each length it is used at, as a generic
  function is for each type. Lengths are not computed: there is no
  `Array(T, n + m)` yet.
- **No bare pointer points into the middle of anything.** An owning
  pointer is always to the start of a heap object. A `Ref` names a
  stamped object and an offset, so it is checked against the object's
  stamp.
- **A `Span(T)` is the one way to read a run of values** *(decided; the
  details proposed)*. It views all of a `Vec`, part of one, or an `Array`
  wherever it lies, and a function that only reads takes one whatever the
  run lies in. `whole(xs)` is the span of everything in a `Vec` or an
  `Array`, `span(s, start, length, stride)` narrows one, `at(s, i)` reads
  an element and `length(s)` counts them. The stride counts elements, so
  every other element is a span. A `Vec` is still what is handed over to
  be extended: it may move, and every span into it is then stale.
- **Text needs nothing of its own.** A `String` is a struct around a
  `Vec(u8)`, and a `Str` one around a `Span(u8)`. Both are library types,
  made only by functions that have checked the bytes are UTF-8. Text is
  read through a `Str`.
- **The 64-bit memory is the WebAssembly target.** There is no 32-bit
  path, and a native build has the same layout.
- **Layout is the interface to the GPU and the runtime.** A `Vec` of a
  struct of scalars is those bytes, contiguous. `bytes_of(vertices)` is a
  `Span(u8)` over the same storage, and an upload copies nothing
  ([gpu.resin](examples/gpu.resin)).
- **Unused bytes are zero.** The padding between fields, and the room an
  enum's smaller cases leave over, are written as zero when a value is
  made. `bytes_of` takes plain data only: scalars and aggregates of them.
  So it never shows what the storage held before, nor an address.

## 2. Owning and referring

*Decided: values are affine; `Box` owns; `Ref` is a borrow checked at run
time by a stamp, in two words: a 48-bit address, a 48-bit offset and a
32-bit random stamp; it points into a `Box`, a `Vec`, or a local spilled
to a shadow stack behind the same stamp; what it points at is
immaterial, so a `Ref(Vec(T))` is nothing special; the stamp changes when
its object is consumed; a `Ref` keeps its stamp where a header's never
lies; there is no mark bit; a stale `Ref` stops the program and cannot be
asked whether it is stale; only built-in operations read through an
owner; a `Box` and a `Ref` may both be sent to another thread. Proposed:
the rest.*

**Owning.**

- **Small values copy.** A scalar, and a struct, enum, tuple or array made
  only of scalars, is `Copy`: using it copies it.
- **Everything else moves.** Using a `Box`, a `Vec`, a `String`, a
  closure, or anything that holds one hands it over, and the old name is
  finished. Using it again does not compile.
- **Letting go frees.** A value that is never handed over is dropped where
  its name ends: its storage is freed, after what it owns. Dropping is not
  an effect, and no program writes it.
- **An update is always a store.** `{ v with x = e }` and `set(xs, i, v)`
  take the value and give it back. It had one owner, so nothing else could
  be looking, so the store happens where it lies. There is no count to
  consult and no copy to fall back to.
- **An update can use what it replaces.** In `{ v with x = e }`, `e` may
  take `v.x`: the field is about to be replaced, so handing it over
  leaves no gap, as in `{ s with items = append(s.items, more) }`.
  `replace(xs, i, v)` gives back the `Vec` and the element that was at
  `i`. Without these, an element that owns something could be dropped
  but never changed.
- **Taking apart.** `match v with` on a value the match owns hands each
  arm the parts it binds, and `v` is finished. `unbox(b)` gives what the
  box held and frees the box.
- **`copy(x)`** makes a second one, as deep as `x` owns. Nothing else
  duplicates a heap object. A closure or a continuation has no copy: its
  type does not say what it holds, and a second `FnOnce` would run twice.

**Reading without owning.**

- **Through its owner.** `b.x`, `at(xs, i)` and `length(xs)` read a value
  where it lies without taking it, and a path such as
  `at(xs, i).position.x` reads through several. The compiler lends the
  place to that one operation; no type names the loan and nothing can
  keep it. A `Copy` part comes out as a copy. A part that is not `Copy`
  can be read further by a longer path, and is taken only by taking the
  whole apart. Only these built-in operations read this way: a function a
  program defines takes a `Ref`.
- **Through a `Ref`.** A `Ref(T)` points at a `T` inside something that
  begins with a stamp: a `Box`, a `Vec`, or a spilled local. `ref(b)` is
  a `Ref` to what the box `b` holds, `ref(at(xs, i))` to an element of
  the `Vec` `xs`, `ref(x)` to a local, and `ref(b.position)` to a part of
  any of them. A `Ref` is `Copy`, may be stored, returned and captured,
  and keeps nothing alive.
- **Two words.** A `Box` is laid out as a `Vec` of one. Both begin with
  a 32-bit stamp, and so does a spilled local. A `Ref` holds the object's
  address in 48 bits, the offset of what it points at in 48, and the
  stamp it saw in 32. Using a `Ref` loads the object's stamp and
  compares: one load, one comparison and one branch before the read.
- **A local that is referred to is spilled** *(decided; the rules
  proposed)*. It lies on a shadow stack behind a stamp of its own, as a
  `Box`'s value lies on the heap, so `ref(x)` and `whole(x.cells)` need
  no `box` and allocate nothing. Once the local is gone the stack is free
  to be written over, and a `Ref` that outlives its local is stale like
  any other. Each thread has one shadow stack. A function that can be
  suspended keeps its spilled locals in its saved frame instead: that
  frame is the suspended computation's own stack, and it is not on the
  thread's.
- **What a `Ref` points at is immaterial.** The check is on the object
  that holds it. A `Ref(Vec(T))` is where a `Vec`'s one word lies, in a
  `Box`, in another `Vec` or in a spilled local, and is checked like any
  other. A function that reads a run still takes a `Span`, and
  `whole(xs)` is the span of a whole `Vec`.
- **A function that only reads takes a `Ref`**, or a `Span` for a run.
  `sum(ref(xs))` leaves `xs` with its owner. Reading a part through a
  `Ref`, by a path or a `match`, gives a copy if the part is known to be
  `Copy` and a `Ref` to it otherwise. A part that is a `Box(T)` gives a
  `Ref(T)` into that box. So generic code has a type for every part.
- **A use that lasts is checked for as long as it lasts.** Calling a
  closure through a `Ref` is the one use that takes time, and the closure
  can be dropped meanwhile: by a clause answering an operation it
  performs, or by its own body when the call hands it its owner. So a
  closure called through a `Ref` reads what it captured through that
  `Ref`, checked like any other read. The compiler leaves a check out
  when nothing since the last one could have consumed the closure: no
  call and no drop. A call through the owner needs no check, and may not
  hand that owner over.
- **A `Ref` answers no question about itself.** Nothing asks whether one
  is stale. A function that answered differently before and after someone
  else dropped the object would not be a function of its arguments. For
  the same reason a `Ref` is not compared, ordered, hashed or printed: it
  has no `Eq` and no `Repr`, and `bytes_of` refuses a type that holds one.

**The stamp.** *(Decided: it is random, it changes when its object is
consumed, and a `Ref` cannot match itself. Proposed: the rest.)* A `Ref`
passes its check when the stamp at its address is the one it remembers.

- **A stamp is drawn at random** when its object is made, by a generator
  the runtime keeps. That tells a new object from an old one at the same
  address.
- **Consuming an object changes its stamp.** A random stamp alone is not
  enough. A dead object's stamp is still in memory until something
  writes over it. And after an update in place the address and the stamp
  are both as they were, so a `Ref` would read a value that had changed
  under it. So one store changes the stamp where the object stops holding
  the value a `Ref` saw: where it is dropped, updated in place or taken
  apart, and where a spilled local is handed over, since the value has
  left that place. The compiler knows every such place, because every
  value has one owner. Nothing is tracked and nothing is counted.
- **So a `Ref` always means the one value it was made from**, or the
  program stops with `stale reference`. A `Ref` to a part goes stale with
  its object: an update anywhere in a `Vec` ends every `Ref` and `Span`
  into it. A debug build says where the object was consumed.
- **Handing a `Box` or a `Vec` over changes nothing.** That moves one
  pointer. The object, its stamp and every `Ref` into it are as they
  were.
- **A stale `Ref` cannot match itself.** A `Ref`'s own bytes are the one
  place a stamp is ever copied to. If a copy of a stale `Ref` came to lie
  where its object's stamp had been, the check would compare the copy
  with itself and pass. So a header keeps its stamp in the low half of an
  aligned word, and a `Ref` keeps its stamp in the top sixteen bits of
  each of its two words, above the address and the offset. The two never
  line up.
- **The check is a matter of odds.** A stale `Ref` passes only if the
  word it compares against, which may by then be anyone's data, equals a
  32-bit number the program has no way to learn: about one chance in
  2^32. While its object lives the check is exact, short of 2^32 updates.
- **What it costs.** Taking a `Ref` writes nothing: there is no mark and
  no count. An update costs a store to the stamp beside its own, and a
  run of updates with no use of a `Ref` between them changes it once.
- **The store must happen.** Nothing reads a dead object's stamp again as
  far as an optimiser can tell, so it would delete the store. The emitted
  code makes it one that cannot be deleted.
- **The memory stays the runtime's.** The heap and the shadow stack are
  built on Rust's allocator. The runtime takes memory from it in pieces
  and reuses what is freed inside them, but never hands a piece back. So
  comparing against a dead local or a freed object reads a word that is
  still there. To `rustc`, reading a dead Rust local or a freed Rust
  allocation would be undefined.

**Across threads.** A `Box` and a `Ref` may both be sent *(decided, with
the race accepted)*, so one thread can use a `Ref` while another consumes
its object. Nothing is written through a `Ref`, so the thread that loses
the race writes nowhere. The destructor is not the only writer, though:
an update is a store by the owner, and freed memory is written by
whoever is handed it next. So the loser can read a value half updated,
or memory that now holds something else: a tag no case has, a length
that is too long, text that is not UTF-8. That is a wrong answer or a
stopped program and never a stray write, as long as nothing trusts what
a `Ref` read. `match` and `copy` through a `Ref` stop on a tag no case
has, and the runtime checks the text it is handed. Threads are not in
the first compiler, and those rules are due when they arrive.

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

Integer arithmetic is checked: an overflow stops the program, as a failed
bounds check does. `wrapping_add` and its kin wrap.

Rows are checked as the Scheme prototype checks them (PR #1048,
`doc/book/snail-scheme/effects.md`): each top-level definition states its
row; a lambda's row is the least that its body needs; a function value
fits wherever a row with at least its labels is expected; a row ends in at
most one row variable, `E: Effect`.

A row holds an effect's name once: `Yield(i64)` and `Yield(String)`
cannot both be in one row.

## 4. Effects and handlers

*Decided: the body comes first and its clauses after `with`; every clause
is a `fun` with its types written; a clause that takes control says so
where its row is written, and its value is then the `handle`'s; resuming
happens at most once; `continue` is a keyword and `return` is not one; a
handler's state is `var`s that its clauses read and that
`continue(answer) with name = value` rebinds; cheap tail resumption; the
name `finish`. Proposed: the rules below.*

```
effect Exn =
    raise: Fn(message: String) -> Never

effect Yield(T: Type) =
    yield: Fn(item: T) -> ()
```

`handle body with clauses` runs `body` with one clause for each operation
of one effect. The clauses name the operations; no label is written. So
an operation's name must mean one effect where it is used: when two
effects in scope share one, it is written `Exn::raise`. No operation is
named `finish`.

```
def parsed(text: Str) -> Result(i64, String) =
    handle parse(text) with
        fun finish(value: i64) -> Result(i64, String) = Result::Ok(value)
        fun raise(message: String) Return -> Result(i64, String) =
            Result::Err(message)
```

**A clause answers its operation.** Its name, parameters and result are
the operation's, written out. It runs where the operation was called,
like a function call: nothing is captured and no frame is saved.
`continue(answer)` as its last act is the same as ending in `answer`, and
is where the handler's state is rebound, below.

```
fun next() -> i64 = 5
```

**A clause that takes control says so where its row is written.** Its
value is then the value of the whole `handle`, so its result type is the
`handle`'s and not the operation's.

- **`Return`**: the rest of the body is abandoned. Its frames are freed
  with what they owned; none is saved.
- **`Continue`**: the rest of the body is saved, and the clause may use
  `continue` once anywhere, not only as its last act. `continue(answer)`
  runs the rest of the body with `answer` as the operation's value, and
  gives back what the `handle` then evaluates to. A lambda that uses it
  is an `FnOnce`, which may be kept and called after the `handle` has
  returned. That is a coroutine:

  ```
  enum Step(T: Type) =
      | Done
      | Next(T, FnOnce() -> Step(T))

  for (T: Type)
  def start(produce: FnOnce() Yield(T) -> ()) -> Step(T) =
      handle produce() with
          fun finish(done: ()) -> Step(T) = Step::Done
          fun yield(item: T) Continue -> Step(T) =
              Step::Next(item, || continue(()))
  ```

- **They are marks, not labels.** No function's row holds `Return` or
  `Continue`, and a clause is given nothing that could leave the `handle`
  from somewhere else. Sketch 6 handed it a `return` function, which
  could be kept in a lambda and called after the `handle` was gone.
- **A clause answers or takes control, not one on some paths and the
  other on others.** One that usually answers and sometimes has to leave
  performs an operation of its own, such as `raise`. A clause runs
  outside its `handle`, so that goes to a `handle` around it, where a
  `Return` clause is waiting.

So what a clause writes says what it costs. No mark is a call. `Return`
unwinds. `Continue` captures.

**`finish`** is the clause for a body that comes to its end: it is handed
the body's value and gives the `handle`'s. Without one, the body's value
is the `handle`'s.

**State.** A handler may declare `var`s before its clauses. Each starts
from a value. The clauses read them, and a clause says what they are from
then on where it resumes:

```
for (A: Type, E: Effect)
def counted(body: FnOnce() Counter + E -> A) E -> (A, i64) =
    handle body() with
        var count: i64 = 0
        fun finish(value: A) -> (A, i64) = (value, count)
        fun next() -> i64 = continue(count) with count = count + 1
```

```
for (A: Type)
def buffered(out: Output, limit: u64, body: FnOnce() Write + IO -> A) IO -> A =
    handle body() with
        var held: Vec(u8) = empty()
        fun finish(value: A) IO -> A = (write_all(out, whole(held)); value)
        fun write(bytes: Span(u8)) IO -> () =
            let all = append(held, bytes) in
            if length(all) < limit then continue(()) with held = all
            else (write_all(out, whole(all)); continue(()) with held = empty())
```

- **Nothing is assigned.** `continue(answer) with name = value` says what
  a `var` is for the rest of the body, as `{ v with x = e }` says what a
  field is in the new struct. Several are separated by commas, and one
  that is not named keeps its value.
- **Inside a clause a `var` is an ordinary name.** It means one value for
  the whole clause, so a lambda that mentions it captures that value like
  any other. Only the handler's own clauses see it.
- **It is affine like any name.** A clause that takes a `var` that is not
  `Copy` names it in `with` where it resumes, or does not compile.
  `held = append(held, bytes)` is a store into the same buffer.
- **Without `Continue`, a clause that rebinds is a call and a store.**
  Nothing is captured.
- **`finish`** sees the `var`s as the body left them. Nothing outside the
  `handle` does, so what should outlive it goes into its value.

This is state passing, and it reads as state passing: each clause is a
function from the `var`s and its arguments to its answer and the `var`s.
It is a clause's tail call back into its caller, with the handler
rebound. A function that uses such a handler inside itself has the empty
row: local state costs purity nothing.

**The rest.** Handlers are deep: the rest of the body runs under the same
`handle`. The nearest `handle` of an effect answers. A clause runs outside
its own `handle`, so an operation it performs goes to the next one out.
Clauses end as a `match`'s arms do, so a `handle` nested in a clause is
parenthesised.

**References and suspension.** A frame saved for `continue` may hold a
`Ref`. It is checked when the frame runs again, like any other use, so no
rule relates borrows to suspension.

**Lowering.** A function that may be suspended is emitted as an
`async fn`, and its state machine is the continuation: each frame is the
live values of one function at the call it was waiting on, `continue`
owns the chain, and dropping it frees them with what they owned. An
answering clause is found on a stack of the handlers around the call and
called directly. Whether a clause takes control is written on the clause
and not on the effect, so the compiler, which sees the whole program,
decides from the handlers which functions have to be `async`.

## 5. The compiler, the runtime and their boundary

*Decided: the compiler emits Rust, and `rustc` is the back end; mutation
and effects stay in Rust. Proposed: the details.*

- **The compiler emits Rust.** `rustc` lays out the structs, drops what
  is owned, copies generic functions and optimises. A program builds for
  the 64-bit WebAssembly target on a pinned nightly toolchain, and for
  the machine it is on with nothing more. The runtime is a Rust crate the
  emitted code links.
- **What a function becomes** *(proposed, from the spike)*. A function is
  a plain `fn` when nothing it performs can take control: the empty row,
  `IO`, and effects whose every handler only answers. Any other is an
  `async fn`. Rows say which is which, so pure code pays nothing.
- `extern name: Fn(...) IO -> ...` declares a function of the runtime,
  and the emitted code calls the Rust function it names. The runtime
  shares the program's memory, so it reads a `Span(u8)` where it lies.
- **The runtime owns everything that changes:** the task queues and
  timers, random number generators, ports and their buffers,
  GPU objects. A program holds `Ref`s or opaque handles to them, and every
  operation on one has `IO` in its row. Nothing in a program must be
  released by hand: a resource is released by an operation on what owns
  it.
- **Waiting** *(proposed)*. A task waits by an operation whose handler is
  the runtime: the runtime is handed the task's continuation, owns it, and
  resumes it on a later turn. Nothing else about tasks is in the language.
- **Arenas.** `Arena(T)` owns values of `T` in one buffer; adding one
  gives back the arena and a `Handle(T)`: an index, the arena's id, and
  the stamp of the place at that index. Removing an element turns its
  place's stamp over, so a handle to it stops the program instead of
  finding whatever was added there next. A handle is to an arena's
  element what a `Ref` is to a heap object.

**What the spike measured** (branch `spike/rust-backend`,
`spikes/rust-backend/REPORT.md`, against sketch 5). Every handler of that
sketch runs as emitted Rust, with about 500 lines of runtime for the
effects, clean under Miri. An edit to a 50,000-line program rebuilds in
under a second.

- An answering clause costs 2.4 ns, the same under one frame or twenty: a
  chain of `async fn`s that does not suspend is inlined into one.
- A suspension is not optimised away. A `Continue` resumed at once costs
  10 to 13 ns, and each resume walks down the chain again.
- A recursive `async fn` boxes its future, so every effectful recursive
  call allocates, suspended or not.
- A closure with a non-empty row returns a boxed future. `map` with a
  callback that performs one operation costs 20 ns and two allocations an
  element, against 2.8 ns and none when pure.
- A function generic in its row is emitted twice.
- Every read through a `Ref` is `unsafe` in the emitted code, so the
  program's memory safety is this compiler's to get right.

## 6. Functions, traits and the rest of the surface

The syntax, modules, traits with `Self` and associated types, `for (...)
where (...)`, `[derive(...)]`, `?` and generated libraries are the signed
resin spec, but for `handle`, which is as section 4 has it, and lambdas.

**The prelude** is in scope everywhere: the scalar types and their
conversions, `Box`, `box`, `unbox`, `Ref`, `ref`, `copy`, `String`,
`Str`, `Option` and `Result`. Everything else is imported.

**A generic function is copied once for each use**, so it may not call
itself at a type that grows with each call. The copies would never end,
and the compiler refuses it.

**A lambda is written `|x| x + 1`**, and `||` when it takes nothing
*(decided)*. There is no `|` operator, so a bar after an expression can
only start the next `match` arm, and a bar where an expression starts can
only be a lambda. Then `fun` means one thing: it implements something
already declared, a trait's member in an `impl` or an operation in a
`handle`.

**`xs:append(more)` is `append(xs, more)`** *(decided)*. It is a second
way to write a call and nothing more: there are no methods. The colon
touches the name, which is how it is told from the colon of `x: T`.

**Two function types** *(proposed)*. Calling an `Fn(A) E -> B` reads it,
so it may be called any number of times, through its owner or a `Ref`.
Calling an `FnOnce(A) E -> B` hands it over. An `Fn` fits where an
`FnOnce` is expected. A closure that gives away something it captured is
an `FnOnce`, and so is one that uses `continue`. Both are types, not
traits: every closure is one pointer, so one type serves all closures of
a signature, and a list of callbacks needs no trait objects. A top-level
function used as a value is a closure that captured nothing and is never
freed, so a `Ref` to one is never stale.

A closure owns what it captures. Capturing a `Copy` value copies it,
capturing anything else moves it in, and a closure that should only look
captures a `Ref`.

## Left out on purpose

- Assignment, cells, mutable fields, and a `Mut` effect.
- A collector, and reference counts: no `Arc`, no `Weak`.
- A borrow checker and lifetimes.
- Bare pointers into objects.
- The 32-bit memory.
- Macros, quotation and symbols.
- Continuations that run twice.
- Trait objects, supertraits and methods.

## What this bets on

- **Memory safety by odds.** A stale `Ref` is caught unless a 32-bit
  number matches by chance, and across threads a lost race can read a
  value that is half updated. Neither can write where it should not. The
  owner's judgement is that this is enough in practice. It has not been
  tested.
- **`rustc` making the emitted code fast.** The spike measured handlers,
  not programs. Nothing of any size has been compiled.
- **`async` for every function that can be suspended.** Effectful
  recursion and effectful closures allocate on each call until something
  better is built.
- **A design that has moved since it was last attacked.** Two adversarial
  readings each found holes, in sketches 4 and 6. The `Ref`, spilled
  locals and a handler's state have all changed since. A third reading,
  of this sketch, found twelve more, [below](#found-by-the-third-reading),
  and none is repaired here.

## Proposed, not yet decided

Whatever a section's head does not list as decided is this sketch's own.
The parts most worth a second look:

1. **Parts through a `Ref`** (section 2): a copy if the part is known to
   be `Copy`, a `Ref` otherwise, and a `Ref(T)` into the box for a
   `Box(T)`.
2. **Updates that use what they replace** (section 2): the field taken in
   `{ v with x = e }`, and `replace`.
3. **A closure called through a `Ref`** reads what it captured through
   that `Ref` (section 2).
4. **How a stamp changes** (section 2): by a step and not a second draw,
   in memory the runtime never hands back.
5. **Checked arithmetic in every build** (section 3). Rust leaves the
   check out of release builds unless asked, and then a debug and a
   release build could disagree.
6. **A clause answers or takes control, never both**, and the rules for
   `var` (section 4).
7. **Which functions become `async`**, tasks that wait through the
   runtime, and an arena's handles (section 5).
8. **Two function types**, the prelude, and no recursion at a type that
   grows (section 6).

## Found by the third reading

*An independent adversarial reading of sketch 12, on 1 December 2026.
Nothing above was changed for it. Each finding is a hole in the rules as
they are written, with the smallest repair its reader proposed. The
repairs are proposals. Findings 1 to 4 need no luck: a program the rules
accept reads or frees memory wrongly every time it runs.*

1. **A `handle` with a `Continue` clause can outlive the function it is
   written in, and its body still reads that function's locals.** A
   function owns `table` and evaluates
   `handle (yield(1); yield(at(table, 0))) with ...`, whose `yield`
   clause gives back `|| continue(())`. The function returns and drops
   `table`; calling the lambda resumes the body, which reads it. Nothing
   says what a `handle`'s body and clauses capture. *Repair:* they
   capture what they mention as a lambda does, by copy or by move, and
   the continuation owns it.
2. **An update's stamp changes too late.** In
   `{ bag with items = append(bag.items, more), count = size(r) }`, `r`
   is a `Ref` to `bag`. `append` has taken `bag.items`, but the stamp
   changes only at the store, so `size(r)` passes its check and reads a
   buffer that may have moved. *Repair:* the stamp changes where the
   first part is taken, before the rest of the update runs, and before
   the arms of a `match` that takes a spilled local apart. The rule
   underneath: while a holder's stamp is unchanged, everything it owns is
   alive and unchanged. So "a run of updates changes it once" may not
   move the change past a call.
3. **What a closure captured lies in no stamped object.** Section 2
   names three: a `Box`, a `Vec` and a spilled local. A closure called
   through a `Ref` can call a closure it captured and hand it the owner
   of both. That frees the inner closure's captures while it runs, and
   the rules can be read to leave its reads unchecked. *Repair:* what a
   closure captured begins with a stamp, as in the spike, and a closure
   checks its own after any call or drop. A `ref` to something captured
   then has an object to name.
4. **A `var` that is not `Copy` can be read after it is gone, and freed
   twice.** A `Continue` clause that reads `held` after its
   `continue(())` has returned reads state the finished body has given
   up. A clause that takes `held` and then raises instead of resuming
   leaves the handler's place still holding it, and both are dropped.
   *Repair:* state passing, taken literally. A clause receives the
   `var`s by value. Taking one empties its place until `with` refills
   it. `continue` hands back every `var` the clause still holds, named
   in `with` or not, so one that is not `Copy` cannot be used after it.
   A lambda that holds `continue` captures them.
5. **`rustc` does not keep unused bytes zero.** It promises nothing about
   padding or the room after an enum's smaller case, and by default it
   reorders fields. So `bytes_of` can show what the memory held before:
   an address, an old element, or a stamp, which the odds assume no
   program can learn. *Repair:* emit `#[repr(C)]` with the padding
   written as fields, or let `bytes_of` take only types with no padding
   and no enum. A `Vertex` still qualifies.
6. **A suspended function's spilled locals are in `rustc`'s memory.**
   Section 2 keeps them in the saved frame, which is an `async fn`'s
   state: on the native stack, or boxed by Rust's allocator. Checking a
   stale `Ref` against one reads what the same section calls undefined.
   *Repair:* a saved frame takes its spill area from the runtime's own
   memory and gives it back, with the stamp changed, when it is dropped.
7. **A stale `Ref` to a closure buys a jump, not a wrong answer.**
   Calling through a `Ref(Fn(...))` loads a code pointer through it. A
   lost race between threads, or the one chance in 2^32, then jumps
   anywhere, so "neither can write where it should not" is false as
   written. A `Ref` torn between two threads' writes passes on sixteen
   bits. *Repair:* closures are called by a checked index into a table
   for their signature; a `Ref` to something that holds a closure is not
   sent; the runtime names what it changes by handles and not by `Ref`.
8. **Which functions are plain is not decided one effect at a time.**
   Section 4 tells an answering clause that sometimes has to leave to
   `raise`. Then a function that performs only that clause's effect is a
   plain `fn`, and the outer `Return` has to abandon its frame, which a
   plain Rust `fn` cannot be. *Repair:* a fixed point: an operation can
   take control if a handler of it does, or if an answering clause of it
   performs one that can. Waiting needs a label of its own, since `IO`
   is listed as plain.
9. **`continue` can run twice through a local `def`.**
   `def rest() -> List(T) = continue(()) in (rest(), rest())`. The rule
   speaks of lambdas only. *Repair:* `continue` is an affine name, and
   whatever mentions it, a lambda or a local `def`, captures it by move.
10. **A tail call that hands on a `Ref` to a local always stops.** In
    `def trace(m: Mat4) -> f32 = total(whole(m.cells))` the frame is
    reused before `total` runs, so `m` is gone. *Repair:* a call is a
    tail call only when no spilled local of its caller is alive. Which
    tail calls an `async fn` can make is not said either: `rustc` has
    none there.
11. **An arena's `Handle` is plain data that holds an id.** It can be
    printed, ordered and passed to `bytes_of`, so a pure function can
    answer differently on each run. *Repair:* treat it as a `Ref` is
    treated, but for `Eq`.
12. **Rules too loose to build from.**
    - Whether `ref(x)` of a local `x: Box(U)` is a `Ref(U)` or a
      `Ref(Box(U))`, and the same for a part of type `T` in generic
      code.
    - What `ref` and `whole` accept: `whole([1.0, 2.0])`, `ref(f(x))`,
      and how long such a temporary lives.
    - Whether a `var` can be referred to, and whether rebinding one
      changes a stamp.
    - How a mark and a row are written together: `Return + IO`?
    - `append(xs, whole(xs))`: whether the runtime reads the span before
      it updates the `Vec`.
    - `bytes_of` a span with a stride.
    - Whether a string literal allocates: `"#ff0000"` is used as a
      `String`.
    - Stamped objects section 2 does not list: top-level functions used
      as values, and the runtime's own objects.
    - How a stamp steps, and that the step cannot bring it to a number
      the generator draws later.

**What it could not break.** A stale `Ref` meeting a copy of its own
stamp, but through findings 5 and 6. A held value changing with no stamp
change, but through findings 2 to 4. A `Ref` to a local that is returned,
captured or carried into the next turn of a loop: it always stops and
never reads wrongly. One shadow stack for a thread that runs coroutines.
A span's bounds, strides and narrowing. `continue` run twice by any route
but finding 9.

**This sketch's reading of them.** All twelve stand. Findings 1, 2, 4, 9
and 10 are rules for the checker and cost nothing at run time. Findings
3, 5, 6 and 8 change what is emitted. Finding 7 withdraws a claim: with
closures called through a table, a stale `Ref` again cannot do more than
read wrongly. None asks for a decided thing to be undone. Findings 2, 3
and 4 each make one more exact: when a stamp changes, which objects have
one, and where a `var` lives.

**The owner's answers so far, 1 December.**

- Finding 3: agreed. A closure is a boxed object like the other two, a
  `Box` and a `Vec`, and begins as they do.
- Finding 5: `#[repr(C)]`, with the padding written out.
- Finding 11: agreed.
- Finding 12: a reference to a `Box(U)` is a `Ref(U)`, and a `var` can
  be referred to.
- An `if` with no `else` is a syntax error.
- Findings 2, 6, 7 and 10 led him to ask whether a `Ref` should be
  counted instead of stamped, so that consuming an object while anything
  refers to it stops the program. That, and how a handler's state is
  written (finding 4), are open. Sections 2 and 4 are not rewritten
  until they are settled.

## The order of work

1. This sketch, which the owner reviews next. The third adversarial
   reading is done; its findings are above and await him.
2. The tree-sitter grammar, with a corpus. Done, by hand:
   `crates/tree-sitter-resin/grammar.js`.
3. The compiler in Rust, emitting Rust. Its front end is `crates/resin`:
   `source`, `feedback`, the AST, `parse`, `load` and `scope`, which
   hands the type checker each module's top level. The checker is
   sketched in [doc/checker.md](doc/checker.md), which ends in what the
   owner has to decide before it is built. Then a slice at a time, each
   ending in programs that run natively and on Node and print what they
   should:
   1. scalars, functions and tail calls;
   2. structs, enums, tuples, arrays and `match`, with their layout;
   3. `Box`, `Vec`, strings, moves and drops;
   4. `Ref`, stamps and spans;
   5. closures, `Fn` and `FnOnce`;
   6. generics and traits, by one copy per use;
   7. rows, then handlers: answering clauses, state, `Return`, `Continue`;
   8. `extern`, the runtime, and tasks.
4. The standard library, brought over as programs need it.
5. The GPU, and the first application.

**What comes over from `snail-scheme`:** its test programs' expected
output as fixtures; the row rules of PR #1048; the spike's runtime as the
start of this one; the Rust runtime crates and the wgpu host; the WGSL
kernels and the tensor library's design; the hosts' JavaScript. Last
Mile, Hearsay and IYGTW are not ported, and neither is the sockets stack.
