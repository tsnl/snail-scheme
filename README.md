# `snail`

A tiny, portable, and versatile object-oriented, pure functional programming language.

Development targets Python 3.14 only. Run `make` to generate the parser, install
dependencies into the virtual environment, and check the code. The default
target depends on `sync` and `check`; `check` also depends on `sync` and runs Ruff
linting, verifies formatting, and runs strict Basedpyright type checking. Both
explicit and inferred `Any` are reported as errors.

Run `make format` to format Python files, or `uv run ruff check --fix .` to apply
safe lint fixes. Modernization fixes that Ruff considers unsafe require manual
review before applying `--unsafe-fixes`. Run `make typecheck` for type checking
alone. Ruff enforces modern syntax where it has a rule; it does not require
every construct to be a feature introduced in Python 3.14.

## Compile and run

Put Binaryen's `wasm-as` and `wasm-opt` on `PATH`. Node must support tail
calls, and 64-bit memories for `--arch wasm64`. The compiler takes a source file
and the struct containing a zero-argument static `main` method:

```sh
uv run snail build examples/hello_world.snail HelloWorld
uv run snail run examples/hello_world.snail HelloWorld
uv run snail build examples/hello_world.snail HelloWorld --target browser
uv run snail run examples/hello_world.snail HelloWorld --arch wasm64
```

Outputs are written under `build/snail/`. `build` prints the generated entry
point. `run` builds and executes NodeJS bundles, or serves browser bundles over
localhost and opens the browser (Ctrl-C to stop). Targets are `nodejs` (the
default) and `browser`. `--arch` says how wide an address is: `wasm32` (the
default) or `wasm64`. `--emit ast`, `--emit lir` and `--emit wat` stop at that
stage and write it beside the bundle; `--emit check` stops after lowering and
writes nothing.

## The language

Each file is a module, named by its path from the entry file's directory:
`geo/points.snail` is `geo.points`. A file starts with what it exports, then
what it imports, then its definitions: structs, enums, traits, impls and
consts. A file that exports or imports nothing leaves that clause out.

```snail
export { Point, Area }
import {
    geo.shapes { Circle }
}
```

Exporting a struct, enum or trait exports its bundle: the declaration and the
impls under it. Every impl of a trait is under the trait, wherever it is
written, so a trait's methods are in scope wherever the trait is; a type's own
impl is under the type. A call finds methods only among the impls in scope where
it is written. An impl must be in the module that declares its type or its
trait, so every module sees the same impls of a trait. The prelude,
`common.prelude`, is imported whole by every module; it is part of the common
library, below.

A struct is its fields, written in braces like a record type, `struct Vec2 {
x: Float32, y: Float32 }`; methods live in `impl` blocks. `impl Point =` gives a
type methods of its own, and `impl Point: Shape =` implements a trait. What has
nothing in it is written without the braces or the `=`: `struct Marker`,
`trait Any`, `impl Int8: Eq`. A value of a struct with no fields is still
`Marker {}`. A trait's
methods without a body are required of each impl; its methods with a body serve
every impl, which cannot replace them. Generic code states what it needs as
bounds, `def total<S: Shape>(shape: S)`, and inside it a type parameter has its
bounds' methods alone. So every method is checked once, where it is declared,
for every type at a time and whether or not anything calls it. Every type
parameter has a bound; `T: Any` asks for nothing, since every type implements
`Any`. An impl's method has the signature its trait declares, with the impl's
type as `Self`; the method's own type parameters correspond by position and
keep their bounds. Two impls that give one type the same trait, or the same
method of its own, are an error where they are declared when every type of one
is a type of the other. A struct's or enum's bounds hold
wherever its type is written: in fields, cases, signatures and impl headers,
checked once with rigid type parameters whether or not anything uses them, and
in bodies. `trait Eq: PartialEq` makes `PartialEq` a supertrait: implementing
`Eq` requires it, and a bound of `Eq` gives its methods. Proving a bound that
depends on itself is an error. A call looks for the method among every impl in
scope, the type's own before traits'; two that both apply in one tier, a blanket
`for<T: Shape> impl T: Describe` among them, are an error. When two traits give
a type a method of one name, `Trait.method(value, ...)` says which is meant.
There are no trait objects: every call is resolved when the caller is
specialized.

