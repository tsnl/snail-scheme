# Linear memory

How the compiler represents values, passes them, and frees them, in one linear
memory with no garbage collector. `lower.py` decides everything here; `wasm.py`
prints it and emits the allocator.

## What the owner decided

- No WasmGC. Values live in Wasm locals and in one linear memory.
- Structs, records, enums and `Arr<T, n>` arrays are inline values. Copying one
  copies its bytes.
- `&T` is the only pointer: a reference-counted box that holds one `T`. The
  compiler inserts every change to a count. There is no `Box` and no `Drop`.
- `p.*` copies the value out of a box. Field access and method calls go
  through a box without writing `.*`.
- An array and a span are different things. An array `Arr<T, n>` is a value, held
  inline wherever its owner is; it is on the heap only when it is boxed,
  `&Arr<T, n>`. A span `Span<T>` refers to the contents of a boxed array.
- A pointer and a span both put what they point at on the heap: making either
  of a value that is not boxed boxes it.
- A type that holds itself is written with `&`:
  `enum List<T: Any> = Nil | Cons { head: T, tail: &List<T> }`.
- The target is `wasm32` or `wasm64`, chosen when compiling.
- No Rust in the runtime. The compiler emits the allocator as Wasm.

## What was chosen while building it

The owner has seen these but not confirmed each one.

- `&e` puts the value of `e` in a new box. `&` is a prefix operator beside
  `-`, `!` and `~`, and a type former: `&Point`, `&Arr<Int32, 4>`.
- A box is seen through wherever a value is read: a field `p.x`, a method call
  `p.f()`, an index `p[i]`, and a pattern that tests something. Only making a
  box (`&e`) and copying one out (`p.*`) are written.
- A method is looked up on `&T` first, then on `T`.
- The prelude implements `PartialEq`, `Eq` and `Display` for `&T` through `T`.
- `a.span()` shares the box when `a` is a `&Arr<T, n>`. When `a` is an array held
  anywhere else, the array is copied into a new box first.
- A type with no finite size (`struct S { s: S }`) is the error `infinite-size`,
  reported where the type is declared.
- `snail build file.snail Entry --arch wasm64`; `wasm32` is the default.
  `USize` is the address's width.

## Representation

A value is one of three kinds:

| Kind | Types | In Wasm |
| --- | --- | --- |
| Scalar | integers, floats, `Bool`, `&T` | one value: `i32`, `i64`, `f32` or `f64` |
| Memory | structs, records, enums, `Arr<T, n>`, `Span<T>`, `Text`, closures | an address; the bytes are in memory |
| Empty | `Unit` and other types of size zero | nothing |

Layout follows C: fields in declaration order (records by name), each aligned
to its own alignment, the whole padded to the largest. Sizes on `wasm32`, with
`wasm64` in parentheses:

- `&T`: 4 (8). A span `Span<T>` and `Text`: the boxed array, an offset into it and
  a count: 12 (24).
- A closure: the table index of its code, then its environment: 8 (16).
- An enum: a 4-byte tag, then a payload as large as its largest case.
- `Arr<T, n>`: `n` elements, each padded to the element's alignment.

The heap holds three kinds of block. Each starts with a count of its owners; a
count of -1 marks data the module came with, which is never freed.

| Block | Layout | Freed by |
| --- | --- | --- |
| Box of `T` | count, `T` | a function generated for `T`, named where the box is released |
| Boxed array, `&Arr<T, n>` | count, length, elements | one generated for the element type, which reads the length |
| Closure environment | count, table index of its own function, captures | that function, called through the table |

A boxed array stores its length because a span that refers to it has the type
`Span<T>`, which does not say how many elements to release. A `&Arr<T, n>` and
every span of it hold the same block and share its count.

A text literal is a boxed array of bytes in the module's data, with a count of
-1, and next to it a span over the array. Evaluating the literal is a constant:
that span's address.

## Frames and calls

Memory values that are not in a block live on a stack of frames, which grows
upward from the end of the module's data. The global `@sp` is its top. The
stack is 1 MiB, and a call that would pass its end traps.

A function's frame starts with room for each of its memory parameters, then
one slot for each memory value its body makes. On entry `base = sp` and
`sp = base + size`; on return `sp = base`. Slots are not reused within a call,
and nothing is mutated, so an address into the frame stays good for the call:
a `let` of a memory value binds a local to its address and copies nothing.

- A scalar parameter or result is a Wasm parameter or result.
- A memory parameter is passed by its address, a Wasm parameter too. The
  callee reads the value where the caller has it: in the caller's frame, in an
  older one, or in the module's data. Nothing is copied to make a call.
- A value read out of a block, such as what a box holds, is first copied into
  a slot of the caller: the block could be freed while the callee runs.
- A memory result is written through an `out` address the caller passes last,
  which points into the caller's frame or below it. The call's value is that
  address.
- A function whose result is a memory value ends by copying it to `out`. A call
  in tail position is handed the function's own `out` instead.
