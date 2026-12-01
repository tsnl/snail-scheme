# Compiler architecture

The compiler has four main phases: expand, check, prepare, and emit.
Reading supplies located syntax. Preparation closes specialization requests
and produces fixed concrete code.
Emission consumes that result without revisiting source semantics.

```text
text ──read───▶ located syntax
     ──expand─▶ resolved program   unique names, declarations, field paths
     ──check──▶ typed program      types, instances
     ──prepare▶ concrete code      suspensions known, yield points explicit
     ──emit───▶ WasmGC text ──assemble/link──▶ executable module
```

`Prepared` contains declarations, concrete function definitions, an optional
root entry, exports and host exposures, and one fact of the suspension
analysis: whether the program never suspends at all. The emitter asks
preparation nothing else. Each binding a yield can return through is
marked in the code (`Yield-Let`), and whether a yield can leave an
expression is whether it holds one (`holds-yield-point?` in `core.sld`).
Every definition is function code.
A top-level value is one too: the expander wraps its initializer as
`(prim:cached-thunk (lambda () value))` and turns each read into a call, so
no later pass knows values exist. The backend emits that definition as a
function over two globals, a state and a slot: it runs the initializer on
the first call, panics if the initializer reads its own value, and answers
the slot afterwards. An initializer performs nothing, so no yield leaves
it, and the slot is written once. A value whose initializer is a literal
needs no slot and is the plain function that answers it.

The compiler is written in `snail-scheme` under `src/snail/shell/compiler/`.
Its host boundary consists of `(snail core base)`, `(snail core table)` and
`(snail core io)`.
[Chez](bootstrap.md) runs the source closure for stage zero; the normal
compiler is itself a linked Wasm program. Most passes thread state through
pure functions. The emitter uses a locally owned mutable `Module` to collect
Wasm declarations and intern types. Neither representation requires `Ref`.
A global or data segment that a module declares once, such as a string
literal's, is recorded in the module by the text that names it
(`declare-once!`), so a second use skips the declaration.

Every build compiles the whole program to one module and links it with
the Rust scalar services, as stage 0 does the command line.
Start with `examples/fibonacci.scm`, inspect its output with
`./snail-scheme wat --target node examples/fibonacci.scm`, then follow the passes
below.

## The passes

### Reading and expansion

`read.sld` turns text into atoms, identifiers and forms, each carrying a
`Loc`. The reader's token boundaries are also used by syntax highlighting.
It decodes generated-library syntax directly from bytes. A pass stops a
compile by performing `Compiler-Stop`, an operation that answers `Never`,
with either diagnostics or a typed request for a missing input;
`compiling` is the `handle` of it at each compiler entry, and
`recovering` the one around each item a pass checks.

`core.sld` defines `Type`, `Scheme`, class evidence, declarations, the
program tables shared by the passes, and the two languages of terms. The
expander writes `Resolved` terms, which have no types and keep what only
the checker can decide: annotations, named construction, and field reads
and writes by label. The checker answers `Expr`, a `Term` with its type,
which has none of those cases, so no later pass handles a form the checker
has already decided. A program's items are generic in which they hold:
`(Item Resolved)` before checking, `(Item Expr)` after. `expr-children`
is the common structural inventory of checked terms, and `with-children`
its inverse, the same term over other children: a pass that rebuilds
every term, as the checker's last step and specialization do, writes only
the cases that hold types. Each analysis still decides which children
execute, bind names or start a new scope. Data fields contain a
name and type, with no mutable/immutable flag. Every source field has one
runtime slot. Immutable programs check their own definitions after typing and
their concrete dependencies after specialization. This check sees through
a higher-order call and precedes the backend’s private reuse writes.

For a workspace build, `(snail shell project build)` ("Workspaces") follows `extends`,
checks the layers for path conflicts and supplies their `src/` directories
in order, starting with the script's layer. `inputs.sld` searches those
directories for each import. Before expansion it reads a `define-library`'s
sections through its `cond-expand`s or a `generate-library`'s producer
program. It knows no binding and holds no state.