An enum is one of its cases, each with fields of its own, named as a struct's
are: `enum List<T: Any> = Nil | Cons { head: T, tail: &List<T> }`. There are no
tuples. A case is written with its enum, `List.Cons { head = 1, tail = &List.Nil }`,
in expressions and in `match` arms, which test literals, cases
(`List.Cons { head, tail }`), struct fields (`Point { x, y = 0 }`) and record
fields (`{ x, y = 0 }`) and bind names. A field a pattern does not name is not
tested, so `List.Cons` alone matches any `Cons`. A
pattern names a type as an expression does, so the type must be in scope. A
match must cover every value, and each arm must be able to match: one that the
arms before it leave nothing for is an error. A `let` binds by a pattern too,
which must match every value of its type: `let Point { x, y } = p in x + y`.

The grammar is LR(1), written like a yacc grammar for C: a ladder of tiers, one
per precedence level, each an expression of the tier just tighter or one of its
own forms, left-associative, with no precedence annotations and no declared
conflicts. `and` and `or` short-circuit; they bind tighter than `|` and looser
than a comparison. `&` and `^` bind tighter than a comparison, so `x & 1 == 0`
tests a bit. `let`, `if`, closures and `match` run as
far right as they can, so none is an operand of an operator or a receiver of
`.f()` or `[i]` outside parentheses: an expression may end in one, after `;` if
anything comes first. Bitwise `|` binds loosest, and a match arm's body has no
bare bar, so a bar after it starts the next arm: write `| A -> (x | y)`. A match
inside any arm is written in parentheses. Explicit type arguments of a method
follow `::`, as in `x.f::<Int32>(y)`, since `x.f < y` compares; a static call
keeps `T.f<U>()`.

`a == b` compares by value: it calls `a.eq(b)` from the prelude's `PartialEq`,
and `!=` calls `ne`, unless a single instruction compares two primitives. `Eq`,
whose supertrait is `PartialEq`, adds the promise that every value equals itself;
floats are `PartialEq` only. `derive(PartialEq, Eq)` after a struct or enum, by
convention on the next line, writes these impls: field by field, or case then
its fields, with each type parameter bounded by the trait too:

```snail
struct Point { x: Int32, y: Int32 }
derive(PartialEq, Eq)
```

`Text`, spans and arrays compare their
elements, in order, by impls in the prelude. Nothing compares by identity.

`fmt("first {}, total {}\n", first, total)` is the format's text with each value
in place of its `{}`; `{{` and `}}` are braces. The format is a literal, so its
values are counted when the program is compiled, and the text is built in one
new array however many values there are. A value needs `Display`, whose one
method `display(self) -> Text` numbers, `Bool` and `Text` have; a type implements
it through its parts: `def display(self) -> Text = fmt("({}, {})", x, y)`.
Building text is pure; writing it out is an effect, and goes through an extern.
`a.concat(b)` joins two texts. `<<` and `>>` shift integers.

Parameters and fields state their types. A `let` may leave its type to be
inferred; a method that states no result returns `Unit`. `a; b` runs `a` for its
effect, then answers `b`. Nothing is mutated, so a value `a` computed would be
lost: `a` must be `Unit`, and `let _ = a in b` drops a value on purpose.

A closure is written as in Rust, `|x: Int32| x + k`, and has a type like
`Fn(Int32) -> Int32`; a parameter's type may come from where the closure is
passed. It is handed the values it mentions, as a call is its arguments. A
closure cannot name itself, so it is never recursive, and nothing in the
language is ever mutated. Call one with `f(x)`, which hands the closure on:
`*f(x)` keeps it for another call. A closure held in a field is called as
`(p.f)(x)`.

