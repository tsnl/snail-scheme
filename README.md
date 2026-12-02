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

Put Binaryen's `wasm-as` and `wasm-opt` on `PATH`. Node must support WasmGC and
tail calls. The compiler takes a source file and the struct containing a
zero-argument static `main` method:

```sh
uv run snail build examples/hello_world.snail HelloWorld
uv run snail run examples/hello_world.snail HelloWorld
uv run snail build examples/hello_world.snail HelloWorld --target browser
```

Outputs are written under `build/snail/`. `build` prints the generated entry
point. `run` builds and executes NodeJS bundles, or serves browser bundles over
localhost and opens the browser (Ctrl-C to stop). Targets are `nodejs` (the
default) and `browser`. `--emit ast`, `--emit lir` and `--emit wat` stop at that
stage and write it beside the bundle; `--emit check` stops after lowering and
writes nothing.

## The language

A struct holds fields and methods, and implements interfaces; nothing inherits.
An interface's methods without a body are abstract: each implementing struct
defines them, and an interface value calls them through a vtable. Its methods
with a body serve every implementation, and a struct may not override them.
`if s: Square = shape then ... else ...` downcasts an interface value to a struct
that implements it.

Parameters and fields state their types. A `let` and a method's result may leave
theirs to be inferred; a method whose result depends on itself must state it.
Integer literals are `Int32` and float literals `Float64`; a primitive type
applied to a value converts it, as in `Int64(n)`. Recursion is the only loop, and
a call in tail position does not grow the stack.

Runtime functions are declared inside structs:

```snail
struct Print =
    extern print_utf8(text: Array<UInt8>) from "snail_runtime__print_utf8"
```

Externs cannot declare `self`, and default to a `Unit` return type. The compiler
trusts the declared signature; instantiation fails on an import the runtime does
not supply.

`Text` is represented by an immutable UTF-8 GC byte array. `text.utf8()` exposes
that backing array without copying. The JS runtime reads it through exported
length and byte accessors, since GC arrays are opaque to JavaScript.

## Compiler passes

- `parser.py` builds the immutable syntax tree of `ast.py` from Tree-sitter's.
- `lower.py` checks and lowers together. Starting from `main`, it lowers each
  method a call reaches, once per set of type arguments, so every type it checks
  is concrete (`types.py`). A generic body's errors appear per specialization,
  and a method nothing reaches is never checked. `builtins.py` holds the
  primitive types' representations, operators and conversions.
- `lir.py` is the lowered program: functions whose bodies are expression trees
  over Wasm representations. `--emit lir` prints it.
- `wasm.py` prints that IR as WasmGC text.
- `dist.py` assembles and optimizes the module with Binaryen and writes the
  bundle.

Run `uv run python -m unittest discover -s tests`. Backend execution tests require
Binaryen and Node on `PATH`; otherwise those integration tests are skipped.

## Runtime

`src/snail/snail_runtime_common.mjs` instantiates a program and supplies its
imports; `snail_runtime_nodejs.mjs` and `snail_runtime_browser.mjs` load the
module and write output for their platform. A bundle copies the common module and
its target's, and starts the program from `main.mjs` (NodeJS) or an inline script
in `<entry>.html` (browser).