`expand.sld` alone knows binding syntax. It loads libraries, resolves import
sets, expands hygienic `syntax-rules`, assigns unique names and converts
forms into expressions and declarations. Top-level names are discovered
before their bodies, allowing recursive and mutually recursive functions. Local bodies remain sequential. Typed `define` and bodyless `declare` share a header grammar here; `Fn` is the built-in callable type former.

A field path is resolved by the checker, since its label means nothing
until the receiver's type is known. Each hop is an `R-Read`; once the
receiver's nominal type is known, checking substitutes the record's type
arguments, resolves the label to a declared field, and answers a call of
that field's accessor. While the type is still unknown the hop is a call of
a placeholder, `%field`, that carries a hole; the hole is solved with the
field when the receiver's type is, and the placeholder is replaced by the
accessor when the definition's solution is applied. Nested fields follow object references;
there is no inline-layout path to reconstruct. `set!` is a form, not a
function: `(set! (● receiver label ...) value)` resolves its last label the
same way and becomes a call of that field's writer, so no later pass sees a
place.

`record` is a macro of `(snail core base)` over `enum`, so the expander
declares enums alone. A type whose one case has its own name is a record
(`record-case` in `core.sld`): that is where the checker lets a field be
selected by label, and where expansion generates the fields' accessors,
writers and replacers beside the constructor every case has. A derived instance
is a use of a `syntax-rules` macro that the class's library defines beside
the class and exports with it: `(deriving Serialize)` uses
`derive-serialize`, the class's name in lower case after `derive-`,
resolved where the declaration is. The expander knows no class by name. It
writes only that use, from the declaration's head, cases, field labels and
field types, so any library offers deriving for its class by defining the
macro ([deriving](macros.md#deriving)).
Every body and its evidence then go through ordinary checking.
A program's entry is its `main`: a top level holds definitions alone, and
a producer recipe gets an explicit entry function. The expander writes the
entry's start, which calls `main` with what its target provides for each
of its parameters' types ("Entries").

### Named record construction

Resolution turns `new` into a constructor and a list of initializers in written
order. Each initializer carries its resolved slot and a fresh temporary name;
the slots form a complete permutation of the record's fields. The checker
supplies the instantiated field types before checking each value, so callbacks
and generic records retain contextual typing. Its answer has no named
construction: fields already in declaration order become an ordinary
constructor call; reordered fields become sequential typed bindings followed
by that call. Specialization and Wasm emission use their existing operations.
Chez performs the same ordering at macro expansion time, using private
constructor procedures and hygienic record descriptors, with no runtime keyword
lookup for construction.

### Types and conversions

`check.sld` checks each top-level definition alone against the type it
states: it infers what the body leaves unwritten, solves class
requirements and records selected instance evidence at uses. A
definition's users need only its stated type, so one that fails stops
nothing else, and one compile reports each definition's error. Nothing is
generalized: a generic definition states its quantifiers and requirements.

An [associated type](types.md#associated-types) is kept as an application
of its name, `(Item-Of T)`, a type constructor like any other, so nothing
that compares, substitutes or names types treats one specially
(`core.sld`, "Associated types"). The checker asks what one is where a
type's head matters: once its arguments choose an instance, it is that
instance's type for it. Over a definition's own type variables it stays
what it is written as, equal only to itself. Where a metavariable stands
in its arguments, an equation it is in waits until the metavariable is
solved, as a field selection waits for its receiver, and is an error if
it never is. Specialization replaces each with its instance's type as it
makes a copy, whose types are concrete, so no later pass sees one.

A function's type has no row: types unify, and nothing is subsumed. What
a function may reach of the host is in its parameters, and the checker
tracks nothing about what a call does.

A top-level value's thunk takes nothing, so its initializer holds no
capability. A value states its type like any definition, and the expander
refuses one that quantifies anything.

### Specialization and preparation

`prepare.sld` starts with one call, `specialize`: from the program's entry and
exposures it copies each definition reached once for each set of types it is
used at, and answers the copies with their declarations, each copy's type. It
reserves a copy's name, with its type, before copying the body, which
permits recursion. A copy's name keys its types. Asking for a
reserved name again does not spend the finite specialization budget.

`prepare.sld` specializes the whole reachable graph before reading any
body, and then determines which specialized calls may capture a frame. For each
definition, each parameter of function type, each local a let binds to a
lambda, and the other function values of each type, it writes down what a
call may suspend to, in terms of the calls it makes, and solves those
equations to their least answer. A definition's own answer leaves out its
calls of the functions it is given, and each call of it adds what the
functions it gives may do, so `for-each` given a function that waits is a
call that waits, and given one that does not, is not. A call through a
parameter, in the body every caller runs, may do what any function given
for it may. The resulting `Reach` distinguishes a quiet call, one that
may only unwind, to a yield of `abort`, which nothing resumes, and one
that may need its live frames, to a yield of `suspend`. Which an
operation makes is its own: one that answers `Never` aborts, whatever
the rest of its effect does. The analysis tells no two prompts apart, so
a `with-prompt` catches nothing in it: what its body may yield, its
caller may too.

Preparation keeps tail calls in tail position. It names each other call
that may yield and the operands that must run before it. A marked
binding has two possible forms. An abort-only call unwinds on a yield. A
call that may resume gets a **resume routine** whose argument is the
call's result. Preparation records the locals the routine reads, in
first-use order, with their specialized types. When it reaches another
resume site, that site's recorded inputs tell it which locals the rest
of the path needs.

### WasmGC emission

`wasm.sld` selects one representation per concrete type. Numeric primitives
and booleans are Wasm scalars. A data type's cases decide its layout
(`layout`): one whose cases all lack fields is its case's tag, an `i32`;
one of a single case, as a record is, is that case's GC struct, each field
one scalar or reference slot; any other has a tagged base and case
subtypes. An array is an exact-sized WasmGC array; its length comes from
the array, and there is no capacity or replaceable storage. No object
carries a header beyond its fields. There is no inline record flattening or
reconstruction on field writes.

Completed source references are non-null. Internal Wasm storage and signatures
admit null so uninitialized slots and suspended results need no fabricated
source value. A control return leaves zero or null; its caller checks the yield
record before reading the result. Tail calls forward
that outcome directly. Normal construction and initialization establish when
a slot contains a source value. Host handovers keep their non-null
contracts. Linked modules must use the same internal calling convention.

A direct tail call to the current function can branch to a Wasm loop. This
also covers a named `let` and calls through a proven alias of its recursive
closure. The emitter evaluates all arguments left to right, then assigns
parameters from the operand stack in reverse order. At the loop header it
clears reference locals from the previous invocation. Captured bindings are
loaded once on function entry. The emitter keeps a Wasm tail call when
a call changes a managed parameter. Record construction and list traversal
were faster with that transfer in the WasmGC benchmarks. Tail calls to
other functions use `return_call`, and indirect tail calls use `return_call_ref`.

A named loop can carry a freshly allocated record or array through its
iterations. Copying an input array before entering the loop also provides
fresh storage, so an animation can edit its next pose while the rest pose
stays available to other tracks. Before emitting the loop, `reuse.sld` checks that its sole
entry supplies the allocation, each recursive call is in tail position,
and all intermediate uses of the accumulator are reads. Passing the
accumulator to another function, capturing it, or crossing a suspended
frame leaves its updates persistent. When the proof succeeds, the backend
emits stores for a same-layout record replacement or a flat `array-set` or `array-replace-range`
and carries the allocation around the loop. The new fields are evaluated
before the first store, so swapping two fields reads both old values.
A later argument that uses the old version also keeps the update persistent.
For a bulk update the private array may also supply the source range.
Wasm `array.copy` preserves the original contents of overlapping ranges.
The proof uses the program's uses of the allocation, so it works with
WasmGC. Perceus also supports reuse when a runtime reference count proves
uniqueness. [Perceus paper](https://www.microsoft.com/en-us/research/publication/perceus-garbage-free-reference-counting-with-reuse/).

A pure replacement creates a shallow copy of the record with one field
replaced. A mutable update writes the field in place, after both its receiver
and its value have run. Array copies support overlapping ranges. A String
is an array of its UTF-8 bytes, which nothing writes; conversions to and
from `Bytes` copy storage, and host byte staging copies an array's bytes
into linear memory.

The emitter interns concrete Wasm types before traversing their fields,
allowing recursive object graphs. Finite budgets diagnose expanding type or
specialization families instead of exhausting the host. Ordinary recursive
nominal types reuse their existing type entry.

### Effects and handlers

An effect is lowered onto the prompt primitives of `(snail core
primitive)` where it is declared (`expand.sld`, "Algebraic effects"). It
declares two sums, generic in its parameters: a request, one case per
operation holding its arguments, and an answer, one case per operation
that answers anything but `Never`, holding its result. Its prompt is a
top-level value, `id%prompt`, which preparation copies once for each set
of types it is used at, so each instantiation has a prompt of its own and
an operation and its handlers agree on it. Each operation is a function
that suspends to the prompt with its request and matches the answer it is
resumed with; one that answers `Never` aborts instead. A fourth
definition, `id%handle`, runs a body under a `with-prompt` of the prompt
and is the one place the label leaves a row: its body may perform it, and
its scheme says that the handler, `resume` and the call perform the rest.
A `handle` binds its clauses, then calls `id%handle` with its body and a
handler that matches the request and calls the clause with the
arguments and a `resume` that answers with the operation's case. Nothing
in the checker knows effects: the rows fall out of those types.

### Suspension and frames

The normal path runs straight through a successful call. The Wasm emitter
compiles each prepared resume routine on first use and reuses its function
and frame type throughout that specialized definition. Its unique local
binder names the site. On the resumed path, reaching the next
resumable call transfers control to its own routine. For a chain of 32
such calls, the emitter builds 32 resume bodies. Each suspended invocation
stores its own live values in a frame.

`suspend` and `abort` set a yield record: the prompt it is aimed at, its
value, and whether anything may resume it, which only `suspend` says. As
execution returns through named yield points, the remainder of each scope
becomes a frame: a closure of its join function and the locals its body
reads, saved on the record while its yield may be resumed. The
`with-prompt` of the record's prompt takes the frames as a continuation
and calls its handler with a `resume` that holds it. Calling `resume`
marks the continuation resumed, detaches the frames and executes them
from inside out, under the `with-prompt` again; calling it again panics,
as calling the `resume` of an aborted yield does. A `with-prompt` a
resumable yield passes on its way out is saved among the frames as one
frame. A yield nothing can resume saves no frame, and a resumption that
is never called is reclaimed like any other value.

A prompt counts its `with-prompt`s that are running, so `suspend` panics
when there is none to catch it. A host entry is the backend's own code and
cannot be left as a frame, so a yield may not leave one. A top-level
value's initializer performs nothing, so no yield leaves it either. No
primitive calls a function it is given, so every loop is the language's
own and can be left and resumed.

This is ordinary calls and explicit frames, not stack switching: any
WasmGC engine executes the same linked code, and no JavaScript continuation
mechanism is required. `call/cc`, `dynamic-wind` and multishot continuation
copying are not language features.

## Whole programs

The unit of checking is a definition, and the unit of compilation is the
program (`source->wat` in `src/snail/shell/compiler.sld`). Every top-level
definition states its type, so no use decides one. Emission then keeps only what the program
reaches from its entry and its exposures: each generic function is
specialized at the types it is used at, and every call is a direct call
within the one module. Capabilities travel as arguments, and the one global
of suspension is the yield record, which the module declares and exports.

Every invocation expands current sources, checks every library, specializes
and emits every reachable function again. There is no compiler Session,
interface fingerprint, invalidation graph or retained checked-code/Wasm cache.
Each build rebuilds its program and runs its producers. A program was once
also compiled a library at a time, each to a module of its own, linked when
it started; that went with the reload it served.

## Linking

A build fuses the program's module with the runtime's into one
(`link` in `(snail shell assembler)`, the Rust backend stage 0's
`snail-link` also uses), so calls into the runtime are ordinary calls, which
`wasm-opt` can inline in a release build.

A module's GC types are one recursion group, each supertype before its
subtypes and otherwise in the order of their names. No other module
declares them, since the whole program is one module and the host holds
its values without opening them, so nothing needs two modules to agree on
a type. A case of an enum without fields declares no type of its own.

`snail-scheme` types are checked at compile time, each library against its
imports, and nothing tests a value's type as the program runs.

### Hosts

Every import module a host provides is named for the runtime interface it
implements, `snail.runtime.…` (#566): `snail.runtime.link`,
`snail.runtime.resource` and `snail.runtime.gpu` on every host,
`snail.runtime.native.socket`,
`snail.runtime.native.process` and `snail.runtime.native.web` on Node,
and `snail.runtime.browser.events`, `.storage`, `.dom` and
`.fetch` on the page. A `(snail runtime …)` library declares one of these
interfaces as externs, and nothing else, so it has no items and emits no
code: the program's module imports from the host itself. Core's own are
declared in `(snail core io)`: `snail.core.streams`, the host's files and
standard streams, which every host provides, and the Rust support module,
built from `crates/snail-scheme-support`, `snail.core.support`, which a
build fuses into the program's module.

## Compiler inputs

Each compiler invocation takes library directories, the current
generated-library provider and its target. The provider receives each
producer with the libraries loading when it was reached, and answers the
bytes of the syntax the producer wrote.

The builder's provider, `generated-syntax` in
`(snail shell compiler inputs)`, keys a producer by a hash of its text,
`producer-text`: the library directories its imports resolve in, then its
program, since two builds with different directories may resolve the same
recipe's imports to different libraries. It reads `KEY.syntax` from the
compile's scratch when a producer has already written it there. Otherwise it
prints the producer as `KEY.scm` and requests it. The producer names its
recipe after its imports, `(recipe "src/sample/blob.sld")`, and a path its
own forms write, as a `link-file` in the recipe's expression, resolves
against that file rather than the printed copy (`written-in` in
`expand.sld`), so a recipe links files beside itself wherever its producer
is printed. The recipe's path is part of the producer's text, and so of its
key, since the files it links depend on it. The producer computes the
recipe's expression in a task, as `(write-generated-library producer-fs
producer-arguments (lambda () EXPR))`, so the expression may read what the recipe links with
`read-resource`, run processes and build other scripts
([embedding](workspaces.md#embedding-a-build)).

Generated syntax is obtained before expanding its library. A build runs each
producer its compiles reach once, and the output serves every later compile
in that scratch. No build keeps a producer's output for the next: what a
recipe fetches, it keeps itself, pinned by a digest
([what a build keeps](macros.md#what-a-build-keeps)).

A producer is compiled as a program of its own while the library it generates
is still loading, so the expander's stack of loading libraries crosses into
that compile. `generated-syntax` prints it as the producer's first form,
innermost first, and `expand-program` starts a program that begins with it
with those libraries loading:

```scheme
(generating "sample.knot")
(import (snail core base) (snail shell syntax) (sample knot-helper) ...)
```

A producer that imports, along any chain, the library it generates is then an
import cycle, `library import cycle through sample.knot`, rather than producers
nesting without end; `tests/programs/error-generated-cycle.scm` is that case.
The producer's key leaves the `generating` line out, since what it writes does
not depend on the chain that reached it. The Chez driver also
refuses a producer requested while it is being built, a backstop should the
stack ever miss a cycle.

### Missing inputs and retry

The compiler cannot start a producer. A pass that needs a producer's output
it was not given stops the compile (`stop` in
`(snail shell compiler read)`) with `(Requested request)`, where the
`Compiler-Request` is `(Generate-Input key)`. The operation answers
`Never`, so nothing after it runs and its yields save no frames. No
signature on the way from the request to an entry point says so, and each
entry point takes it with `compiling`, which turns the compile into a
`Result`, here `(Err (Requested request))`, as it does a source error into
`(Err (Failed diagnostics))`. The builder can then satisfy the request and
retry.

The project builder, `(snail shell project build)`, calls the compiler in its
own process and takes each compile's `Result` (`producing`): a
failure stops the build with its diagnostics, and a request runs the printed
producer, which writes its output into the scratch, and compiles again. No
request file is written or parsed, and nothing traps.

The command-line driver, `compile-arguments` of `(snail shell compiler)`, which stage 0 runs
to bootstrap the command line, runs no producer: a program that reaches a
generated library fails there, and is built by `snail-scheme build`.

### Linked files

A linked file's bytes are an input of the compile, as their digest: the
module imports its handle under that name, adding `:SIZE:26214400` for files larger
than 25 MiB. The size and part width tell the host exactly which bytes to read.
Older two-field imports encode the historical 25,000,000-byte width implicitly.
The shared layout lives in `(snail shell compiler digest)`. Each build binds the current linked
files during expansion. A missing file fails with the library and path;
changed bytes bind a new digest. The store remembers each digest a build
read, with the file's size and modification time, in
`build/.snail-store/digests`, and a compile trusts one while its file keeps
both, as make trusts a time, so a large file is hashed once rather than
every build. Every build compiles all libraries and
places each object or its numbered parts in the [workspace's store](scripts.md#output-one-linked-module),
named again at the same paths under
`store/` beside the program's module, checking that the bytes it places
have the digest the compile read; a file edited during the build fails it,
and the next build compiles against the new bytes. The bytes
under such a name never change, so a server can let a browser cache them
for good.

## Supporting modules

| Path | Responsibility |
| --- | --- |
| `src/snail/shell/compiler.sld` | The passes in order, and the typed source invocation shared by both hosts, `compile-arguments`: a compile that fails, or that needs an input after publishing its request, exits with status 1. The command line's `compile` action and Chez's `compile` mode call it; the command line's `wat` uses the same compiler. |
| `host/chez/load.scm` | Chez's unwind boundary, which turns a failure into the same status. |
| `crates/snail-scheme-support/src/bin/snail-link.rs` | Stage 0's linker, the assembler and `wasm-fuse` as a native program, which links the command line for the bootstrap. See [the bootstrap](bootstrap.md#running-and-linking). |
| `host/chez/snail/stage0/build.sld` | The bootstrap of the command line, and nothing else. Each compile has private scratch; rebuilding the command line holds `build/lock`. |
| `host/chez/snail/stage0/process.sls` | Synchronous tool capture through private output files and a constant shell script with positional arguments. The parent reaps before reading or deleting files; stdin is EOF. The host boundary uses Chez process and file primitives. |
| `crates/snail-scheme-support/` | Rust scalar services: math, Unicode, float text, directory and path operations, arguments and the environment, the monotonic clock, panics. Managed references remain engine-traced. Its `assembler` feature builds the toolchain's runtime, which tools written in `snail-scheme` link (`build-toolchain-tool`), with in-process assembly and static linking for `(snail shell assembler)`, shared by the native executable. |
| `host/browser/streams.mjs`, `host/native/streams.mjs` | `(snail core io)`'s streams: the boundary both hosts share, and Node's files and standard streams, read and written as a task waits. |
| `host/native/run-snail.mjs` | Node/WASI program execution, the compiled compiler's included, on Node's main thread, plus module loading; it drives the program's task scheduler through `host/browser/tasks.mjs`, as the page does. A trap is status 2 and a WASI exit its own, as on wasmtime. |
| `src/`, `host/chez/` | Typed language libraries and the explicit Chez adapters. `host/chez/load.scm` permits only the compiler's source closure and stage-zero tools. |

Builds and publication belong to the [builder](workspaces.md),
the language server to the
[development toolchain](toolchain.md), and
task scheduling and resources to the [runtime](../runtimes/index.md).

## Following and checking a change

`make test` runs the compiler's unit tests from source on Chez and exercises
emitted Wasm. `make bootstrap` rebuilds from Chez alone and compares the
compiled compiler's successive Wasm stages. Keep both hosts working: differences in
integer overflow, table iteration or evaluation order must not change behavior.
Backend changes need execution tests, not only successful compilation.
`make check` checks formatting; `mdbook build` builds the book.
The [getting-started guide](https://github.com/tsnl/snail-scheme/blob/main/doc/getting-started.md)
lists pinned tools and the Rust/browser checks.
