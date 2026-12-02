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

Put Binaryen's `wasm-as` and `wasm-opt` on `PATH`. Node must
support WasmGC. The compiler takes a source file and the class containing a
zero-argument static `main` method:

```sh
uv run snail build examples/hello_world.snail HelloWorld
uv run snail run examples/hello_world.snail HelloWorld
uv run snail build examples/hello_world.snail HelloWorld --target browser
```

Outputs are written under `build/snail/`. `build` prints the generated artifact
path. `run` builds and executes NodeJS bundles, or serves browser bundles over
localhost and opens the browser (Ctrl-C to stop). `--emit` stops at an
intermediate stage without execution.

Serve the browser bundle over HTTP. `--emit ast`, `--emit check`, `--emit lir`, and
`--emit wat` write intermediate artifacts (`.ast`, `.lir`, or `.wat`) to that
same directory. `--emit check` only validates and writes no artifact. Both positional arguments are always
required, including for `--emit ast`. Targets are `nodejs` (the default) and
`browser`; `--emit bundle` is the default output.

Static invocations have their own syntax node (`Type.method()`); field access
always needs a value receiver. Runtime functions are declared inside classes:

```snail
class Print =
    extern print_utf8(text: Array(UInt8)) from "snail_runtime__print_utf8"
```

Externs require typed parameters, cannot declare `self`, and default to a `Unit`
return type. The compiler trusts the declared signature; instantiation fails on
an import the runtime does not supply.

`Text` is represented by an immutable UTF-8 GC byte array. `text.utf8()` exposes
that backing array without copying. The JS runtime reads it through exported
length and byte accessors, since GC arrays are opaque to JavaScript.

## Compiler passes

- `lir.py` defines frozen dataclasses for functions,
  basic blocks, named SSA values/instructions, and block parameters. Classes
  become boxed record layouts. `--emit lir` prints a compact textual form.
- `lower.py` specializes reachable methods and desugars expressions into that IR.
- `wasm.py` translates that IR to WasmGC WAT. A simple block-dispatch loop handles
  control flow, and GC structs/arrays hold aggregate values. Recursive type
  groups are emitted separately so independently built runtime types can link.
- `dist.py` handles subprocesses and bundle files.

The initial backend specializes direct calls; it does not implement virtual
interface dispatch. Inherited methods receive a projected base record. Reference
equality is identity equality. Downcasts currently require boxed reference
types. Unresolved types need annotations; polymorphic literal aggregates can be
specialized at each use, while polymorphic computed bindings need a concrete
annotation. A specialization limit diagnoses unbounded polymorphic recursion.

AST, types, and finished LIR are immutable; the lowering builder mutates local
lists to avoid copying accumulated instructions on every emission. The Python
program is not referentially transparent: Tree-sitter retains internal
state, type-variable UUIDs are fresh, and the CLI/distribution layer performs
I/O and launches subprocesses. Self-hosting will also require the language and
runtime to support the compiler's algorithms and these interfaces.

Run `uv run python -m unittest discover -s tests`. Backend execution tests require
Binaryen and Node on `PATH`; otherwise those integration tests are skipped.

## Runtime

`src/snail/snail_runtime_common.mjs` instantiates a program and supplies its
imports; `snail_runtime_nodejs.mjs` and `snail_runtime_browser.mjs` load the
module and write output for their platform. A bundle copies the common module and
its target's, and starts the program from `main.mjs` (NodeJS) or an inline script
in `<entry>.html` (browser).
