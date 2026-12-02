# Resin

*Sketch 20, 2 December 2026. A proposal. Each section says which parts
the owner has decided and which are proposed here. The
[examples](examples/) are the language as this sketch would have it.
Earlier sketches are in this branch's history: through sketch 12 a `Ref`
was checked against a random stamp and since sketch 13 it is counted;
through sketch 13 an owner was dropped for the program, and since
sketch 14 the program drops it. Since then the surface has moved: `&x`
and `r.*`, a dot for a type's members, `def` at the top level and `fun`
inside, `xs:append(more)` for a call, `a :? B` to ask whether something
belongs to a type or a trait, and a clause that is a `fun` or a `ctl`
over a state that is a `var`. In sketch 16 `Fn` and `FnOnce` were traits and no function
could be stored; they are types again. There are traits, and an `Arc`
for what several own. Through sketch 18 the compiler emitted Rust; it
emits WebAssembly itself now. Of the compiler there is the front end, in
[crates](crates/): the grammar, the parser and each module's top level.
The type checker is a sketch of its own,
[doc/checker.md](doc/checker.md).*

Resin is a pure functional language with effect handlers. Its compiler
emits WebAssembly for the linear memory, with no collector and no other
compiler under it. The aim is C's control over memory with pure functions,
effect handlers and coroutines, in a language that lets no value be
forgotten and none be used once it is gone. Three sentences carry it:

1. **Values never change.** There is no assignment, no cell and no
   mutable field. An update takes a value and gives back a new one, in
   the same storage.
2. **A function's row says what it asks of the world.** No row means pure:
   the result depends on the arguments alone, though the call may not
   return.
3. **Every value has one owner, and memory is laid out as written.** A
   struct's fields lie side by side; a heap object is freed where the
   program says. There is no collector, and a reference keeps nothing
   alive. What several own together is in an `Arc`, and that is written.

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
`Str`, unused bytes kept zero by `#[repr(C)]` with the padding written
out. Proposed: the rest.*

| Type | Storage |
| --- | --- |
| `i8`…`i64`, `u8`…`u64`, `f16`, `f32`, `f64`, `bool`, `char` | Their bytes. |
| `struct` | Its fields in declaration order, each at its natural alignment, as in Go or C. A struct inside a struct or an array is inline. |
| `enum` | A tag, then room for its largest case, inline. |
| `(A, B)` | A tuple: its parts side by side, as a struct's fields are. `()` is the empty one. |
| `Array(T, n)` | `n` values of `T` side by side, inline, where `n` is known when the program is compiled. |
| `Box(T)` | One pointer to a `T` on the heap, which the box owns. It is laid out as a `Vec` of one, and begins with a count of the `Ref`s to it. |
| `Vec(T)` | One pointer to a buffer of `T`, side by side, which it owns. Its length is known when it is made. The buffer begins with a count. |
| `Ref(T)` | Two words: where its object's count is, and where the `T` is. A counted reference: while one exists, its object cannot be consumed. |
| `Span(T)` | A `Ref` to its first element, a length and a stride: thirty-two bytes. A read-only view of a run of `T` inside one object. |
| `String`, `Str` | Library structs around a `Vec(u8)` and a `Span(u8)`, made only from bytes checked to be UTF-8. |
| `Fn(A) E -> B`, `FnOnce(A) E -> B` | One pointer to a closure: its code and what it captured, which it owns. A boxed object like the other two, with a count. |
| `Arc(T)` | One pointer to a `T` on the heap, which every `Arc` to it owns together. The object begins with two counts: of the `Arc`s to it, and of the `Ref`s. |

- **A type cannot contain itself inline.** Recursion goes through `Box`:
  `enum List(T: Type) = Empty | Cons(T, Box(List(T)))`.
- **An array's length is part of its type**, written as a number or as a
  parameter, `for (T: Type, n: usize)`. A function over arrays of any
  length is copied once for each length it is used at, as a generic
  function is for each type. Lengths are not computed: there is no
  `Array(T, n + m)` yet.
- **No bare pointer points into the middle of anything.** An owning
  pointer is always to the start of a heap object. A `Ref` carries where
  its object's count is beside where it points.
- **A `Span(T)` is the one way to read a run of values** *(decided; the
  details proposed)*. It views all of a `Vec`, part of one, or an `Array`
  wherever it lies, and a function that only reads takes one whatever the
  run lies in. `whole(&xs)` is the span of everything in a `Vec` or an
  `Array`, `span(s, start, length, stride)` narrows one, `at(s, i)` is a
  `Ref` to an element and `length(s)` counts them. The stride counts
  elements, so
  every other element is a span. A `Vec` is still what is handed over to
  be extended. It may move then, so it cannot be extended while a span
  into it exists.
- **Text needs nothing of its own.** A `String` is a struct around a
  `Vec(u8)`, and a `Str` one around a `Span(u8)`. Both are library types,
  made only by functions that have checked the bytes are UTF-8. Text is
  read through a `Str`.
- **The 64-bit memory is the WebAssembly target.** There is no 32-bit
  path and no native build.
- **Layout is the interface to the GPU and the runtime.** A `Vec` of a
  struct of scalars is those bytes, contiguous. `bytes_of(vertices)` is a
  `Span(u8)` over the same storage, and an upload copies nothing
  ([gpu.resin](examples/gpu.resin)). It stops on a span whose stride is
  not one *(proposed)*.
- **Unused bytes are zero.** The padding between fields, and the room an
  enum's smaller cases leave over, are written as zero when a value is
  made. `bytes_of` takes plain data only: scalars and aggregates of them.
  So it never shows what the storage held before, nor an address. The
  compiler emits every store itself, so it writes the padding with the
  fields, and an enum whole *(decided)*.

## 2. Owning and referring

*Decided: owners are linear: each is handed over, taken apart or dropped
exactly once, and the program writes the drop; `Box` owns; a `Ref` is
counted, and consuming an object while a `Ref` to it exists stops the
program, so a `Ref` is never stale; one is made by `&x`, and is
`Copy`, though a copy of one adds to a count where other copies move
bits; `clone(&x)` is the explicit copy of what is not `Copy`; a
reference to a `Box(U)` is a `Ref(U)`; a `Box`, a `Vec` and a closure
are the three boxed objects; a `Ref` cannot be compared,
ordered, hashed or printed, and may point at a part of an object; only
`&` and a path read a place where it lies, and every function takes what
it is handed; a `Box` and a `Ref` may both be sent to another thread;
what several own is in an `Arc`; a type's own release is `dispose`,
which `drop` calls. Proposed: the rest.*

**Owning.**

- **Every type is `Copy` or `Drop`: one of the two, never both and
  never neither** *(decided)*. Which it is follows from what it is made
  of. A value of a `Copy` type is never dropped by the program, and a
  value of a `Drop` type always is, unless it is handed over. `Drop`
  takes a row, what letting go of the type performs: for most types
  that is none, and a few are `Drop(IO)` (below). In generic code a type
  is `Drop` with the empty row unless a `where` says `T :? Copy` or
  `T :? Drop(E)`.
- **Small values copy.** A scalar and a `Ref` are `Copy`, and so is a
  struct, enum, tuple or array made only of those: using one copies it,
  and nothing is written when it is done with. A scalar is copied as
  bits. A `Ref` is copied by adding to a count (below), so `Copy` does
  not mean plain data: that is what `bytes_of` takes, and it is narrower.
- **Everything else is an owner, is `Drop`, and is used exactly once.**
  Using a `Box`, a `Vec`, a `String`, a closure, or anything that
  holds one hands it over, and the old name is finished. Using it again does not compile. Neither does leaving it:
  on every path through a function, an owner is handed over, taken apart
  or dropped.