A struct, a record, an enum and an array are values, held inline wherever
their owner is: in a local, in a field, in another value. Copying one copies its
bytes. `&T` is the one pointer: `&e` puts the value of `e` in a box on the heap,
and `p.*` copies it out. A field `p.x`, a method call `p.f()`, an index `p[i]`
and a pattern reach through a box without `.*`. A type that holds itself holds
a box of itself, `enum List = Nil | Cons { head: Int32, tail: &List }`; one
that holds itself directly has no size, which is an error.

There is no garbage collector, and nothing to free by hand. Every box, and
every array a span or a `Vec` refers to, counts its owners, and the compiler
writes every change to that count. A value that holds one is used once: passing
it to a call, storing it in a new value, binding it with `let`, matching on it,
capturing it in a closure or returning it hands it on, and the variable is given
up. `*x` is another owner of what `x` holds, taken in constant time, so that `x`
is still there afterwards; it is the only way a block comes to have two owners.
`*p.name` keeps `p` and copies the field, and `*tree.insert(5)` keeps `tree`.
Handing a variable on where it is used again later, without the `*`, is an
error.

```snail
let grown = Main.insert(tree, 5) in ...     ## `tree` is given up
let grown = Main.insert(*tree, 5) in ...    ## both are kept
```

Reading gives nothing up: an operator, `fmt`, a length, and a field or an
element that holds no block. A value with no box, span, `Vec`, text or closure
inside is copied freely and costs nothing. A value of a type parameter is used
once like one that holds a block, whatever the parameter stands for.

Nothing is mutated, so boxes cannot form a cycle, and a block is freed as soon
as its last owner goes. A box with one owner that is taken apart by a `match`
is rebuilt in the same block by the next `&` of its size, and `set` writes into
a `Vec` or a span's array where it is when nothing else refers to it. So
`Main.insert(tree, 5)` changes the tree in place, and `Main.insert(*tree, 5)`
copies the path to the new key and shares the rest.

A type of size zero, such as `Unit`, a struct of nothing but such types, or an
array of none of them, is erased: it is never stored, passed or returned, though
the code that computes it still runs. A function returning `Unit` returns
nothing.

`USize` is as wide as an address, 32 bits on `wasm32` and 64 on `wasm64`: array
indices and lengths are `USize`. A literal's type is never inferred through an
expression. An integer
literal is `Int32` and a float literal is `Float64`, unless the literal itself
stands where a type is stated: the value of an annotated `let`, an argument, a
field, or the other operand of an operator. So `let x: Float32 = 0.1` and
`x * 2.0` are `Float32`, but in `let y: Float32 = 1.0 / 3.0` both operands are
`Float64` and the `let` is an error: write `Float32(1.0) / 3.0`. A sign written
on a literal is part of it, so `-128` is an `Int8` where one is expected.

Integers wrap around: `+`, `-` and `*` drop the bits that do not fit. `/` and
`%` round toward zero and trap on a zero divisor, and the least value of a signed
type divided by `-1` traps. A shift count is taken modulo the type's width. `-x`
is for signed integers and floats. A primitive type applied to a value converts
it, as in `Int64(n)`: a float becomes an integer by rounding toward zero and
saturating at the type's limits, and an integer becomes a narrower one by
dropping the bits that do not fit.

A parameter may stand for a number as well as for a type. A const parameter
has a lower-case name, as a value has, and states its type, which is `USize`
for now: `n: USize`. It is written among the type parameters of a struct, an
enum, an impl or a method, and a length is written where it is used:

```snail
for<T: Label, n: USize>
impl Arr<T, n>: Label =
    def label(self) -> Text = Lists.labels(self, 0, fmt("{}:", n))

struct Lists

impl Lists =
    def sum<n: USize>(values: Arr<Int32, n>) -> Int32 = Lists.sum_from(values, 0)
```

