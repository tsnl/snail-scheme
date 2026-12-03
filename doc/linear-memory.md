# Linear memory

The plan for moving the compiler off WasmGC. It is worked on the branch
`linear-memory`, in place of the WasmGC back end, and lands on `main` as one
change when every test passes. Sections marked **Proposed** are choices the
owner has not confirmed yet.

## What is decided

- No WasmGC. Values live in Wasm locals and in one linear memory.
- Structs, records, enums and `[n]T` arrays are inline values. Copying one
  copies its bytes.
- `&T` is the only pointer: a reference-counted box that holds one `T`. The
  compiler inserts every retain and release. There is no `Box` and no `Drop`.
- `p.*` copies the value out of a box. Field access and method calls go
  through a box without writing `.*` (autoderef).
- An array and a span are different things. An array `[n]T` is a value, held
  inline wherever its owner is; it is on the heap only when it is boxed,
  `&[n]T`. A span `[]T` refers to the contents of a boxed array.
- A pointer and a span both put what they point at on the heap: making either
  of a value that is not boxed boxes it.
- A type that holds itself is written with `&`:
  `enum List<T: Any> = Nil | Cons { head: T, tail: &List<T> }`.
- The target is `wasm32` or `wasm64`, chosen when compiling.
- No Rust in the runtime. The compiler emits the allocator as Wasm.

## The language (Proposed)

- `&e` puts the value of `e` in a new box. `&` is a prefix operator beside
  `-`, `!` and `~`, and a type former: `&Point`, `&[4]Int32`. When `e` builds a
  new value, as in `&Point { x = 1, y = 2 }`, it is built in the box, with no
  copy.
- Autoderef applies where a value is read: a field `p.x`, a method call
  `p.f()`, an index `p[i]`, the subject of a `match`, and a pattern that meets
  a box inside a payload. Only making a box (`&e`) and copying one out (`p.*`)
  are written.
- A method is looked up on `&T` first, then on `T`.
- The prelude implements `PartialEq`, `Eq` and `Display` for `&T` through `T`.
- `USize` is the pointer's width: 32 bits on `wasm32`, 64 on `wasm64`.
- `a.span()` is a span over all of a boxed array. When `a` is a `&[n]T` the
  span shares its box. When `a` is an array held anywhere else, in a local or
  in a field, the array goes into a new box first, as `(&a).span()` would put
  it. `s.subspan` shares the box of `s`.
- A type with no finite size (`struct S { s: S }`) is an error, `infinite-size`.
- `snail build file.snail Entry --arch wasm64`; `wasm32` is the default.

## Representation

A value is one of three kinds:

| Kind | Types | In Wasm |
| --- | --- | --- |
| Scalar | integers, floats, `Bool`, `&T` | one value: `i32`, `i64`, `f32` or `f64` |
| Memory | structs, records, enums, `[n]T`, `[]T`, `Text`, closures | an address; the bytes are in memory |
| Empty | `Unit` and other types of size zero | nothing |

Layout follows C: fields in declaration order (records by name), each aligned
to its own alignment, the whole padded to the largest. Sizes on `wasm32`, with
`wasm64` in parentheses:

- `&T`: 4 (8). A span `[]T` and `Text`: the boxed array, an offset into it and
  a count: 12 (24).
- A closure: table index of its code and its environment box: 8 (16).
- An enum: a 4-byte tag, then a payload as large as its largest case.
- `[n]T`: `n` elements, each padded to the element's alignment.

The heap holds three kinds of block. Each starts with a count word; a count of
-1 marks static data that is never freed.

| Block | Layout | Freed by |
| --- | --- | --- |
| Box of `T` | count, `T` | glue for `T`, known where it is released |
| Boxed array, `&[n]T` | count, length, elements | glue for the element type, run `length` times |
| Closure environment | count, table index of its glue, captures | that glue, called indirectly |

A boxed array stores its length because a span that refers to it has the type
`[]T`, which does not say how many elements to release. A `&[n]T` and every
span of it hold the same block and share its count.

A text literal is a boxed array of bytes in the module's data, with count -1.

## Frames and calls

Memory values that are not in a block live on a shadow stack, which grows
upward. The global `sp` is its top.

A function's frame starts with its memory parameters, then one slot for each
memory value its body makes. On entry `base = sp` and `sp = base + size`; on
return `sp = base`. Slots are not reused within a call.