- **`drop(x)` lets go.** It frees `x`'s storage, after what `x` owns. A
  `_` in a pattern does the same to what it matches: `let _ = x in`, or
  `| (first, _) -> first`. Nothing else frees, but for a frame that is
  abandoned.
- **A frame that is abandoned frees what it owns**: by a `continue` that
  is dropped, or by `?` returning early. These are the only frees that
  nobody wrote, but for one: an `Fn` called where an `FnOnce` is asked
  for is dropped when that call returns *(proposed)*.
- **A stop frees nothing** *(proposed)*. The program has ended: no
  `dispose` runs, and the engine takes the memory back whole.
- **A value nobody holds is refused.** An owner that is only read where
  it stands, as in `make().size`, or thrown away, as in
  `(set(xs, 0, 1); 0)`, would be lost. `let` names it, and then it is
  handed on or dropped. So no result is discarded without saying so.
- **An update is always a store.** `{ v with x = e }` and `set(xs, i, v)`
  take the value and give it back. It had one owner, and nothing may
  refer to it then (below), so the store happens where it lies. There is
  no copy to fall back to. Every `e` is evaluated, in the order written,
  before anything is stored, and none may refer to `v`:
  `{ c with seen = &c.x }` is refused *(proposed)*.
- **An update never lets go of an owner** *(proposed)*. `set(xs, i, v)`
  is for elements that are `Copy`; `replace(xs, i, v)` gives back the
  `Vec` and the element that was at `i`. In `{ v with x = e }` where `x`
  is an owner, `e` takes `v.x`: the field is about to be replaced, so
  handing it over leaves no gap, as in
  `{ s with items = append(s.items, more) }`.
- **Taking apart.** `match v with` on a value the match owns hands each
  arm the parts it binds, and `v` is finished. Each part that is an owner
  is used once in its turn, and `_` lets one go. `unbox(b)` gives what
  the box held and frees the box.
- **`clone(&x)`** makes a second one of what is not `Copy`: as deep as
  `x` owns. It is an ordinary function over a `Ref`, so it does not take
  `x`. Nothing else duplicates a heap object. A closure or a
  continuation has no clone: its type does not say what it holds, and a
  second `FnOnce` would run twice.
- **Letting go can be more than a free** *(decided: a type's own release
  is `dispose`, which is handed a reference and which `drop` calls, and
  `Drop` takes the row it performs. Proposed: the rest)*. A drop is
  written, so a type's release can be a function with a row of its own,
  and the compiler holds the program to it.

  ```
  trait Drop(E: Effect) =
      fun dispose(value: Ref(Self)) E -> ()

  impl Drop(IO) for Log =
      fun dispose(log: Ref(Self)) IO -> () =
          write_all(log.out, &log.held:whole())
  ```

  - **`drop(x)` is what a program calls**, and it means one thing
    wherever it is written. It calls `dispose(&x)` and then lets go of
    the parts. `dispose` is handed a `Ref`, so it reads and takes
    nothing: it cannot drop the value, or any part of it. A program
    does not call `dispose` itself, or a release could run twice.
  - **Every owner's type is `Drop(E)` for one row `E`**, and `drop(x)`
    performs it: `drop` is
    `for (T: Type, E: Effect) where T :? Drop(E)`, `(x: T) E -> ()`. A
    type that writes no `impl` has a `dispose` that does nothing and the
    rows of its parts, joined: a `Vec(u8)` is `Drop`, and a `Vec(Log)`
    is `Drop(IO)`. A type that writes one names a row that holds its
    parts' rows too. With no row written, `Drop` is the empty one, as a
    function with no row written is pure.
  - **A type parameter stands for a type that drops with the empty row**
    *(proposed)*, unless a `where T :? Drop(E)` gives it one. So a
    generic function may drop a `T`, hold one across any call and put
    one in a closure, and a `Log` goes only where a function says it
    takes such a type.
  - **A value whose drop performs is let go only where that shows**
    *(proposed)*. It is dropped in a function whose row holds its row,
    and a `?` past it needs the same. It is not alive across a call that
    could abandon the frame, which is any call with a row beyond `IO`.
    It is neither captured by a lambda nor a handler's state, since
    those are let go by whoever holds them. So a `Log` cannot be held
    across a `Wait`: that is the price of this rule, and the part of it
    most likely to change.
  - **A `dispose` performs `IO` at most** *(proposed)*. One with a row
    beyond that could be abandoned while it runs, and what that leaves
    is not designed.
  - **A type that writes a `dispose` is an owner** *(proposed)*, though
    all its parts be `Copy`: that is how a number that names something
    outside the program becomes a thing used once. It has no `clone`,
    and it is built, updated and taken apart only in the module that
    declares it. That needs fields a module can keep to itself, which
    this sketch does not have yet.

**Reading without owning.**

- **By a path.** `b.x` reads a field where it lies without taking `b`,
  and a longer path reads through several: `b.position.x`. A `Copy` part
  comes out as a copy. A part that is not `Copy` can be read further by
  a longer path or referred to by `&`, and is taken only by taking the
  whole apart.
- **A path and `&` are the only forms that do not take what they are
  given** *(decided)*. Every function takes its arguments. So one that
  only reads is handed a `Ref`, and that is written: `length(&xs)`,
  `at(&xs, i)`, `whole(&xs)`. No function is special for reading in
  place, in the library or out of it. A call does not take the `Fn`
  it calls (section 6).
- **Through a `Ref`.** `&b` is a reference to what the box `b` holds,
  `&at(xs, i)` to an element of the `Vec` `xs`, `&x` to a local, and
  `&b.position` to a part of any of them. `&` is an operator and no
  function: it does not take what it is given, and `Ref(T)` is the type
  of what it makes. What follows it is a place: a name, a field or an
  element of a place, or what a `Box` there holds. A value with no name
  is not a place, so `&f(x)` is refused and `let` names it first.
  A `Ref` may be stored, returned and captured.
- **A `Ref` may point at a part** *(decided)*: a field, an element, a
  part of a part. That is why it is two words. The count is the whole
  object's, so a `Ref` to one element keeps its whole `Vec` from being
  consumed, and a `Ref` to one field its whole struct. What there is not
  is a bare pointer into an object: nothing points at a part without
  carrying the count beside it.
- **`r.*` is what a `Ref` points at** *(decided)*. As a value it is a
  copy, so what is pointed at has to be `Copy`: `&counts:at(bin).*`. A
  path through a `Ref` needs no `.*`: `r.position.x`.
- **Nothing is taken through a `Ref`** *(decided)*. `r.*` where what is
  pointed at is an owner does not compile, whatever the count is: its
  owner still holds it, and other `Ref`s may be looking. A second one is
  made by `r:clone()`. The first is had by being handed its owner.
- **A function that only reads takes a `Ref`**, or a `Span` for a run.
  `sum(&xs)` leaves `xs` with its owner.
- **A reference to a `Box(U)` is a `Ref(U)`.** It points at what the box
  holds. `Ref(Box(U))` is not a type of its own: it is `Ref(U)`, in
  generic code too *(proposed)*. A box has one owner and never changes,
  so nothing could tell the two apart.
- **A part reached through a `Ref`** by a path is as a part reached
  through an owner: a copy if it is known to be `Copy`, and otherwise a
  place, referred to with `&` or read further. A `match` through a `Ref`
  binds such a part as a `Ref` to it *(proposed: through sketch 19 a
  path gave a `Ref` unasked)*.