The impl is for arrays of every length, and `sum` takes one of any length,
which is read off its argument; `Lists.double<21>()` writes it out. In a body
the parameter is a `USize` value, and as a length it is no number in
particular, as a type parameter is no type in particular: the body is checked
once, and lowered once for each length it is used at.

`Pod` marks plain old data, as in Rust's bytemuck: a type that is its bytes
and nothing else. Every pattern of bits is one of its values, and no byte of it
is padding or an address. The integers and floats are `Pod`; so is an array of
`Pod` elements, by an impl in the prelude, and a record whose fields are `Pod`
and leave no gap between them, by a rule of the compiler's. A struct of such fields says so with `derive(Pod)`, and has no type
parameters yet. `Bool` is not `Pod`, nor is anything that holds a box, a span or
a text. `value.cast::<To>()` is the same bytes as a value of another `Pod` type
of the same size: `1.0.cast::<UInt64>()` is the bits of a `Float64`, and
`n.cast::<Arr<UInt8, 4>>()` the bytes of a `UInt32`, least first. Sizes that
differ are an error, reported where a generic method is used when it is one
that casts its type parameter.

`const tau: Float64 = 6.283185307179586` names a value for the whole module,
between its other definitions. It is worked out when the program is compiled;
one that is not a single number is in the module's data, so reading it copies
nothing and builds nothing, where an array literal in a method is built each
time it is evaluated. For now a const's value is a literal: a number, or an
array or a record of literals, nested as deep as needed. Its type is stated,
and is `Pod`. A const's name is lower case, and a module exports and imports it
by that name, like a type. In a method, a parameter, a field or a `let` of the
same name comes first.

Recursion is the only loop. A call in tail position does not grow the stack, so
a loop over many values is written as one: it passes what it has so far to the
next call, as `sum` in `examples/arrays_records.snail` does. Any other recursion
is as deep as the stack allows.

A method the runtime supplies is an `extern def` in an impl block, with the name
the runtime knows it by. It is called like any method,
`Print.print(fmt("n = {}\n", n))`, and it can be the method a trait requires. A
struct holds fields alone, so it imports nothing itself.

```snail
struct Print

impl Print =
    extern def print(text: Text) from "snail_runtime__print_utf8"
```

An extern def has the signature of any def, `self` included, but no type
parameters, and its impl has none either: the runtime supplies one function,
not one for each type. The compiler trusts the declared signature; instantiation
fails on an import the runtime does not supply. The runtime is handed a scalar
as it is and the address of anything else, which it reads in the program's
memory and only borrows; for a result that is not a scalar it is handed the
address to write at.

An array and a span are different things. `Arr<Int32, 3>` is an array: three
values, held inline like any value, its length a constant written in the type.
It is on the heap only when it is boxed, `&Arr<Int32, 3>`. `Span<Int32>` is a
span: a view of some count of values in a boxed array. Both are builtin, and
are written as any generic type is; a number is a type argument of `Arr` alone.
An array's value is written in brackets, `[1, 2, 3]`. `a.span()` is a span over
all of an array: it shares the box of a `&Arr<Int32, 3>`, and an array held
anywhere else goes into a new box first. Nothing converts one implicitly.
`s.subspan(start, count)` is a span of `count` values from `start`, in the same
box, and traps unless they are all within `s`. Indexing checks an array's
length or a span's count. Both have `len()`, and both compare with `==`.

A span is also the array whose length is known only as the program runs.
`Span<Int32>.make(count, |i| Int32(i * i))` is a span over a new boxed array of
`count` values, the one at each index what the closure answers for it. It is
the one builtin way to make such an array; the rest is written with it, as a
join of two spans is: `Span<Int32>.make(a.len() + b.len(), |i| if i < a.len()
then a[i] else b[i - a.len()])`.

