# Resin

*Sketch 6, 1 December 2026. A proposal: no compiler exists. Each section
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

*Decided: dense structs, tuples written `(a, b)`, arrays whose length is
known when the program is compiled, no collector, no interior pointers,
slices by index, `Box` and `Ref`, the 64-bit memory. Proposed: the name
`Vec`, and the rest.*

| Type | Storage |
| --- | --- |
| `i8`…`i64`, `u8`…`u64`, `f16`, `f32`, `f64`, `bool`, `char` | Their bytes. |
| `struct` | Its fields in declaration order, each at its natural alignment, as in Go or C. A struct inside a struct or an array is inline. |
| `enum` | A tag, then room for its largest case, inline. |
| `(A, B)` | A tuple: its parts side by side, as a struct's fields are. `()` is the empty one. |
| `Array(T, n)` | `n` values of `T` side by side, inline, where `n` is known when the program is compiled. |
| `Box(T)` | One pointer to a `T` on the heap, which the box owns. |
| `Vec(T)` | One pointer to a buffer of `T`, side by side, which it owns. Its length is known when it is made. |
| `String` | UTF-8 bytes in a buffer it owns. |
| `Ref(T)` | One 64-bit word: 48 bits for the address of a heap object, 16 for the stamp it had. A reference checked when it is used. |
| `Slice(T)` | A `Ref` to a `Vec`, with a start, a length and a stride. |
| `Fn(A) E -> B`, `FnOnce(A) E -> B` | One pointer to a closure: its code and what it captured, which it owns. |

- **A type cannot contain itself inline.** Recursion goes through `Box`:
  `enum List(T: Type) = Empty | Cons(T, Box(List(T)))`.
- **An array's length is part of its type**, written as a number or as a
  parameter, `for (T: Type, n: usize)`. A function over arrays of any
  length is copied once for each length it is used at, as a generic
  function is for each type. Lengths are not computed: there is no
  `Array(T, n + m)` yet.
- **No pointer points into the middle of anything.** A pointer is always
  to the start of a heap object. A view of part of a `Vec` is a `Slice`.
- **The 64-bit memory is the target.** There is one path, not two.
- **Layout is the interface to the GPU and the runtime.** A `Vec` of a
  struct of scalars is those bytes, contiguous. `bytes_of(vertices)` is a
  `Slice(u8)` over the same storage, and an upload copies nothing
  ([gpu.resin](examples/gpu.resin)).

## 2. Owning and referring

*Decided: values are affine; `Box` owns; `Ref` is a borrow checked at run
time by a stamp, in one word of 48 and 16 bits; it refers to a whole heap
object, never to part of one; a stale `Ref` stops the program and cannot be asked whether
it is stale; only built-in operations read through an owner; a `Box` and
a `Ref` may both be sent to another thread. Proposed: how the stamp is
kept exact.*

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
  64-bit word: the object's address in the low 48 bits and the stamp it
  saw in the high 16. Using a `Ref` loads the object's stamp and compares:
  one load, one comparison and one branch before the read.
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

**A stamp is not an identity.** It counts how often its own slot has
been turned over, so it says which of the objects that have lived at an
address a `Ref` means. Any number of objects may be alive at once, and
most of them carry the same stamp; the address tells them apart.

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
- No counter is kept anywhere but in the object. Wrapping costs one slot
  for every 65,536 referred-to objects that pass through it.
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

*Decided: the body comes first and its clauses after `with`; every clause
is a `fun` with its types written; a clause that takes control says so in
its row; resuming happens at most once; a handler's state is a value its
clauses are handed and give back, starting `from` one; cheap tail
resumption. Proposed: the names `return`, `continue` and `finish`, and the
typing below.*

```
effect Exn =
    raise: Fn(message: String) -> Never

effect Yield(T: Type) =
    yield: Fn(item: T) -> ()
```

`handle body with clauses` runs `body` with one clause for each operation
of one effect. The clauses name the operations; no label is written.

```
def parsed(text: Ref(String)) -> Result(i64, String) =
    handle parse(text) with
        fun finish(value: i64) -> Result(i64, String) = Result::Ok(value)
        fun raise(message: String) Return -> Never = return(Result::Err(message))
```

**A clause answers its operation.** Its parameters and result are the
operation's, written out. It runs where the operation was called, like a
function call: nothing is captured and no frame is saved.

```
fun next() -> i64 = 5
```

**A clause that takes control names it in its row**, and is handed a
function for it:

- **`Return`** hands the clause `return(value)`: the whole `handle`
  evaluates to `value`, and the rest of the body is abandoned. Its frames
  are freed with what they owned; none is saved.
- **`Continue`** hands the clause `continue(answer)`: the rest of the body
  runs with `answer` as the operation's value, and `continue` gives back
  what the `handle` then evaluates to. It is an `FnOnce`, so a second call
  does not compile, and it may be kept and called after the `handle` has
  returned. That is a coroutine:

  ```
  enum Step(T: Type) =
      | Done
      | Next(T, FnOnce() -> Step(T))

  for (T: Type)
  def start(produce: FnOnce() Yield(T) -> ()) -> Step(T) =
      handle produce() with
          fun finish(done: ()) -> Step(T) = Step::Done
          fun yield(item: T) Return + Continue -> Never =
              return(Step::Next(item, || continue(())))
  ```

- A clause that takes control never answers by coming to its end, so its
  result is `Never`: it ends in `return`.

So the row of a clause says what it costs. No control is a call. `Return`
unwinds. `Continue` captures.

**`finish`** is the clause for a body that comes to its end: it is handed
the body's value and gives the `handle`'s. Without one, the body's value
is the `handle`'s.

**State.** `handle body from start with clauses` gives the handler a
value. Each clause is handed it as its first parameter and gives it back
beside its answer:

