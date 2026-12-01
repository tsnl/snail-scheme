# Resin

*Sketch 9, 1 December 2026. A proposal: no compiler exists. Each section
says which parts the owner has decided and which are proposed here. The
[examples](examples/) are the language as this sketch would have it.
Sketch 1 counted references; the later ones own. Sketch 7 answered two
adversarial readings and a spike, and sketch 8 made Rust what the
compiler emits. This one makes `Span` the read-only view of a `Vec` and
an `Array` alike. How a handler keeps state is not settled.*

Resin is a pure functional language with effect handlers. Its compiler
emits Rust, and `rustc` builds that for WebAssembly's linear memory or
for the machine. Three sentences carry it:

1. **Values never change.** There is no cell and no mutable field. An
   update takes a value and gives back a new one, in the same storage.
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
in a `Vec` or an `Array` alike, the 64-bit memory. Proposed: the name
`Vec`, and the rest.*

| Type | Storage |
| --- | --- |
| `i8`…`i64`, `u8`…`u64`, `f16`, `f32`, `f64`, `bool`, `char` | Their bytes. |
| `struct` | Its fields in declaration order, each at its natural alignment, as in Go or C. A struct inside a struct or an array is inline. |
| `enum` | A tag, then room for its largest case, inline. |
| `(A, B)` | A tuple: its parts side by side, as a struct's fields are. `()` is the empty one. |
| `Array(T, n)` | `n` values of `T` side by side, inline, where `n` is known when the program is compiled. |
| `Box(T)` | One pointer to a `T` on the heap, which the box owns. It is laid out as a `Vec` of one. |
| `Vec(T)` | One pointer to a buffer of `T`, side by side, which it owns. Its length is known when it is made. |
| `Ref(T)` | Two 64-bit words: 48 bits for the address of a `Box`'s or a `Vec`'s heap object, 48 for the offset of a `T` in it, 32 for the stamp the object had. A reference checked when it is used. |
| `Span(T)` | A `Ref` to its first element, a length and a stride: thirty-two bytes. A read-only view of a run of `T` inside one `Box` or `Vec`. |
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
  pointer is always to the start of a heap object. A `Ref` points into a
  `Box` or a `Vec` by naming the object and an offset, so it is checked
  against the object's stamp.
- **A `Span(T)` is the one way to read a run of values** *(decided; the
  details proposed)*. It views all of a `Vec`, part of one, or an `Array`
  held in a `Box` or in a `Vec`'s element, and a function that only reads
  takes one whatever the run lies in. `whole(xs)` is the span of
  everything in a `Vec` or an `Array`, `span(s, start, length, stride)`
  narrows one, `at(s, i)` reads an element and `length(s)` counts them.
  The stride is in bytes, so every other element is a span, and so is
  one field of every element. A `Vec` is still what is handed over to be
  extended: it may move, and every span into it is then stale. An
  `Array` held in a local has no stamp, so it is passed as itself or
  boxed to be viewed.
- **The 64-bit memory is the target.** There is one path, not two.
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
32-bit random stamp; it points into a `Box` or a `Vec` and nowhere else,
and there is no `Ref` to a `Vec` as a whole; there is no mark bit; a
stale `Ref` stops the program and cannot be asked whether it is stale;
only built-in operations read through an owner; a `Box` and a `Ref` may
both be sent to another thread. Proposed: the rest.*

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
- **Through a `Ref`.** A `Ref(T)` points at a `T` inside a `Box` or a
  `Vec`, and at nothing else. `ref(b)` is a `Ref` to what the box `b`
  holds, `ref(at(xs, i))` to an element of the `Vec` `xs`, and
  `ref(b.position)` to a part of either. A `Ref` is `Copy`, may be
  stored, returned and captured, and keeps nothing alive.
- **Two words.** A `Box` is laid out as a `Vec` of one, and both begin
  with a 32-bit stamp. A `Ref` holds the object's address in 48 bits, the
  offset of what it points at in 48, and the stamp it saw in 32. Using a
  `Ref` loads the object's stamp and compares: one load, one comparison
  and one branch before the read.
- **Nothing else is referred to.** A value held inline in a local has no
  stamp, so whoever wants to lend it boxes it, and nothing moves to the
  heap unseen. There is no `Ref` to a `Vec` as a whole. Its elements are
  referred to one at a time, and `whole(xs)` is a `Span` of all of them,
  which is what a function that reads a `Vec` takes.
- **Closures** *(proposed)*. A closure is a box of what it captured, so
  `ref(f)` refers to it as to any box.
- **Text needs nothing of its own.** A `String` is a struct around a
  `Vec(u8)`, and a `Str` one around a `Span(u8)`. Both are library types,
  made only by functions that have checked the bytes are UTF-8. Text is
  read through a `Str`, and there is no `Ref(String)`.
- **Consuming an object changes its stamp:** dropping it, updating it, or
  taking it apart. So a `Ref` always means the one value it was made
  from, or the program stops with `stale reference`. A `Ref` to a part
  goes stale with its object: an update anywhere in a `Vec` ends every
  `Ref` and `Span` into it. A debug build says where the object was
  consumed.