- A tail call gives up the caller's frame, so a memory argument in that frame
  would not outlive it. Each is copied out past the frame and then down into
  the room the callee's frame keeps for it, whose address is passed instead.
  An argument that is the caller's own parameter for the same room stays where
  it is: a loop hands its parameters on without copying them. Recursion stays
  in constant stack, on both stacks.
- A function that makes no memory value and takes none has no frame.
- An `extern def` is called the same way, and only borrows what it is passed.

## Ownership

A block is owned by each value that holds its address. Values are immutable
and evaluation is strict, so no cycle of boxes can form, and counting frees
everything.

Counts follow Perceus (Reinking, Xie, de Moura and Leijen, "Perceus: garbage
free reference counting with reuse", 2021): a value moves by default, and a
block with one owner is reused where it is. Unlike Perceus, a second owner is
never implied: the source writes `*x` wherever a block comes to have two.

- A value that holds a block, or whose type has a type parameter, is used
  once. Handing its variable on where the variable is used again later is the
  `given-up` error, unless it is written `*x`. `LastUses` notes each variable
  written without `*` that is live after its mention, and lowering keeps the
  note on the value as it flows through fields, indexes and views; where a
  value that still carries it is handed on, the copy was not written.
- `*x` changes nothing that is lowered: it is the mention of a variable that
  is not its last, which is counted or lent as before.
- A call keeps an argument for its caller where the callee only reads it, and
  counts nothing. This is found by the compiler and changes only how fast a
  program runs: a method is lowered once for each way it is passed its
  arguments.
- A box that a `match` takes apart is let go of there. If its count was one,
  its parts move out uncounted and its block is kept for the next box of the
  same size in the arm; otherwise the parts are counted and the count drops.
- A call whose answer fills the last field of a new box is given the field's
  address and made a tail call, so a list is rebuilt in constant stack.

- A variable owns its value: a parameter, a `let`, a name a pattern binds. So
  does the call for a value it just made.
- The last use of a value hands it on, and counts nothing: to a callee as an
  argument, into a new struct, record, case, array, box or closure, or to the
  caller as the result. The new owner releases it in its turn.
- A use before the last, where the value has to be owned, counts one more
  owner of each block the value holds. Passing a text to two calls counts it
  once.
- Reading counts nothing: a field, an index, a length, an argument of an
  `extern def`. What is read stays where it is, in its owner.
- What is handed to nobody is released where it is used no more. A value read
  for the last time is released after the reading. A variable one branch uses
  and another does not is released on entry to the other; so is a parameter
  the body never uses, before anything else.
- A name bound by a `let` or a pattern owns its own copy of what it names, so
  that the value it was read out of can be released before the body runs. For
  a value the call already owns, the copy is the value itself.
- A call in tail position stays one: everything else the function owned was
  handed on or released before it, since nothing after it reads anything.
- A type with no box, span, text or closure inside needs none of this, and the
  compiler emits nothing for it.
- Each type that does gets generated functions to keep and to drop the blocks
  inside it; an enum's are found by its tag, and an array's by a loop written
  as a tail call.
- A box is freed before what it held is dropped. Freeing only links the block
  into a list through its first word, and dropping never allocates, so what
  the box held is still there to drop; and that order leaves the drop in tail
  position, so a list of 100,000 boxes is freed in constant stack.

`lower.py` does this in two steps. `LastUses` goes backward through a body once
and notes where each variable is mentioned last, and what each branch leaves
unused. Lowering then gives every value it makes, and every variable at its
last mention, to whoever takes it next, and releases it otherwise.

One case needs care. What an operand reads out of a variable is held until
all the operands are evaluated; if a later operand hands the variable away,
the earlier one takes a counted copy first. In `a.concat(f(a))`, `f` may free
`a`.

## The allocator

The compiler emits it as Wasm, with no host code. Whoever frees a block says
its size, so a block carries none.

- A size is rounded up to a power of two, 16 at least.
- Each size has a list of the blocks freed at it, linked through their first
  words. An empty list takes a block from the end of the heap, growing the
  memory.
- Memory, from address 0: 16 bytes nothing is stored in, so no address is 0;
  the module's data; the lists; the stack; then the heap.
- The exported `snail_live_blocks` is how many blocks are allocated and not
  freed. The tests fail any program that ends with one, or that grows its
  memory past 64 MB.

## The host

- An `extern def` gets scalars as Wasm values and each memory value as its
  address. JavaScript reads the bytes straight from the memory's buffer.
- For a memory result the host receives the `out` address and writes there. To
  hand back text it calls the exported `snail_alloc_bytes(length)` for a
  boxed array of bytes, writes the bytes, and stores the box, an offset of 0
  and the count at `out`.
- On `wasm64` addresses reach JavaScript as BigInt; the runtime converts them.

## What is left

- Lending a value to a callee that only reads it. A callee owns each
  parameter, so a caller that keeps the value counts one more owner for the
  call, and the callee gives it up.
- Building `&Point { x = 1, y = 2 }` in the box instead of copying it there.
- A block's size is rounded up to a power of two, which wastes up to half of a
  large block.
- A growable buffer, so that text built in a loop is not copied on every turn.
  `Span<T>.make` builds a span of a length known only as the program runs, in
  one piece.