```
for (A: Type)
def buffered(out: Output, limit: u64, body: FnOnce() Write + IO -> A) IO -> A =
    let (value, held) =
        handle body() from empty() with
            fun write(held: Vec(u8), bytes: Slice(u8)) IO -> ((), Vec(u8)) =
                let all = append(held, bytes) in
                if length(all) < limit then ((), all)
                else (write_all(out, whole(ref(all))); ((), empty()))
    in (write_all(out, whole(ref(held))); value)
```

- A clause is a function from the state and the operation's arguments to
  the answer and the state. It is the shape `S -> (A, S)`, and the
  `handle` does the threading.
- The `handle` evaluates to the body's value and the last state, or to
  what `finish`, handed both, makes of them.
- The handler holds the only one, so each update is a store. A clause
  that answers and gives back the state is a tail call into its caller
  under the same handler with new state: nothing is captured.
- A clause that takes control passes the state on: `continue(answer,
  next)`.

This is ordinary state passing, written once in the handler. Nothing is
mutated and no rule has an exception. A function that uses such a handler
inside itself has the empty row: local state costs purity nothing.

**The rest.** Handlers are deep: the rest of the body runs under the same
`handle`. The nearest `handle` of an effect answers. A clause runs outside
its own `handle`, so an operation it performs goes to the next one out.
Clauses end as a `match`'s arms do, so a `handle` nested in a clause is
parenthesised.

**References and suspension.** A frame saved for `continue` may hold a
`Ref`. It is checked when the frame runs again, like any other use, so no
rule relates borrows to suspension.

**Lowering.** A captured continuation owns a chain of frames, each the
live values of one function at the call it was waiting on. The frame
layout, one prompt per effect, and unwinding without saving come from the
Scheme prototype.

## 5. The compiler, the runtime and their boundary

*Decided: the compiler emits WebAssembly itself, with 64-bit memory;
mutation and effects stay in Rust. Proposed: the details.*

- **The compiler emits WebAssembly.** A native back end may follow. The
  runtime is Rust, built for the 64-bit WebAssembly target on a pinned
  nightly toolchain, and linked with the program.
- `extern name: Fn(...) IO -> ... = ("module", "import")` declares a
  function of the runtime. The runtime shares the program's memory, so it
  reads a `Slice(u8)` where it lies.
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
  gives back the arena and a `Handle(T)`, an index and the arena's stamp.
  A handle is to an arena's element what a `Ref` is to a heap object.

## 6. Functions, traits and the rest of the surface

The syntax, modules, traits with `Self` and associated types, `for (...)
where (...)`, `[derive(...)]`, `?` and generated libraries are the signed
resin spec, but for `handle`, which is as section 4 has it, and lambdas.

**A lambda is written `|x| x + 1`**, and `||` when it takes nothing
*(proposed, on the owner's suggestion)*. Then `fun` means one thing: it
implements something already declared, a trait's member in an `impl` or an
operation in a `handle`, and `=` only ever follows a signature.

**Two function types** *(proposed)*. Calling an `Fn(A) E -> B` reads it,
so it may be called any number of times, through its owner or a `Ref`.
Calling an `FnOnce(A) E -> B` hands it over. An `Fn` fits where an
`FnOnce` is expected. A closure that gives away something it captured is
an `FnOnce`, and so are `continue` and `return`. Both are types, not
traits: every
closure is one pointer, so one type serves all closures of a signature,
and a list of callbacks needs no trait objects.

A closure owns what it captures. Capturing a `Copy` value copies it,
capturing anything else moves it in, and a closure that should only look
captures a `Ref`.

## Left out on purpose

- Assignment, cells, mutable fields, and a `Mut` effect.
- A collector, and reference counts: no `Arc`, no `Weak`.
- A borrow checker and lifetimes.
- Pointers into objects, and for now a `Ref` to part of one: a root and an
  offset would be sound and would make every `Ref` two words. A part is
  reached through a `Ref` to the whole, as in `at(r, i).position.x`, and a
  run of elements is a `Slice`.
- The 32-bit memory.
- Macros, quotation and symbols.
- Continuations that run twice.
- Trait objects, supertraits and method-call syntax.

## Open questions

1. **Names.** `Vec` for the sequence whose length is known when it is
   made, and `finish` for the clause of a body that comes to its end, are
   mine.
2. **Lambdas as `|x| x + 1`.** It parses: there is no `|` operator, so a
   bar after an expression can only start the next `match` arm, and a bar
   where an expression starts can only be a lambda. The cost is one
   character with three jobs, in `enum`, `match` and lambdas.
3. This sketch is being read adversarially, and a spike is measuring what
   emitting Rust would cost and buy. What they find goes here.

## The order of work

1. This sketch, reviewed by the owner and then read adversarially.
2. The tree-sitter grammar, with a corpus.
3. The compiler in Rust, a slice at a time, each ending in programs that
   run on Node and print what they should:
   1. scalars, functions and tail calls;
   2. structs, enums, tuples, arrays and `match`, with their layout;
   3. `Box`, `Vec`, strings, moves and drops;
   4. `Ref`, stamps and slices;
   5. closures, `Fn` and `FnOnce`;
   6. generics and traits, by one copy per use;
   7. rows, then handlers: answering clauses, state, `Return`, `Continue`;
   8. `extern`, the runtime, and tasks.
4. The standard library, brought over as programs need it.
5. The GPU, and the first application.

**What comes over from `snail-scheme`:** its test programs' expected
output as fixtures; the row rules and the handler lowering of PR #1048;
the Rust runtime crates and the wgpu host; the WGSL kernels and the tensor
library's design; the hosts' JavaScript. Last Mile, Hearsay and IYGTW are
not ported, and neither is the sockets stack.