- **A function that only reads takes a `Ref`**, or a `Span` for a run.
  `sum(ref(xs))` leaves the box `xs` with its owner. Reading a part
  through a `Ref`, by a path or a `match`, gives a copy if the part is
  known to be `Copy` and a `Ref` to it otherwise. A part that is a
  `Box(T)` gives a `Ref(T)` into that box, and one that is a `Vec(T)`
  gives a `Span(T)`. So generic code has a type for every part.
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

**The stamp** *(proposed, but for its width)*. An object's stamp is drawn
at random when the object is made, by a generator the runtime keeps, and
stepped each time the object is consumed. Freed memory goes back to an
ordinary allocator, which may hand it out again at any size, to the
program or to the runtime.

- Taking a `Ref` writes nothing: there is no mark and no count.
- The check is a matter of odds. A stale `Ref` passes only if the word it
  compares against, which may by then be anyone's data, equals a 32-bit
  number the program has no way to learn: about one chance in 2^32. While
  its object lives the check is exact, short of 2^32 updates.
- An update costs a store to the stamp beside its own. A run of updates
  with no use of a `Ref` between them steps it once.
- Linear memory is never unmapped and never shrinks. Comparing against
  freed memory reads a word that is still there: there is no fault to
  catch.

Sketches 4 to 6 kept a 16-bit stamp exact by never letting its word hold
anything else. The adversarial reading broke that: a retired slot had no
value every stale `Ref` failed against, a buffer referred to and updated
each frame wrapped in eighteen minutes, and slots could never be merged.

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
where its row is written; resuming happens at most once; cheap tail
resumption. Proposed: that every clause has exactly its operation's
signature, `return` as a keyword, and the names `continue` and `finish`.
Unsettled: how a handler keeps state. `var` rebound by `<-` is what is
written here, question 5 has a newer idea, and nothing is decided.*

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
        fun raise(message: String) Return -> Never =
            return Result::Err(message)
```

**A clause is its operation, implemented.** Its name, parameters and
result are the operation's, written out, and its value is the
operation's answer. It runs where the operation was called, like a
function call: nothing is captured and no frame is saved.

```
fun next() -> i64 = 5
```

**A clause that takes control says so where its row is written.**

- **`Return`** lets the clause say `return value`: the whole `handle`
  evaluates to `value`, and the rest of the body is abandoned. Its frames
  are freed with what they owned; none is saved. On another path the
  same clause may still answer.
- **`Continue`** saves the rest of the body and hands it to the clause as
  `continue`. `continue(answer)` runs it with `answer` as the operation's
  value, and gives back what the `handle` then evaluates to. It is an
  `FnOnce`, so a second call does not compile, and it may be kept and
  called after the `handle` has returned. The operation is answered
  through `continue` or not at all, so the clause ends in `return`. That
  is a coroutine:

  ```
  enum Step(T: Type) =
      | Done
      | Next(T, FnOnce() -> Step(T))

  for (T: Type)
  def start(produce: FnOnce() Yield(T) -> ()) -> Step(T) =
      handle produce() with
          fun finish(done: ()) -> Step(T) = Step::Done
          fun yield(item: T) Continue -> () =
              return Step::Next(item, || continue(()))
  ```

- **`return` is a keyword, not a function.** It is written in the clause
  itself and never inside a lambda, so nothing can keep it and leave a
  `handle` that is gone, as sketch 6's `return` function could.
  `return value` has the type `Never`, which fits any result, so a clause
  that takes control keeps its operation's signature.
- **They are marks, not labels.** No function's row holds `Return` or
  `Continue`.

So what a clause writes says what it costs. No mark is a call. `Return`
unwinds. `Continue` captures.

**`finish`** is the clause for a body that comes to its end: it is handed
the body's value and gives the `handle`'s. Without one, the body's value
is the `handle`'s.

**State** *(unsettled and not a decision; question 5 has the other ways,
one of them newer)*. A handler may declare `var`s before its
clauses. Each starts from a value. Only that handler's clauses see it,
and they rebind it with `name <- value`:

```
for (A: Type, E: Effect)
def counted(body: FnOnce() Counter + E -> A) E -> (A, i64) =
    handle body() with
        var count: i64 = 0
        fun finish(value: A) -> (A, i64) = (value, count)
        fun next() -> i64 =
            let n = count in (count <- n + 1; n)
```

```
for (A: Type)
def buffered(out: Output, limit: u64, body: FnOnce() Write + IO -> A) IO -> A =
    handle body() with
        var held: Vec(u8) = empty()
        fun finish(value: A) IO -> A = (write_all(out, whole(held)); value)
        fun write(bytes: Span(u8)) IO -> () =
            let all = append(held, bytes) in
            if length(all) < limit then held <- all
            else (write_all(out, whole(all)); held <- empty())