`Vec<Int32>` is an array on the heap whose length is known as the program
runs, held as one pointer. `Vec<Int32>.make(count, |i| 0)` makes one; `v[i]`,
`v.len()` and `v.set(i, x)` read and replace its values, and `v.span()` is a
span over all of it, in the same block. A loop that hands a `Vec` to itself
and sets one value each time writes into one block throughout.

`Text` wraps a span of its UTF-8 bytes, `Span<UInt8>`, which `text.utf8()`
returns without copying. `Text.try_from_utf8(bytes)` goes the other way, and copies
nothing either: it is `Option.Some { value = text }`, the text over a span of
bytes, or `Option.None` when they are not well-formed UTF-8. A string literal's
escapes are `\n`, `\r`, `\t`, `\0`, `\\`,
`\"`, and `\u{1F40C}` for the Unicode scalar value in the braces; any other is an
error. A literal's bytes are in the module's data and are never copied or freed.

## The common library

The modules in `src/common` are written in Snail and come with the compiler.
`src/common/utf8.snail` is `common.utf8`, and a program imports it like any
module, `import { common.utf8 { Utf8 } }`. `common` and every name under it are
the library's: no file beside the entry is read for one. A program is compiled with
the library's source, and carries only the methods it reaches.

- `common.prelude` is what every module sees without importing it: `Any`,
  `PartialEq`, `Eq`, `Display` and `Pod`, and their impls for the builtin
  types; `enum Option<T: Any> = None | Some { value: T }`; and the methods of
  builtin types, such as `Text.try_from_utf8`. Only the prelude can give a builtin type
  a method, and such a method is in scope everywhere.
- `common.utf8` has `Utf8.valid(bytes)`: whether bytes are well-formed UTF-8.
- `common.digits` has `Digits.signed` and `Digits.unsigned`, an integer's
  decimal digits, and `Digits.float32` and `Digits.float64`, a float's: the
  fewest digits that read back as the same value at its own width, spelled as
  JavaScript spells a number. This is how numbers implement `Display`.
- `common.shortest` finds those digits: `Shortest.of` is Schubfach, for both
  widths. `common.powers` holds the powers of ten it multiplies by, as a const,
  which a program carries only if it prints a float.

## Compiler passes

- `parser.py` builds the immutable syntax tree of `ast.py` from Tree-sitter's.
- `scopes.py` declares what each module names, and holds what is known of each
  type: its fields, its size, the impls that apply to it, the methods it has
  (`types.py`).
- `typer.py` is the type rules: a visit function takes the types of a node's
  parts and answers the node's type. It visits nothing itself.
- `lower.py` walks each body once, handing the results for an expression's
  parts to the typer and to its own lowerer, so lowering checks types as it
  goes. Nothing only checks. Every declaration is lowered where it is written,
  with its type parameters standing for nothing: that reports its errors, and
  what it lowers is thrown away. Then, starting from `main`, each method a call
  reaches is lowered once per set of type arguments, and kept. `builtins.py`
  holds the primitive types' representations, operators and conversions.
- `lir.py` is the lowered program: functions whose bodies are expression trees
  over scalars and addresses in one linear memory. `--emit lir` prints it.
- `wasm.py` prints that IR as Wasm text, with the allocator and the counting of
  owners, which are Wasm too: nothing in the runtime allocates.
- `dist.py` assembles and optimizes the module with Binaryen and writes the
  bundle.

`doc/linear-memory.md` says how values are laid out, how calls pass them on a
stack of frames and still make tail calls, and how owners are counted.

Run `uv run python -m unittest discover -s tests`. Backend execution tests require
Binaryen and Node on `PATH`; otherwise those integration tests are skipped.

## Runtime

`src/snail/snail_runtime_common.mjs` instantiates a program and supplies its
one import, writing text out, which it reads straight from the program's memory.
`snail_runtime_nodejs.mjs` and `snail_runtime_browser.mjs` load the
module and write output for their platform. A bundle copies the common module and
its target's, and starts the program from `main.mjs` (NodeJS) or an inline script
in `<entry>.html` (browser).