**The count.** *(Decided: a `Ref` is counted, and consuming what is
referred to stops the program. Proposed: the rest.)*

- **The three boxed objects begin with a count**: what a `Box` holds, a
  `Vec`'s buffer, and a closure. A local that is referred to has one
  too, beside it in its frame.
- **A `Ref` is two words:** where the count is, and where the value is.
  `&x` adds one to the count, a copy of a `Ref` adds one, and letting
  one go takes one away. The last use of a `Ref` is not a copy: it hands
  that `Ref` over. So a `Ref` used once changes the count where it is
  made and where it ends, and nowhere between.
- **Consuming an object that is referred to stops the program.**
  Dropping it, updating it in place and taking it apart each look at the
  count first, and so does a referred-to local that ends or is handed
  over. If the count is not zero the program stops with
  `still referred to`, and a debug build says where a `Ref` was made. In
  an update the count is looked at where the first part is taken, before
  anything else of the update runs.
- **So a `Ref` is never stale.** While one exists, what it points at is
  alive and as it was. Reading through it is a load: nothing is checked.
- **Handing a `Box` or a `Vec` over changes nothing.** That moves one
  pointer. The object, its count and every `Ref` into it are as they
  were.
- **A `Ref` made from a `Ref` counts where the first did.** A path or a
  `match` through a `Ref` uses that `Ref` up and gives the new one its
  place in the count, so walking a list changes no count. Each further
  `Ref` the same `match` binds adds one.
- **A `Ref` is let go after its last use.** It is `Copy`, so nothing is
  written for it. So
  `let s = whole(&xs) in let n = length(s) in append(xs, more)` runs: `s`
  is gone before `append` looks. A `Ref` held in a local that is itself
  referred to is let go when that local ends *(proposed)*: until then a
  `Ref` to the local can reach it.
- **A local that is `Copy` and referred to** has nothing to drop
  *(decided)*: no `Copy` value is ever dropped by the program. It ends
  with its frame, and must not be referred to then.
- **A plain mistake is refused when compiling** *(proposed)*. An owner
  dropped while a `Ref` made from it in the same function is still to be
  used: `let r = &b in (drop(b); f(r))`. And a function whose result
  is built from a `Ref` into its own frame, with no call in between:
  `let m = identity() in &m`, or a lambda that captures such a `Ref` and
  is returned. On that path the program would always stop. That is a
  `Ref` to a local whose type is known and is not a `Box`, a `Vec`, a
  closure or an `Arc`: a `Ref` to what one of those holds stays good
  when it is handed over, and for a `T` the count decides. Where the `Ref` has been through a call, only the callee's body
  says whether the result still holds it, and that is left to the count.
  To decide it when compiling, every function would have to say which of
  its arguments its result may refer to: that is a borrow checker, with
  lifetimes.
- **A closure called through a `Ref`** cannot be dropped during the
  call: the `Ref` goes with the call *(proposed)*. The closure's code
  holds it, and lets it go when it ends. So a call written last through
  a `Ref` leaves nothing behind in its caller, and a closure whose call
  is suspended in a kept `continue` cannot be dropped under it.
- **A `Ref` answers no question about itself.** Nothing asks how many
  there are. A `Ref` is not compared, ordered, hashed or printed: it has
  no `Eq` and no `Repr`, and `bytes_of` refuses a type that holds one.
- **What it costs.** A word beside each boxed object. An add where a
  `Ref` is made or copied, a subtract where one is let go, and a
  comparison where an object is consumed. Reading through a `Ref` costs
  nothing, and neither does its last use. A `Ref` handed to a function
  while the caller keeps its own need not be counted either, where the
  compiler sees that the function neither keeps nor returns it
  *(proposed, an optimisation)*. A count
  that would pass 2^32 stops the program.
- **Nothing is read after it is freed**, so the heap is an ordinary
  allocator, and a frame is given back when its function returns. Sketch
  12's memory that was never handed back is gone.

**Across threads.** A `Box` and a `Ref` may both be sent *(decided)*. A
count that more than one thread can reach is changed atomically. A count
of zero means that no `Ref` exists in any thread, so the owner's look at
it cannot be raced, and what one thread reads through a `Ref` no other
thread can be changing. Threads are not in the first compiler.

There is no borrow checker and no lifetime. What a borrow checker
refuses at compile time, a count reports at run time, where the object
is consumed. That is to be tried as it stands *(decided)*. A check when
the program is compiled is for later, if the stops prove too many.

**Sharing.** *(Decided: what several own is in an `Arc`, which is cloned
and dropped in writing, and there is no `Weak`. Proposed: the rest.)*
One owner holds a value and everyone else refers to it, unless the value
is in an `Arc`.

- **An `Arc(T)` is one owner among several.** `arc(value)` moves a value
  to the heap and gives the first. `clone(&a)` gives another to the same
  object and copies nothing, and `drop(a)` lets one go. Each is linear,
  like any owner: handed over or dropped, in writing. The object begins
  with a count of them, and the `drop` that takes it to zero drops what
  the object holds and frees it.
- **What an `Arc` holds is read and never taken.** A path reads through
  one as through a `Box`, `&a.part` refers to a part, and `&a:get()` is
  a `Ref(T)` to the whole. Nothing is moved out and nothing is updated
  where it lies, since another `Arc` may be reading. A changed version
  is built from a `clone` of the parts it needs.
- **`&a` is a `Ref(Arc(T))`**, where `&b` of a `Box` is a `Ref` to what
  the box holds. It points at the shared object and counts on it, as
  that one does, and its type remembers the `Arc`, because `clone` is
  asked of it.
- **A `Ref` into the object counts on the object**, not on the `Arc` it
  was reached through. Dropping an `Arc` that is not the last consumes
  nothing, so it looks at nothing. Dropping the last consumes the
  object, and stops the program if a `Ref` to it exists.
- **Nothing asks how many there are.** No function gives the count,
  takes the value out when the `Arc` is the only one, or updates in
  place when it is. Each would make what a program does depend on who
  else holds a value.
- **No cycle can be made, so there is no `Weak`.** A value never changes
  and is whole before anything points at it, so an `Arc` points only at
  what was made before it, and counts free every structure there can
  be. A pointer back to a parent, which is what `Weak` is for elsewhere,
  cannot be written at all. And `upgrade` would ask whether any owner
  is left: a question about the rest of the program, which no argument
  answers, so it could not have the empty row. The reference that may
  outlive what it names is a `Handle` into an arena (section 5). The
  runtime's queues do change, and are the one place where a value could
  come to be held by what it holds: that is the runtime's to refuse.
- **What it is for:** two versions of a structure that share a part
  ([shared.resin](examples/shared.resin)), a closure that two structures
  hold, a table kept and also sent to a task. It costs a word, an add at
  each `clone` and a subtract at each `drop`, atomic where threads may
  share it.

A `Ref` keeps nothing alive, but one kept in a long-lived structure does
keep what it points at from being changed or removed. A table whose
entries come and go is an arena.

## 3. Purity and rows

*Decided.*

`def f(x: A) IO + Exn -> B` may perform `IO` and `Exn`. No row is the
empty row. `IO`, reaching the host through the runtime, is the only
built-in label; every other is declared by an `effect`. There is no `Mut`
and no way to write one.

Consuming an object that is still referred to stops the program, which
no row records, as a `panic` or a loop that never ends is in no row.

Integer arithmetic is checked: an overflow stops the program, as a failed
bounds check does. `wrapping_add` and its kin wrap.