```

Mutation is the handler's alone, and these rules keep it there:

- **A `var` is a name, not a place.** `count <- e` rebinds it. Nothing
  refers to one: a `Ref` points only into a `Box` or a `Vec`. It is not
  mentioned in a lambda, in a local `def`, or in a `handle` nested in a
  clause.
- **It is affine like any name.** Reading a `var` that is not `Copy`
  takes its value, and the clause gives it one again on every path before
  it ends. `held <- append(held, bytes)` is a store into the same buffer.
- **`continue` carries the `var`s.** The rest of the body runs with the
  values they have when `continue` is called or captured, and from there
  on the clause does not touch them. So a clause still running when its
  handler is asked again never sees them change under it.
- **An answering clause that rebinds a `var` is a call and a store.**
  Nothing is captured.
- **`finish`** sees the `var`s as the body left them. Nothing outside the
  `handle` does, so what should outlive it goes into its value.

This is state passing, written as assignment. Each clause is a function
from the `var`s and its arguments to its answer and the `var`s, and a
continuation runs at most once, so there is never a second copy to
disagree with. A function that uses such a handler inside itself has the
empty row: local state costs purity nothing.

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
*(proposed, on the owner's suggestion)*. Then `fun` means one thing: it
implements something already declared, a trait's member in an `impl` or an
operation in a `handle`, and `=` only ever follows a signature.

**Two function types** *(proposed)*. Calling an `Fn(A) E -> B` reads it,
so it may be called any number of times, through its owner or a `Ref`.
Calling an `FnOnce(A) E -> B` hands it over. An `Fn` fits where an
`FnOnce` is expected. A closure that gives away something it captured is
an `FnOnce`, and so is `continue`. Both are types, not traits: every
closure is one pointer, so one type serves all closures of a signature,
and a list of callbacks needs no trait objects. A top-level function used
as a value is a closure that captured nothing and is never freed, so a
`Ref` to one is never stale.

A closure owns what it captures. Capturing a `Copy` value copies it,
capturing anything else moves it in, and a closure that should only look
captures a `Ref`.

## Left out on purpose

- Cells, mutable fields and a `Mut` effect. Assignment too, unless
  section 4's `var` is taken, and then only to a handler's own.
- A collector, and reference counts: no `Arc`, no `Weak`.
- A borrow checker and lifetimes.
- Bare pointers into objects, and a `Ref` to anything but the inside of
  a `Box` or a `Vec`: not to a local, and not to a `Vec` as a whole.
- The 32-bit memory.
- Macros, quotation and symbols.
- Continuations that run twice.
- Trait objects, supertraits and method-call syntax.

## Open questions

1. **Names.** `Vec` for the sequence whose length is known when it is
   made, `Str` for a view of text, and `finish` for the clause of a body
   that comes to its end, are mine.
2. **Lambdas as `|x| x + 1`.** It parses: there is no `|` operator, so a
   bar after an expression can only start the next `match` arm, and a bar
   where an expression starts can only be a lambda. The cost is one
   character with three jobs, in `enum`, `match` and lambdas.
3. **Integer overflow.** The sketch has not said what `+` does at the end
   of an `i32`. Proposed: it wraps, as WebAssembly's arithmetic does, and
   `checked_add` and its kin give an `Option`.
4. **`Ref(T)` when `T` turns out to be a `Vec`.** Generic code that
   reads a part of type `T` is given a `Ref(T)`, and `T` may be
   `Vec(U)`. That `Ref` points at the `Vec`'s one word inside the `Box`
   or `Vec` that holds it, whose stamp covers it, so it is sound.
   Proposed: it exists there and `whole` of it is the `Span`, but no
   program makes one from a `Vec` it owns.
5. **A handler's state** *(unsettled)*. Whatever the spelling, the cheap
   answer keeps a value with the handler between operations and captures
   nothing. It has been written four ways:
   - a state parameter and a pair for a result, `handle body from start`
     (sketches 6 and 7), whose clauses no longer look like their
     operations;
   - `continue(answer, next)` as a clause's last act;
   - `var` rebound by `<-` anywhere in a clause, as section 4 has it;
   - the latest idea: `var`s that a clause only reads, rebound where it
     resumes, with `continue` as a keyword. Nothing is assigned anywhere,
     and a clause is visibly a function from the state to the answer and
     the next state:

     ```
     handle body() with
         var count: i64 = 0
         fun finish(value: A) -> (A, i64) = (value, count)
         fun next() -> i64 = continue(count) with count = count + 1
     ```

     `with` is as in `{ v with x = e }` and names the `var`, so several
     work. The owner's spelling was `continue(count) <- count + 1`.
     Without `Continue`, `continue` is a clause's last act and captures
     nothing. With it, `continue` may be used once anywhere, a lambda
     included.

   The way round it is no state in handlers at all. A handler with
   `Continue` turns the body into a stream of steps, as `start` does, and
   an ordinary function folds over them with the state as its parameter.
   That is pure and needs nothing new. It also suspends the body at
   every operation: about 25 ns and an allocation in the spike, against
   2.4 ns for an answer in place. State that has to be fast and has no
   business logic in it can live in the runtime instead.

## The order of work

1. This sketch. It has been read adversarially twice, and the owner has
   ruled on what that found.
2. The tree-sitter grammar, with a corpus.
3. The compiler in Rust, emitting Rust, a slice at a time, each ending in
   programs that run natively and on Node and print what they should:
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
