# Working on `snail-scheme`

`CLAUDE.md` is a symlink to this file; edit `AGENTS.md`.

Make the implementation educational to read. Follow the program from located
syntax through resolved IR, WasmGC, and the Rust scalar services.
Keep each pass's inputs, outputs, and decisions visible in its module.

- `snail-scheme` is a statically-typed Scheme successor. Its macros expand
  into one typed language; it does not implement R7RS or a separate dynamic
  Scheme compatibility layer.
  Every library that ships lives under `src/`, with paths matching library
  names and `.sld` sources: the core under `src/snail/core/`, the shell built
  on it under `src/snail/shell/` (#566),
  and the compiler among them at
  `src/snail/shell/compiler/`, written in `snail-scheme` importing only
  `(snail core base)`, `(snail core table)` and `(snail core io)`, so it
  compiles itself.
  Host-specific code lives only under `host/`: `chez/` for stage 0,
  `native/` for Node, `browser/` for the page, but for Node's GPU host,
  a Rust addon over wgpu in `crates/snail-scheme-gpu`. Editor support
  lives under `editors/`: the tree-sitter grammar and the Zed extension.
  Rust crates live in `crates/`. Comparisons with other implementations live
  under `benches/`, each in an environment of its own. No program or
  library may depend on JavaScript: hosts beyond Node and the page, such
  as workerd, are the long-term direction
  ([Runtimes](doc/book/runtimes/index.md#direction)). Surface macros expand away before checking. See
  [the language chapters](doc/book/snail-scheme/index.md).

- Stage 0 loads an explicit library closure through `host/chez/load.scm`:
  the host's `base`, `table`, `io` and `forms`, the build driver, and the
  compiler's own libraries. The loader translates the library envelope to
  native Chez libraries and erases typed forms. It rejects application
  libraries outside that closure; adding a dependency is a deliberate edit
  to the loader. Test support has its own allowance in test mode. The
  compiler reads record fields with `(● record label ...)`; stage 0 maps
  that form to the same mutable record slots. Stage 0's one product is the
  stage 1 command line, `bootstrap/cli.scm`, built by `scripts/bootstrap`,
  and the command line builds everything else as scripts, run as
  `./snail-scheme run --target node FILE`. Every build writes one linked
  module, `NAME.wasm`, which `--release` also optimizes; a Node build
  wraps it in an npm package, and making an executable of that is left to
  Node's tools.
  Stage 0 does nothing else: the test suite builds its programs with the
  command line (`tests/run.scm`, itself a `snail-scheme` program), and only the compiler's unit tests run on
  Chez (`tests/unit.scm`).

- The one data declaration is `enum`. `record` is a macro of
  `(snail core base)` for an enum of one case named after it, which is what
  makes a type a record: its constructor has its name, and its fields are
  selected by label. A constructor is a function, applied by position or
  by label with `new`. Prefer a macro over a core form where `syntax-rules`
  can say it.
- Ordinary records and arrays are immutable in a program by default. Return
  updated values. Only the runtime owns mutable port, channel, generator-cursor
  and scheduler state behind opaque handles. During the prototype migration,
  an entry that still requires shared mutation declares `(legacy-mutation)`.
  The compiler checks the entry's definitions and the specializations it
  reaches, including imported callbacks and class methods. The Wasm engine
  collects heap values. The backend can reuse the backing store of a fresh
  private loop accumulator after it proves the old version is unobservable.
  GPU resources still require explicit disposal.
- A top-level `(define name value)` is a cached thunk: its initializer runs
  at most once, on the first read, performs nothing, and every read
  shares the result. `(define (name parameter ...) ...)` is shorthand for
  defining a lambda, and a lambda takes the same typed header. Preserve
  typed headers and `(Fn ... → ...)`. Every top-level definition states
  its type, a function by its header and a value as `(define name (→ Type)
  value)`: the checker infers nothing for a top-level name, only what a
  body leaves unwritten, as a local lambda that annotates nothing.

- Use type checking to prove invariants that enable optimization. Preserve
  evidence about representations and foreign boundaries
  through lowering, so later passes can act on established facts. Keep runtime
  checks where those facts cannot be proved statically.
- A function's effect row declares what invoking it can perform, including
  through callbacks. Use `(! IO Suspend)` for a potentially waiting host
  operation and an empty row for a pure operation. An `effect` declares a
  nominal family independently of records and type classes. `handle`
  discharges its label. Clauses return the result of their operation.
  Only `call/cc` captures a continuation. Applying a one-shot `Resume`
  abandons its invoker and restores the saved computation and bindings.
  Preparation analyzes specialized calls to decide which frames to save.
- A capability grants access to a particular service. A program asks for one
  through the parameters of `main`. A closure can capture an output port,
  and its function type still records the effects of writing to that port.
  Port operations return a `Result`; chain them with `result-let*`.
- Use runtime senders and streams to pass values between tasks. A channel
  buffers messages, and a single-pass generator can yield on demand.
  The runtime owns queue and cursor identity. See [tasks](doc/book/runtimes/tasks.md)
  and [effects](doc/book/snail-scheme/suspension.md#declared-effects).
- Parse, don't validate: turn syntax and external data into structured values
  whose construction establishes the required invariants. Carry that evidence
  forward instead of returning a Boolean and repeatedly checking the same raw
  data. Keep unsafe assumptions explicit at the boundary that introduces them.
- Keep nothing for legacy. `snail-scheme` is early and in active
  development, and a breaking change is better than a compatibility path:
  no migrations of old saves or stores, no readers of earlier layouts or
  ABIs, no fallbacks to what a change replaced, no deprecated aliases.
  A change deletes what it supersedes and updates its callers.
- Prefer threading pass state through functions and returning the new value.
  When threading would nest a function six deep, name the sequence with a
  local binding form, as `threading` does in `src/snail/shell/compiler/core.sld`.
  In a migration entry, a function that writes a field or array held by a
  parameter still has a trailing `!`; the formatter checks this convention.
- Prefer cohesive single-file modules with named sections. A large file can
  explain one subject well; extract a file only for a substantial new subject.
- Put each Scheme import specification and record field on its own line.
  Name pure field replacements `<accessor>-set`, without a trailing `!`;
  reserve `!` for mutation.
- Name types, records, enum cases and classes in Upper-Kebab-Case
  (`Standard-Output`, `Not-Found`, `Camera-3D`), as everything else is in
  lower-kebab-case; never PascalCase. WGSL keeps its own spelling: a struct
  `Pod` derives drops the hyphens (`Splat-Camera` is `SplatCamera`).
- Write section headers as `;; ---- Title ----` in Scheme,
  `// ---- Title ----` in Rust, with sentence
  case and a blank line on each side.
  Keep unit tests in a final `Tests` section of their implementation module.
  Each tested compiler module exports one `test-<module>` entry point under
  the `snail-tests` feature; test cases and helpers stay private. Test
  `snail-scheme` libraries with programs and their expected output. Keep
  integration fixtures, runners, and shared assertion support in `tests/`.
- Target **ten lines of logic per function**. Name complete operations, not
  fragments introduced to meet a count. Exhaustive dispatch, data definitions,
  atomic VM transitions, and tests may be longer when keeping them together
  exposes their contract.
- Use concrete data and direct control flow. Helpers should establish a useful
  guarantee, with effects apparent at the call site. Avoid
  forwarding layers, generic callback frameworks, and speculative abstractions.
- Take inspiration from [Per Vognsen's Bitwise](https://github.com/pervognsen/bitwise)
  and [Resin's discussion](https://github.com/tsnl/resin/blob/main/doc/bitwise.md):
  representations explain operations, and control flow teaches the problem.
  Adapt those principles to Scheme and Rust rather than copying architecture.
- Use the pinned [simplify skill](.agents/skills/simplify/SKILL.md) for focused
  explanation and refactoring of newly written modules. Keep backend cleanup
  within those modules; preserve the structure of the landed frontend.
- Keep GC and slot-lifetime invariants beside the code that relies on them.
  Wasm engines trace managed references. Rust scalar providers own external resources
  behind explicit handles. Resource cleanup must not retain its managed wrapper.
- Write core runtime functionality in Rust, in `crates/snail-scheme-support`,
  and use crates.io's libraries rather than porting them: a `snail-scheme`
  library wraps the runtime's exports with `extern`s, as `(snail shell text)`
  wraps ICU4X. A service a few programs need is a Cargo feature, which the
  builder selects by the libraries a program reaches
  (`(snail shell project build)`, "Programs").
- Chez is stage 0 of the bootstrap: it must keep running the compiler's
  source, so the compiler avoids behavior the two hosts would disagree on,
  such as integer overflow and the order of table keys. Chez evaluates a
  top-level value where it is defined, so in the compiler's source a value
  comes after everything its initializer uses; `make bootstrap` fails with
  "undefined variable" when one does not.
- Update the relevant [book chapter](doc/book/SUMMARY.md) when contracts or
  module responsibilities change; the
  [compiler tour](doc/book/snail-scheme/compilers.md) lives there. Track open
  work in [GitHub issues](https://github.com/tsnl/snail-scheme/issues).
  Keep proposed APIs explicitly distinct from implemented behavior. Do not
  duplicate the book in proposal documents or progress trackers.

Work inside `nix-shell`, which provides the pinned tools CI uses (`shell.nix`,
pinned by `npins/`), Binaryen's `wasm-opt` among them. NixOS is the primary
development platform. See [getting started](doc/getting-started.md) for the
pinned shell and platform-specific setup.

Run the relevant checks locally and have them pass before pushing. A local
run answers in minutes what CI answers in tens of minutes, and it reproduces
a failure as many times as a fix needs; pushing to see what breaks spends
that time for a worse report. Push when a change is verified, not to find out.

Measure performance from traces ([Traces](doc/book/snail-scheme/toolchain.md#traces)):
`SNAIL_TRACE=FILE` on Node, `TRACE=FILE node tests/browser/page.mjs ...`
for a page, opened in Perfetto. Benchmark from the spans the code already
has, not from timers added for one measurement. The host's spans stay in
the checked-in code: the scheduler's turns, GPU submits and reads, and
each pass on the device. Add a span with `span` or `traced`
(`host/browser/trace.mjs`) where time passes from one party to another,
and keep it.

Relevant checks are `make test`, `make check`,
`cargo test --manifest-path crates/snail-scheme-support/Cargo.toml`,
`cargo test --manifest-path crates/snail-scheme-gpu/Cargo.toml`, and
`cargo fmt --all -- --check` with the `--manifest-path` of each crate,
`crates/snail-scheme-support/Cargo.toml` and
`crates/snail-scheme-gpu/Cargo.toml`.
Stage 0 rebuilds the command line whenever its
source changes; compiler changes must also pass `make bootstrap`, which
rebuilds from Chez alone and checks that Chez and the compiled compiler
emit the same text for it.
Backend changes should execute linked Wasm; compilation alone does not test
target behavior. `(snail shell format)` is the formatter shared by `snail-scheme lsp`
and `snail-scheme format`; `make test` checks its CLI and every tracked
Scheme file. Browser changes should be seen running:
`node tests/browser/page.mjs URL SCREENSHOT` drives headless Chromium.
Show what a change looks like on its pull request with the `gh attach`
extension (`gh extension install sudosubin/gh-attach`):
`gh attach SCREENSHOT -R tsnl/snail-scheme --markdown` uploads it as a
GitHub attachment and prints the image's Markdown, for the body or a
comment. It uses a browser's GitHub session on the machine, and GitHub
shows the file's name, so name the file for what it shows.
GPU changes should run on a device: `make test-gpu` runs the GPU checks on
Node's, through wgpu on Vulkan (lavapipe on a machine without a GPU, as
CI is), and `make test-browser` on the page's, SwiftShader in headless
Chromium.

## Applications

An application is a script, `src/apps/NAME/main.scm`. Every program's entry,
an example's and a test fixture's too, is a `.scm` script; `.sld` files are
libraries. Build an application with
`./snail-scheme build --target browser src/apps/NAME/main.scm` and serve its
output directory, `build/src/apps/NAME/main`, with any static HTTP server; point
`tests/browser/page.mjs` at it to see a change. Edit in any editor; in Zed,
install `editors/zed` as a dev extension for `snail-scheme lsp`'s diagnostics
of each open script and library, formatting, hover and definitions. Each build first runs the
producers of the `generate-library` recipes it reaches; they run every
time. What matters when writing code:

- Keep what should survive a page reload in the application's Save.
- A dataset is a library to import, such as `(datasets mipnerf360 bicycle)`:
  its recipe reads the files into the machine's cache, `~/.cache/snail-scheme`,
  pinned by digest, and the build links them into the program
  ([datasets](doc/book/libraries/datasets.md)).
- A program's entry is its `main`, and the parameters of `main` are the
  capabilities it asks its target for: `(define (main (out Standard-Output)
  (gpu Host-Gpu)) ...)`, which answers `Unit` or a `(Result Unit E)`. A top
  level holds definitions alone.
- Every top-level definition states its type and is checked alone against
  it, so no use decides a definition's type, in its library or an
  importer's.
- A program runs with `./snail-scheme run --target node FILE`.
- Builds in one checkout keep private compiler scratch under `build/snail-run/`.
  Public `snail-scheme run` executes its completed generation in the caller's
  working directory after removing build scratch. Rebuilding the command line
  takes an exclusive lock on `build/lock`, so `make test` may run beside a
  build.
- The script suites (in `make test`) cover builds, and `tests/browser/`
  (`make test-browser`, in the shell's Chromium on Linux) covers the pages. `tests/lsp.mjs`
  and `tests/tree-sitter.mjs` cover the editor support. See
  [the development toolchain](doc/book/snail-scheme/toolchain.md).