Which NaN a float operation gives is the engine's *(proposed)*.
`bytes_of` shows its bits, so they are the one thing a pure function's
arguments do not decide. The compiler does not look at a float's bits
where it runs a function in a type.

Rows are checked as the Scheme prototype checks them
([tsnl/snail-scheme#1048](https://github.com/tsnl/snail-scheme/pull/1048),
its `doc/book/snail-scheme/effects.md`): each top-level definition states its
row; a lambda's row is the least that its body needs; a function value
fits wherever a row with at least its labels is expected; a row ends in at
most one row variable, `E: Effect`.

A row holds an effect's name once: `Yield(i64)` and `Yield(String)`
cannot both be in one row.

## 4. Effects and handlers

*Decided: the body comes first and its clauses after `with`; every clause
has its types written; a clause is a `fun`, which answers its operation
where it was called, or a `ctl`, which takes control and whose value is
the `handle`'s; a `ctl` clause is handed `continue`, an ordinary function
and not a keyword, and resuming happens at most once; a handler's state
is a `var`, named in every clause, moved as any owner is and handed back
by `continue(answer, state)`; a clause takes no owner from around its
`handle`; cheap tail resumption; the clause for a body that comes to its
end is named `drop`. Proposed: the rules below.*

```
effect Exn =
    fun raise(message: String) -> Never

effect Yield(T: Type) =
    fun yield(item: T) -> ()
```

`handle body with clauses` runs `body` with one clause for each operation
of one effect. The clauses name the operations; no label is written. So
an operation's name must mean one effect where it is used: when two
effects in scope share one, it is written `Exn.raise`. No operation is
named `drop`.

```
def parsed(text: Str) -> Result(i64, String) =
    handle parse(text) with
        fun drop(value: i64) -> Result(i64, String) = Result.Ok(value)
        ctl raise(message: String) -> Result(i64, String) =
            drop(continue);
            Result.Err(message)
```

**The keyword says where a clause's value goes** *(decided)*.

- **`fun`: back to the caller.** The clause answers its operation. Its
  name, parameters and result are the operation's, written out. It runs
  where the operation was called, like a function call: nothing is
  captured and no frame is saved.

  ```
  fun next() -> i64 = 5
  ```

- **`ctl`: out of the `handle`.** The clause takes control. Its
  parameters are the operation's, and its value is the value of the
  whole `handle`, so its result type is the `handle`'s and not the
  operation's.

An effect declares its operations with `fun` either way. Which kind of
clause answers one is the handler's choice, and a caller cannot tell.

**A `ctl` clause is handed `continue`**: the rest of the body, as a
function it may call once. `continue(answer)` runs the rest of the body
with `answer` as the operation's value, and gives back what the `handle`
then evaluates to. It is an `FnOnce` like any other, and an owner: on
every path the clause calls it, hands it on or drops it.

- **Called**, it is the clause going on with the body. Called as the
  clause's last act, the clause is a call and nothing is captured.
- **Dropped**, the rest of the body is abandoned: `drop(continue)` lets
  go of its frames, nearest first, with what they owned. That is how a
  clause leaves, as `raise` does above. The frames go where the drop is
  written, so a clause that was handed a `Ref` into them reads it first.
- **Kept**, it is called later: handed to a function, captured by a
  lambda or put in a structure, and called after the `handle` has
  returned. That is a coroutine:

  ```
  enum Step(T: Type) =
  | Done
  | Next(T, FnOnce() -> Step(T))

  for (T: Type)
  def start(produce: FnOnce() Yield(T) -> ()) -> Step(T) =
      handle produce() with
          fun drop(done: ()) -> Step(T) = Step.Done
          ctl yield(item: T) -> Step(T) =
              Step.Next(item, || continue(()))
  ```

- **Its row is the body's** *(proposed)*. `continue` is an
  `FnOnce(A) R -> H`: `A` is what the operation answers, `H` the
  `handle`'s value, and `R` whatever the body performs besides the
  effect handled. Calling it runs the body, so a clause that calls it
  has `R` in its own row. Through sketch 19 it had no row, and a
  continuation kept in a structure could perform `IO` from a function
  with none.

There are no marks. Through sketch 19 a clause that took control said so
where its row is written, with `Return` or `Continue`. `ctl` says it
now, a clause that leaves writes `drop(continue)`, and a clause's row
holds only what it performs.

**`drop`** is the clause for a body that comes to its end. It is a `fun`
handed the body's value, and it gives the `handle`'s value. It is the
one clause that is not an operation's. Without one, the body's value is
the `handle`'s.

**State.** A handler may have a state: one `var`, with its type and what
it starts from, written before the clauses. Its name is in scope in
every clause.

```
for (A: Type, E: Effect)
def counted(body: FnOnce() Counter + E -> A) E -> (A, i64) =
    handle body() with
        var count: i64 = 0
        fun drop(value: A) -> (A, i64) = (value, count)
        ctl next() E -> (A, i64) = continue(count, count + 1)
```

```
for (A: Type)
def buffered(out: Output, limit: u64, body: FnOnce() Write + IO -> A) IO -> A =
    handle body() with
        var held: Vec(u8) = empty()
        fun drop(value: A) IO -> A =
            write_all(out, &held:whole());
            drop(held);
            value
        ctl write(bytes: Span(u8)) IO -> A =
            let all = append(held, bytes) in
            if &all:length() < limit then continue((), all)
            else (
                write_all(out, &all:whole());
                drop(all);
                continue((), empty())
            )
```

- **In a `ctl` clause the state is the clause's own** *(decided)*, as a
  parameter is: an owner that is moved, taken apart or dropped once on
  every path, by the rules of section 2 and no others. A handler with a
  state has a `continue` that takes the next one after its answer:
  `continue(answer, state)`. So a clause that goes on hands a state
  back, and a clause that leaves drops the one it holds, or sends it out
  in its value.
- **Nothing is assigned.** `append(held, bytes)` takes the buffer and
  gives it back, extended where it lies.
- **In a `fun` clause the state is read**: copied when it is `Copy`, and
  otherwise referred to by `&` or read by a path. The clause answers,
  and the state is as it was.
- **In the `drop` clause the state is the clause's own** too. Nothing is
  abandoned when a body comes to its end, so a state that is an owner is
  this clause's to hand on or drop, and a handler with such a state has
  a `drop` clause. Nothing outside the `handle` sees the state, so what
  should outlive it goes into the `handle`'s value.
- **A `handle` abandoned from further out** frees its state with its
  frames.

This is state passing, and it reads as state passing: a `ctl` clause is
a function from the state and its arguments to its answer and the next
state. Called last, `continue` is the clause's return to its caller. A
function that uses such a handler inside itself has the empty row: local
state costs purity nothing. Sketches 16 to 19 gave the state no name and
two functions, `state()` and `state_ref()`, with rules of their own for
when each might be called. A name needs none.

**What is around a `handle`** *(decided: a clause takes no owner from
around its `handle`, and an owner a handler needs is its state. Proposed:
the rest)*.

- **The body runs once**, and takes what it mentions as any expression
  does.
- **A clause may run at every operation, in the middle of the body.** So
  it copies what is `Copy` around the `handle`, and refers to anything
  else by `&` or a path. It takes nothing. An owner the clauses need
  from outside is moved into the `var`.
- **A clause mentions no owner that the body takes** *(proposed)*: when
  the clause runs, the body may have handed it on already.
- **A `handle` whose `ctl` clause keeps `continue`** can outlive the
  function it is written in *(proposed)*. So it captures as a lambda
  does: the body what it mentions, by copy or by move, and a clause
  copies and `Ref`s, made where the `handle` is written. `continue`
  owns all of it, with the state. Any other `handle` ends before its
  function does, and uses that function's locals where they are.

**The rest.** Handlers are deep: the rest of the body runs under the same
`handle`. The nearest `handle` of an effect answers. A clause runs outside
its own `handle`, so an operation it performs goes to the next one out.
Clauses end as a `match`'s arms do, so a `handle` nested in a clause is
parenthesised.

**References and suspension.** A frame saved for `continue` may hold a
`Ref`. Its object cannot be consumed while the frame is kept, as with any
`Ref`, so no rule relates borrows to suspension.

**Lowering.** A function that may be suspended keeps what it needs in a
frame in linear memory, and the frames from an operation up to its
`handle` are the continuation: each is the live values of one function
at the call it was waiting on, `continue` owns them, calling it goes on
in the nearest, and dropping it lets go of each with what it owned. An
answering clause is found on a stack of the handlers around the call and
called directly. Section 5 has the rest.

## 5. The compiler, the runtime and their boundary

*Decided: the compiler emits WebAssembly itself, so that a tail call is
the engine's to guarantee and a coroutine costs what this section says
it does; mutation and effects stay in the runtime, which is Rust; an
arena's `Handle` is treated as a `Ref` is, but that two can be compared.
Proposed: the details. None of it is built, and none of it is measured.*

- **The compiler emits a WebAssembly module** for the 64-bit linear
  memory. It lays out every type, emits every store, copies each generic
  function for its uses and writes each type's drop. No other compiler
  stands between a program and the engine, though `wasm-opt` may run
  over a release build. Through sketch 18 the compiler emitted Rust.
  `rustc` promises no tail call, and it made a suspended function a
  state machine of its own design, which allocated at every effectful
  recursion and at every effectful call through a closure.
- **It needs three things of an engine:** tail calls, the 64-bit memory
  and bulk memory operations. All three are in WebAssembly 3.0. Node 26
  runs them as it is installed, which was tried, and so do Chrome and
  Firefox. Safari has tail calls and, when this was written, not the
  64-bit memory. It needs no collector, no exceptions and no stack
  switching.
- **Where a program runs:** on Node and in a page, and in any other
  engine that has those three. There is no native build.
- **A function whose row is empty, or `IO` alone, is a WebAssembly
  function** *(proposed)*. Its scalars are the engine's locals. What has
  no place there, a struct, an array, a local that is referred to and
  its count, lies in the function's frame on a stack in linear memory,
  which is given back when the function returns. A call is `call`. A
  call written last is `return_call`, made once the frame is given
  back, so a tail call is the engine's guarantee between any two
  functions, named or reached through a closure.
- **A function with any other row can be suspended**, and is emitted so
  that it can be *(proposed)*. Whatever it needs after a call lies in
  its frame in memory, never in the engine's locals or on the engine's
  stack. It is handed the frame it returns to, and returns by a
  `return_call` to the code that frame names. A call written last hands
  on the frame it was handed. So the engine's stack does not grow under
  such calls, and at every call the rest of the computation is a chain
  of frames in memory. Each frame names two pieces of code: where to go
  on with an answer, and how to let go of what the frame holds.
- **The engine's stack holds only what cannot be suspended.** Every
  function between an operation and its `handle` has that effect in its
  row, so each of them is of the second kind. A function of the first
  kind called on the way has returned before anything can be suspended.
- **Why two kinds.** A function that can be suspended keeps in memory
  what the other keeps in the engine's registers, and returns by an
  indirect call. Pure code should not pay that, and never needs to:
  nothing with the empty row or `IO` alone can be suspended, and
  whatever can wait has `Wait` in its row. A function's own row decides,
  so it is compiled the same whatever handlers the rest of the program
  has. A function generic in its row is emitted twice.
- **What a `handle` costs** follows from its clauses, and is read off
  the `handle` alone:
  - a `fun` clause is found on a stack of the handlers around the
    call, and called. Nothing is saved;
  - a `ctl` clause that calls `continue` last goes on in the frame the
    operation was called from. Nothing is saved and nothing allocated;
  - a `continue` that is dropped lets go of each frame from the
    operation up to the `handle`, nearest first, and gives the stack
    back to where the `handle` began;
  - a `ctl` clause that keeps `continue`, or calls it with more to do
    after,
    needs those frames to outlive the clause. So such a `handle` runs
    its body on a stack of its own, taken when the `handle` is entered,
    and `continue` is that stack: keeping it copies nothing, calling it
    goes on in its nearest frame, and dropping it lets go of the frames
    and gives the stack back.
- **A stack of its own** begins small and grows by a further piece when
  it is full *(proposed)*. Each is taken from the allocator and handed
  back to it.
- **A function with a row may still be emitted as the first kind** *(an
  optimisation, not built)*, where the compiler sees that no clause for
  its operations takes control. It is not needed to say what a program
  means.
- **Engines are getting stacks a module can switch between** (the
  stack-switching proposal: in phase 3, and switched on in no engine as
  it ships). On those, a body could be functions of the first kind on a
  stack the engine keeps. This design does not wait for them.
- **The runtime is Rust**, built once for the 64-bit WebAssembly target
  on a pinned nightly toolchain, and joined to each program's module:
  one memory, the runtime's allocator, and the functions that `extern`s
  name. So a program is built without `rustc`. How the two are joined is
  not designed: one module made by a linker, or two that share a memory.
- `extern name(...) IO -> ...` declares a function of the runtime, and
  the emitted code calls it. The runtime shares the program's memory, so
  it reads a `Span(u8)` where it lies.
- **The runtime owns everything that changes:** the task queues and
  timers, random number generators, ports and their buffers,
  GPU objects. A program holds opaque handles to them and never a `Ref`:
  the runtime changes them, and a `Ref` says its object does not change.
  Every operation on one has `IO` in its row.
- **Waiting** *(proposed)*. A task waits by an operation of an effect of
  its own, `Wait`, whose handler is the runtime: the runtime is handed
  the task's continuation, owns it, and resumes it on a later turn. `IO`
  alone never suspends. Nothing else about tasks is in the language.
- **Arenas.** `Arena(T)` owns values of `T` in one buffer; adding one
  gives back the arena and a `Handle(T)`: an index, and the generation
  of the place at that index. Removing an element adds one to its
  place's generation, so a handle to it stops the program when it is
  used, instead of finding whatever was added there next. A handle is
  checked against the arena it is used with, which is alive then. The
  check is exact for memory, and does not say which arena a handle came
  from *(proposed: through sketch 19 a handle held its arena's id, which
  a cloned arena shared and a pure function could not make)*. A handle
  is the reference that may outlive what it names. Like a `Ref` it is
  not ordered, hashed, printed or passed to `bytes_of`; unlike one, two
  handles can be compared *(decided)*.
- **Nothing checks the emitted code** but this compiler's own tests. A
  mistake in it is kept by the engine inside the program's memory, and
  no further.

**What the Rust spike measured** (`tsnl/snail-scheme`, branch
`spike/rust-backend`, `spikes/rust-backend/REPORT.md`, against sketch 5). Every handler of that
sketch ran as emitted Rust. The numbers are that lowering's, and are
what this one has to beat.

- An answering clause cost 2.4 ns, under one frame or twenty.
- A continuation resumed at once cost 10 to 13 ns, and each resume walked
  down the chain of frames again. Here a resume goes on in the nearest
  frame.
- A recursive `async fn` boxed its future, so every effectful recursive
  call allocated. Here its frame is pushed on a stack.
- A closure with a non-empty row returned a boxed future: `map` with a
  callback that performs one operation cost 20 ns and two allocations an
  element, against 2.8 ns and none when pure. Here the callback's frame
  is pushed like any other.
- The spike checked a stamp at every read. Counts are not measured.

## 6. Functions, traits and the rest of the surface

The syntax, modules, traits with `Self` and associated types, `for (...)
where ...`, `[derive(...)]`, `?` and generated libraries are the signed
resin spec, but for `handle`, which is as section 4 has it, and lambdas.

**There are traits** *(decided)*, as the signed spec has them and as
they are written here: `trait`, `impl`, `Self`, associated types and
`where`. `Copy` and `Drop` are two the compiler knows: a
`where T :? Copy` asks about one, and a type's own release is an `impl`
of the other, `Drop(E)`, with the row it performs (section 2). `Fn` and
`FnOnce` are not traits.

**The prelude** is in scope everywhere: the scalar types and their
conversions, `Box`, `box`, `unbox`, `Ref`, `clone`, `drop`, `String`,
`Str`, `Option` and `Result`. Everything else is imported.

**A generic function is copied once for each use**, so it may not call
itself at a type that grows with each call. The copies would never end,
and the compiler refuses it.

**`def` is a definition at the top level, and nothing else**
*(proposed)*. So every `def` begins a new item, and a reader or a parser
that has lost its place finds it again there. A function written inside
something is a `fun`:

- **declared** in a `trait` or an `effect`, with no body:
  `fun yield(item: T) -> ()`;
- **defined** in an `impl` or a `handle`: the same line, and a body;
- **local**, one or more before `in`, each able to call each:

  ```
  def fast_fibonacci(n: i32) -> i32 =
      fun recur(i: i32, x0: i32, x1: i32) -> i32 =
          if i == n then x0 else recur(i + 1, x1, x0 + x1)
      in
      recur(0, 0, 1)
  ```

**A top-level value that is an owner** *(proposed)*, as
`def table: Vec(u32) = vec_fill(256, 0)`, is made once and never freed.
Its name is a place: it is read by a path or referred to with `&table`,
and taking it is refused, since every definition that named it would
take it again.

A local value is a `let`. A member that is not a function keeps its
colon: `Item: Type` in a trait, `Item = i64` in an `impl`. An `extern`
is declared like a function: `extern length(xs: Ref(Vec(T))) -> u64`.
`for (...)` stands before a `def`, an `impl` or an `extern` only, so it
too always begins a top-level item; a local `fun` uses the parameters of
the `def` it is in.

**A lambda is written `|x| x + 1`**, and `||` when it takes nothing
*(decided)*. There is no `|` operator, so a bar after an expression can
only start the next `match` arm, and a bar where an expression starts can
only be a lambda.

**A dot reaches a type's members** *(decided)*, as it reaches a value's
fields: `PrimaryColor.Red` is a case, `Exn.raise` an operation and
`Self.Item` an associated type. Types are expressions, so one form
serves, and what stands before the dot says which is meant. There is no
`:?`. In a pattern a dotted name is always a case: `List.Cons(x, rest)`.

**An `enum`'s cases are written under it** *(decided, a convention)*:
one to a line, each bar at the margin of `enum`, as a `match`'s arms
stand under `match`. Indentation still means nothing.

```
enum Color =
| Primary(PrimaryColor)
| RGB8(Vec3(u8))
```

**A sequence is written `a; b; c`** *(decided)*: each in turn, and its
value is the last. It needs no parentheses where a body stands: after the
`=` of a `def` or a `fun`, after `in`, in a `match` arm and in a lambda.
Such a body takes as much of a sequence as there is, as it takes as much
of anything. A branch of an `if` is one expression *(proposed)*, so a
sequence there is in parentheses. Otherwise `if c then a else b; d` would
run `d` on one branch only.

**`xs:append(more)` is `append(xs, more)`** *(decided)*. `:` is a second
way to write a call, with what stands before it as the first argument,
and nothing more: there are no methods, and the parser alone turns one
into the other. A dot is for fields and members only. A `&` is read
before a `:` *(proposed)*, so a function that only reads is still handed
its `Ref` in writing:

```
let seen = &counts:at(bin).* in        # at(&counts, bin).*
if &all:length() < limit then ...      # length(&all)
items:span(0, half, 2)                 # a span is Copy, and handed as it is
text:to_i64()?
```

**The rule is an expression, a colon, a name and its arguments**
*(decided)*, and nothing else has that shape.

**A colon also gives a type to the name before it** *(decided)*: `x: T`,
in a parameter, a field, a `let` and a `def`. The two colons
are one token, and spaces do not matter to either. They cannot be
confused, because a name that is being introduced is no expression yet.
The one place that needs a rule is a parameter of `Fn(...)` or
`FnOnce(...)`, which may or may not be named. Those are keywords that
read their own parameters, so there the name is read first:
`Fn(item: Vec(u8))` names `item`.

**`a :? B` asks whether `a` belongs to `B`** *(decided)*. It is a
question with a `bool` for its answer, where `a: B` is a statement. The
compiler answers it; nothing is looked at when the program runs.

- a value and a type: `x :? i64`, whether that is `x`'s type;
- a type and a trait: `T :? Ord`, whether `T` implements it;
- two traits, or two rows *(proposed)*: whether whatever belongs to the
  first belongs to the second.

One sentence covers them *(proposed)*: `a :? B` is true when `a` fits
where a `B` is asked for.

**`where` is followed by a condition** *(decided)*, as `if` is, and the
definition is for the types that meet it:

```
for (C: Type)
where C :? Container and C.Item :? Convert(u8)
def doubled(container: C) -> C = ...
```

**An `impl` names its trait and then its type** *(decided)*:
`impl Describe for List(T) = ...`, and `impl Convert(B) for A`. Neither
it nor a `where` uses a colon any more.

**`Fn` and `FnOnce` are types** *(decided)*. `Fn(A) E -> B` is the type
of every closure that takes an `A`, may perform `E` and gives a `B`,
whatever it captured: one pointer to its code and what it captured. So a
closure is stored, returned and put in a list like any other value, and
a list of callbacks needs nothing more. Both words are keywords that
form a type, and neither is a trait.

- **Calling an `Fn` reads it**, so it may be called any number of times,
  through its owner or a `Ref`. **Calling an `FnOnce` hands it over.**
  An `Fn` fits where an `FnOnce` is expected, and a closure with a
  smaller row where a larger one is.
- **A lambda is an `Fn`** unless calling it gives away something it
  captured, as one that calls `continue` does. That one is an `FnOnce`.
- **A closure owns what it captures.** Capturing a `Copy` value copies
  it, and capturing an owner moves it in.
- **What a lambda captures is written in its body** *(proposed)*. A name
  it uses only as `&x` is captured as a `Ref`, made where the lambda is
  written, and `x` stays where it was. Any other use captures `x`
  itself. A `handle` that captures does the same.
- **Every closure is an owner**, whatever it captured, since its type
  does not say. A lambda in a `let` is handed over or dropped as a `Box`
  is, and where it is only lent that is written: `map(&square, xs)`.
- **A local `fun`** that is used as a value is a closure as a lambda is
  *(proposed)*. It captures what its whole group mentions, since any of
  them may call any other; and inside the group a `fun` is only called,
  for there it is not a value yet. So two of a group that mention one
  owner cannot both be values, as two lambdas cannot both capture it.
  One that gives away something it captured is an `FnOnce`, so it can be
  called once and cannot call itself.
- **A top-level function** used as a value is a closure that captured
  nothing, and so is a lambda that captures nothing. It lies in the
  program's constant data and is never freed: dropping it does nothing,
  and nothing looks at its count.
- **What it costs.** An allocation where a lambda that captures is
  evaluated, an indirect call, and a `drop` for each one that is named.
  Where the compiler can see which closure a function is handed, as in
  `map(&square, xs)` beside the lambda, it may copy the function for it
  and call directly *(an optimisation, not built)*. Sketch 16 had that
  by making `Fn` and `FnOnce` traits, with a type for every lambda. Then
  no function could be stored, and a coroutine could not be pulled.

**A string literal is a `Str`** *(proposed)*: a span of bytes in the
program's constant data, which is never consumed. A `String` made from
one is allocated, and that is written: `to_string("#ff0000")`.

**Tail calls** *(decided: every one reuses its frame; the rule
proposed)*. A call written last in a function reuses that function's
frame, always. It is emitted as WebAssembly's `return_call`, which an
engine must run without growing its stack. Nothing can be left to do
after it: every owner was
handed over or dropped before it, because there is nowhere later to
write that. Written last means the function's body; the body of a `let`
or of local functions that stands there; either branch of an `if` or
any arm of a `match` there; and the last expression of a sequence there.
A call bound by `let` is never one, even when its name is returned at
once, and that is how a function keeps its frame. A local that is `Copy`
and referred to ends at such a call as it would at a return, so a call
written last that is handed a `Ref` to one is refused.

## Left out on purpose

- Assignment, cells, mutable fields, and a `Mut` effect.
- A collector. A `Ref`'s count never keeps anything alive.
- `Weak`, and any question about how many owners a value has.
- A native build, and another compiler under this one.
- A borrow checker and lifetimes, unless the stops at run time prove
  too many.
- Bare pointers into objects.
- The 32-bit memory.
- Macros, quotation and symbols.
- Continuations that run twice.
- A drop that nobody wrote, but for a frame that is abandoned.
- Named `impl`s. An `impl` has no name, is imported by nobody, and
  applies everywhere in the program; two that overlap are an error
  wherever they are written. So two libraries that each write the same
  `impl` cannot be used together, and nothing here prevents that.
- Trait objects, supertraits and methods.

## What this bets on

- **Writing every drop.** A value built, read and thrown away costs a
  `drop`, and so does every local lambda. `squares_and_cubes` in
  [list.resin](examples/list.resin) has four. Whether that reads well in
  a program of any size is not known.
- **Every closure behind a pointer.** A lambda that captures is an
  allocation, and a call of one is indirect, until the compiler copies a
  function for a closure it can see. Not measured.
- **Stopping where an object is consumed.** A program that keeps a `Ref`
  it will never use again is stopped when the object goes. Letting a
  `Ref` go after its last use, and arenas for what may go, are meant to
  make that rare. It has not been tried on a program of any size.
- **Counts that are cheap enough.** A `Ref` that is used twice costs an
  add and a subtract on its object, and nothing in the program says so.
  A structure full of them is taken down one `Ref` at a time. A last use
  and a read cost nothing. None of it is measured.
- **Our own code generator.** No `rustc` and no LLVM stand behind the
  emitted code: `wasm-opt` and the engine's compiler are all that
  optimise it, and layout, drops, copies of generic functions, the
  joining of the runtime and whatever a debugger needs are this
  compiler's to write. Nothing has been compiled.
- **Frames in memory for every function with a row beyond `IO`.** Such a
  function loads and stores what another keeps in registers, and returns
  by an indirect call. Not measured.
- **The 64-bit memory in every engine.** An engine checks each access to
  it, which the 32-bit memory spares, and Safari does not have it yet.
- **A design that every reading has found holes in.** Four adversarial
  readings, of sketches 4, 6, 12 and 19. The fourth found twenty. Their
  repairs are in the text now (below), and most are this sketch's own
  and have not been read by anyone else.
- **A drop that performs.** `Drop(E)` is sound here only because such a
  value is kept out of every frame that could be abandoned. A program
  that holds a file open across a wait cannot be written that way yet.

## Proposed, not yet decided

Whatever a section's head does not list as decided is this sketch's own.
The parts most worth a second look:

1. **`clone` in place of sketch 12's `copy`** (section 2): the one
   explicit duplicate, of what is not `Copy`.
2. **What linear ownership asks beyond its rule** (section 2): a value
   nobody holds is refused; an update never lets go of an owner; a
   release that performs an effect is not designed.
3. **`Ref(Box(U))` is the type `Ref(U)`**; a `Ref` is made only of a
   place or another `Ref`; and the two plain mistakes are refused when
   compiling: an owner dropped under a `Ref` still to be used, and a
   result built from a `Ref` to a local (section 2).
4. **What `written last` means for a tail call** (section 6).
5. **Checked arithmetic in every build** (section 3). The compiler
   emits each check, so no build is without it.
6. **The rules around a `handle`** (section 4): the row of `continue`;
   a clause that mentions no owner the body takes; a `handle` that keeps
   `continue` capturing as a lambda does.
7. **The WebAssembly lowering** (section 5): two kinds of function by
   row, frames in memory for the kind that can be suspended, a stack of
   its own for a `handle` that keeps `continue`, and how the runtime is
   joined to a program; a `Wait` label for tasks; and an arena's
   generations.
8. **`def` at the top level only, and `fun` inside**, a `&` read before
   a `:`, a local `fun` as a closure, the prelude, no recursion at a
   type that grows, and a string literal as a `Str` (section 6).
9. **Around `dispose`** (section 2): a type parameter that drops with
   the empty row; a value whose drop performs, which is not alive across
   a call that could abandon its frame, nor captured, nor a handler's
   state; a `dispose` that performs `IO` at most; and a type that writes
   one, which has no `clone` and is opened only in its module. **Around
   `Arc`**: `&a` as a `Ref(Arc(T))`, `get`, and nothing that asks about
   the count.
10. **The repairs after the fourth reading** (below), each marked where
    it stands.

## What became of the third reading

*An independent adversarial reading of sketch 12 found twelve holes. Its
findings in full, with the repairs its reader proposed, are in this
branch's history (`27ed919da`). Stamps were behind four of them, and the
owner replaced stamps with counts.*

| Finding | Now |
| --- | --- |
| 1. A `handle` whose clause keeps `continue` outlives its function, and its body reads that function's locals. | Such a `handle` captures as a lambda does (section 4, proposed). |
| 2. An update's stamp changes too late. | There are no stamps. The count is looked at where the first part is taken (section 2). |
| 3. What a closure captured lies in no stamped object. | A closure is the third boxed object and begins with a count (decided). |
| 4. A handler's `var` is read after it is gone, or freed twice. | The state is a `var` the clause owns, and it is handed back to `continue` (decided). |
| 5. `rustc` does not keep unused bytes zero. | The compiler emits every store itself, padding included (decided). |
| 6. A suspended function's spilled locals are in `rustc`'s memory. | Gone with stamps: nothing is read after it is freed. A suspended frame is now in the program's own memory, laid out by this compiler. |
| 7. A stale `Ref` to a closure buys a jump. | Gone with stamps: a `Ref` is never stale. The runtime's objects are named by handles. |
| 8. Which functions are plain is not decided one effect at a time. | Decided by each function's own row: a WebAssembly function when it is empty or `IO` alone, and one that keeps its frame in memory otherwise (section 5, proposed). |
| 9. `continue` runs twice through a local `def`. | `continue` is an ordinary `FnOnce`, and a local `fun` used as a value is a closure (sections 4 and 6). |
| 10. A tail call hands on a `Ref` to a local. | Refused: a call written last always reuses its frame (section 6). |
| 11. An arena's `Handle` is plain data. | Treated as a `Ref` is, but that two can be compared (decided). |
| 12. Rules too loose to build from. | `Ref(Box(U))` is `Ref(U)`; an unnamed owner that is referred to is kept as a local is; a literal is a `Str`; `bytes_of` wants a stride of one. `append(xs, whole(xs))` does not compile, and with the span named first it stops. |

## What became of the fourth reading

*An independent adversarial reading of sketch 19. Its reader had the
parser and nothing else, and no program was run. Each finding was
checked against the text, and all twenty stood. The programs are in
[doc/reading-4](doc/reading-4/), written as sketch 19 wrote a `handle`,
so those with one no longer parse. For finding 18 the reader's own
repair was unsound, and `m_tail_ref` shows why.*

| Finding | Now |
| --- | --- |
| 1. A clause runs at every operation, and in the middle of the body, yet took an owner from around its `handle`: an inner clause called the outer `continue` twice, and a clause dropped a `Vec` at every operation (`d_clause_twice`). | A clause takes no owner from around its `handle`, and one a handler needs is its `var` (decided). A clause mentions none that the body takes (section 4, proposed). |
| 2. A `Ref` held in a local that is itself referred to was let go at its last direct use (`j_misc`, `through`). | It is let go when that local ends (section 2, proposed). |
| 3. In `{ c with seen = &c.x, x = 5 }` the `Ref` was made after the count was looked at, and the order of the stores was not said (`g_update_ref`). | Every part is evaluated before any is stored, and none may refer to the value being updated (section 2, proposed). |
| 4. `state` and `state_ref` were values, so a lambda called `state()` twice (`b_state_fn`). | Gone: the state is a `var`, a name the clause owns (decided). |
| 5. `continue` with the state not taken lost the old state, and `state()` after `continue` took a place that was gone (`c_state_after`). | Gone with them: the state is an owner, handed to `continue` or dropped once on every path, by section 2's rules. |
| 6. `continue` had no row, so a continuation kept in a structure performed `IO` from a pure function (`e_continue_row`). | `continue` is an `FnOnce(A) R -> H`, and a clause that calls it has `R` in its row (section 4, proposed). |
| 7. A `Ref` handed to a function uncounted came back as its result (`a_uncounted`). | Uncounted only where the compiler sees the function neither keeps nor returns it (section 2, proposed). |
| 8. A `dispose` with a row performed it where nothing showed: at a type parameter, in a closure, in a frame abandoned by `?` (`h_dispose`). | `Drop` takes its row, `Drop(E)` (decided). A type parameter drops with the empty row, and a value whose drop performs is let go only where that shows (section 2, proposed). |
| 9. A type with a `dispose` was cloned, updated and taken apart, and a `dispose` that raised was abandoned while it ran (`h_dispose`). | No `clone`; opened only in its module, which waits for fields a module can keep to itself; a `dispose` performs `IO` at most (section 2, proposed). |
| 10. Local `fun`s used as values needed each other's captures, and one referred to itself before it existed (`f_local_funs`). | One used as a value captures what its whole group mentions, and inside its group a `fun` is only called (section 6; the owner: roughly fine). |
| 11. An `Fn` called as an `FnOnce` was freed by nobody who wrote it, and so was what a kept `handle` captured (`h_dispose`, `l_extra`). | The first is listed with the frees nobody wrote (section 2, proposed). A clause captures no owner, so a `handle` has none to free. |
| 12. "The program stopping" freed what frames own, and a trap runs nothing (`l_extra`, `stops`). | A stop frees nothing (section 2, proposed). |
| 13. A top-level value that is an owner was handed over by every definition that used it (`j_misc`). | It is made once and never freed, and its name is a place (section 6, proposed). |
| 14. Through a `Ref`, a path that ends in an owner gave a `Ref` here and was refused in the checker sketch. | The checker's rule: it is a place, and the `&` is written (section 2, proposed). |
| 15. Whether a `Return` clause ran before or after the body's frames were let go was not said (`j_misc`, `search`). | Gone with `Return`: the frames go where the clause writes `drop(continue)` (decided). |
| 16. `Ref(?T)` against `Ref(X)` was never solved, and `clone(&b)` of a box had two types. | `?T` is `X`, so `clone(&b)` is what the box holds (checker sketch, section 5). |
| 17. The second plain mistake was worded so that it took a `Ref` into a `Box` for a `Ref` to a local (`j_misc`, `pair`). | It is for a `Ref` into the frame, of a local whose type is known (section 2, proposed). |
| 18. `f(x)` written last through a `Ref`: the `Ref` lasted as long as the call, and a tail call leaves nothing after it (`l_extra`, `apply`). | The `Ref` goes with the call, and the closure's code lets it go (section 2, proposed). Let go before the call, a closure suspended in a kept `continue` could be dropped and resumed (`m_tail_ref`). |
| 19. Which NaN an operation gives is the engine's, and `bytes_of` shows its bits (`k_nan_arena`). | Said, as the one thing a pure function's arguments do not decide (section 3, proposed). |
| 20. A cloned arena kept its id, and an id that differs between two new arenas is not pure (`k_nan_arena`). | A handle has no id: an index and a generation, checked against the arena it is used with (section 5, proposed). |

**What the reader tried and could not break:** counts through a tree of
owners, and an `Arc`'s; a cycle of `Arc`s by a closure, `continue`, a
handler's state or an arena; the order in which abandoned frames are let
go; the two kinds of function, once `continue` has its row, with a
coroutine resumed elsewhere, nested handlers and a `handle` inside a
function that can be suspended; `Copy` or `Drop` for every type; a tail
call past a referred-to local; and the reading of `&counts:at(bin).*`,
`-x:abs()` and `if c then a else b; d`.

**What it suspects and could not show:** a task that waits on a queue
only its own frames can fill; which types may write an `impl Drop`; an
`extern` generic in its row; padding in a value the runtime wrote; and
what `|_| 0` does with an owner.

## The order of work

1. This sketch. The fourth adversarial reading was of sketch 19, and
   what became of its findings is above. Section 5 was read as a
   design: nothing of it is built.
2. The tree-sitter grammar, with a corpus. Done, by hand:
   `crates/tree-sitter-resin/grammar.js`.
3. The compiler in Rust, emitting WebAssembly. Its front end is
   `crates/resin`:
   `source`, `feedback`, the AST, `parse`, `load` and `scope`, which
   hands the type checker each module's top level. The checker is
   sketched in [doc/checker.md](doc/checker.md), which ends in what the
   owner has to decide before it is built. Then a slice at a time, each
   ending in programs that run on Node and print what they should:
   1. scalars, functions and tail calls, in a module with its stack in
      memory and the runtime joined to it;
   2. structs, enums, tuples, arrays and `match`, with their layout;
   3. `Box`, `Vec`, `Arc`, strings, moves and drops;
   4. `Ref`, counts and spans;
   5. closures, `Fn` and `FnOnce`;
   6. generics and traits, by one copy per use;
   7. rows and functions that can be suspended, then handlers:
      `fun` clauses, state, `ctl` clauses and `continue`;
   8. `extern`, the runtime, and tasks.
4. The standard library, brought over as programs need it.
5. The GPU, and the first application.

**What comes over from `snail-scheme`:** its test programs' expected
output as fixtures; the row rules of tsnl/snail-scheme#1048; the Rust
runtime crates
and the wgpu host; the WGSL
kernels and the tensor library's design; the hosts' JavaScript. Last
Mile, Hearsay and IYGTW are not ported, and neither is the sockets stack.