- Scalar parameters and results are Wasm parameters and results.
- A memory parameter is passed by value: the caller copies it to `top + offset`,
  where the callee's frame will start. Arguments are first built in the
  caller's own frame, then copied, so a nested call cannot overwrite them.
- A memory result is written through an `out` address the caller passes, which
  points into the caller's frame or below it.
- A tail call copies the arguments to `top` as any call does, moves that block
  down to `base` with `memory.copy`, sets `sp = base`, and uses `return_call`,
  passing its own `out` on. Recursion stays in constant stack, on both stacks.
- A call with no memory arguments touches no memory.

## Ownership

Every expression answers a value that is owned or borrowed.

- Owned: a new value in a slot or local of its own. Whoever receives it takes
  it or releases it.
- Borrowed: a value a binding still owns, such as a local, a parameter, or a
  field of one. It stays alive for the binding's scope.

Taking a value (binding it, storing it in a field, passing it, returning it)
moves an owned value and copies a borrowed one, retaining every box inside the
copy. Reading from a value (a scalar field, a comparison, a tag) releases an
owned value afterwards and leaves a borrowed one alone.

- A callee owns its parameters and releases them when it returns.
- A scope releases what it bound when it ends. Before a tail call, everything
  not passed on is released first.
- A type with no box, span or closure inside needs none of this, and the
  compiler emits nothing for it.
- Each type that does need it gets two functions, `retain` and `release`,
  generated from its layout: an enum switches on its tag.

Values are immutable and evaluation is strict, so no cycle of boxes can form
and counting frees everything.

## The allocator

The compiler emits it as Wasm, with no host code. Every release knows the size
it frees, so blocks carry no size header.

- Sizes round up to a class: 16, 32, 48, 64, then powers of two.
- Each class has a free list threaded through the freed blocks.
- An empty class takes memory from a bump pointer, which grows the memory.
- Memory, from address 0: a null page, the module's data, the shadow stack,
  then the heap.
- An exported count of live blocks lets the tests assert that a program frees
  everything it allocates.

## The host

- An `extern def` gets scalars as Wasm values and each memory value as its
  address. JavaScript reads the bytes straight from the memory's buffer.
- For a memory result the host receives the `out` address and writes there. To
  hand back text it calls the exported `snail_alloc_bytes(length)` for a
  boxed array of bytes, writes the bytes, and stores the box, an offset of 0
  and the count at `out`.
- On `wasm64` addresses reach JavaScript as BigInt; the runtime converts them.

## How the compiler does it

Notes for whoever writes or reads the back end.

- `lower.py` still checks and lowers in one walk. What changes is what it
  makes for a value. A scalar is an expression of that Wasm type. A memory
  value is an expression for its address: where the bytes already are, in a
  frame slot, a box, the module's data, or inside another value. Nothing is
  copied until something takes the value.
- The IR (`lir.py`) has no structs or arrays. It has scalars, `Load`, `Store`
  and `Copy` on addresses, `Frame(offset)` for an address in the current frame,
  `Outgoing(offset)` for one in the next frame, direct calls, and calls through
  the function table for closures.
- A `let` of a memory value binds a local to its address. Slots are never
  reused in a call, and nothing is mutated, so an alias is as good as a copy.
- A call binds every argument to a local in source order, copies the memory
  arguments to `Outgoing`, then calls. A callee with a memory result takes an
  `out` address last; the call's value is that address.
- A function whose result is a memory value ends by copying it to `out`. A call
  in tail position is given the function's own `out` instead, so it stays a
  tail call. The emitter turns it into: move the outgoing arguments down to
  `base`, set `sp = base`, `return_call`.
- A function that makes no memory value and passes none has no frame, and its
  Wasm is what the WasmGC back end emitted for it.
- An `extern def` is called with addresses, not copies: the host reads them
  and returns before anything can move.
- A text literal is a span in the module's data over a boxed array there, so
  evaluating one is a constant.

## Milestones

Each one ends with the tests that apply passing on the branch.

1. Layouts, the new IR and emitter, a bump allocator, and the runtime reading
   memory: scalars, structs, records, methods, generics, `if`, `let`, text
   literals, `print`, `fmt`.
2. Enums and `match`, arrays, spans, closures.
3. `&T`, `&e`, `.*`, autoderef, and the prelude's impls for `&T`.
4. Ownership: retain and release, glue, tail calls, free lists, and tests that
   nothing leaks.
5. `wasm64`.
6. Port the tests, examples and README; remove what is left of WasmGC; land.
