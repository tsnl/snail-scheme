# Terms

## Programs and libraries

A program is a script, a `.scm` file of `import` forms followed by
declarations and definitions.
Its root `main` starts runtime work. A top-level value's initializer runs
when the value is first read, so importing a library runs nothing. A library
uses `define-library` with `import`,
`export` and `begin` sections, stored at a path that matches its name:
`(sample geometry)` lives in `sample/geometry.sld` under a search directory.
Import sets may use `only`, `except`, `prefix` and `rename`.

```scheme
(import
 (snail core base)
 (snail core io))


(define (fibonacci (n I64)) (→ I64)
  (if (< n 2) n (+ (fibonacci (- n 1)) (fibonacci (- n 2)))))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  (write-line out (show (fibonacci 30))))
```

A script's imports resolve in the `src/` trees of its workspace and its bases.

A library file may instead hold a `generate-library` recipe: a program whose
value is the library's `define-library` form, as a `Syntax` from
`(snail shell syntax)`. The compiler builds and runs it first:

```scheme
(generate-library (sample table)
  (import
   (snail core base)
   (snail shell syntax))
  (library-syntax (list "sample" "table")
                  (list "squares")
                  (list (list "snail" "core" "base"))
                  (list (form "define" (list (Symbol-Syntax "squares")
                                             (form "list" (map (lambda (i) (Integer-Syntax (* i i))) (iota 6))))))))
```

The program writes the syntax as bytes that the compiler decodes, so no text
is printed or parsed in between, and a `Bytes-Syntax` reaches the compiler
as the bytes it holds. Construct syntax explicitly with `(snail shell syntax)`.
Every generated form is located at the recipe.

A recipe names the files it reads relative to itself, with the forms any
library uses: `(link-file "data/table.txt")` declares a packaged resource,
and `read-resource` reads its bytes when the producer runs. A producer can emit
those bytes as a byte literal in its generated library.
`tests/programs/src/sample/blob.sld` demonstrates this flow.

## Names

Names are kebab-case. A type, record, enum case or class is
Upper-Kebab-Case, each word capitalized: `Standard-Output`, `Not-Found`,
`Camera-3D`. Everything else, values, functions, fields, macros and
libraries, is lower-kebab-case: `write-line`, `scene-time`,
`(snail shell graphics raster)`. A record's derived names join the two:
`Camera-3D-scene-time-set`. Nothing checks the convention; only the
highlighter (`(snail shell highlight)`) reads a capital letter, as a type's.
WGSL keeps its own spelling: a struct derived with `Pod` drops
its record's hyphens, `Splat-Camera` as `SplatCamera`, and a field's
hyphens become underscores.

## Forms

| Form | Meaning |
| --- | --- |
| `(define name (→ Type) value)` | Value definition. At top level it states its type, and the initializer runs at most once, on the first read ([top-level values](types.md#top-level-values)). In a body the type is optional. |
| `(define (name (param type) ...) (→ Result) [header ...] body ...)` | Typed function definition, shorthand for `(define name (lambda ((param type) ...) (→ Result) [header ...] body ...))`. Optional generic and constraint clauses precede the body. |
| `(lambda (param ...) body ...)`, `(lambda ((param type) ...) (→ Result) [header ...] body ...)` | Function with a fixed number of parameters. It takes a definition's whole header, or annotates nothing and has its type inferred. |
| `(if test then [else])` | `test` is `Bool`; without `else` the result is `Unit`. |
| `(begin form ...)` | A body: definitions and expressions in order. Every expression but the last may answer anything except a `Result`, which a body may not drop: it is matched, bound in `result-let*`, or passed to `ignore`. |
| `(result-let* ((name value) ...) body ...)` | Binds each `Result` value's `Ok` in turn, and answers the first `Err`; the body answers a `Result` of its own. A binding named `_` keeps nothing. |
| `(let ((name value) ...) body ...)`, `(let loop ((name value) ...) body ...)` | Local bindings and loops. |
| `(match value (pattern body ...) ...)` | Pattern matching, checked for exhaustiveness and unreachable clauses. |
| `(declare (name (param type) ...) (→ Result) [header ...])` | Bodyless method declaration in a typeclass, with the same header as a function definition. |
| `(ann expression type)` | Static type annotation. |
| `(enum (Name param ...) (Case [((field type) ...)]) ...)` | A type and its cases, each a constructor with named, mutable fields. |
| `(new Case (field expression) ...)` | Construct a case by its fields' labels; every field exactly once, evaluated in written order. |
| `(type (Name param ...) type)` | Transparent alias. |
| `(typeclass (Class param ...) (declare (method ...) ...) ...)` | Class of types with methods. |
| `(instance (Class type ...) [(⊨ constraint ...)] (define ...) ...)` | Instance. |
| `(make-prompt)`, `(with-prompt prompt body handler)`, `(suspend prompt value)` | Functions, not forms: a prompt, the call that catches its suspensions, and a suspension ([suspension](suspension.md)). |
| `(extern name "module" "symbol" type)` | Wasm import, its type asserted. |
| `(primitive name type ["instruction"])` | An operation the backend implements, bound to the global `prim:name`: the one WebAssembly instruction it names, or code the backend writes out. Accepted only in `(snail core primitive)`. |
| `(expose name "symbol")` | Exports a monomorphic top-level function to the host; its arguments and result must be unrestricted. |
| `(define-syntax name (syntax-rules (literal ...) (pattern template) ...))` | Hygienic macro. |

`(snail core base)` adds `record`, `let*`, `letrec`, `cond`, `case`, `when`,
`unless`, `and`, `or`, `do`, `list`, `string` and a variadic `string-append`
as macros. `(record (Name param ...) ((field type) ...))` is an enum of one
case named after it, whose fields are selected by label
([data](types.md#data)).

### Bodies and scope

Library and program top levels see all of their definitions, so top-level
functions may be mutually recursive. A local body is sequential: a definition
is visible to the forms after it, and a local function is also visible to
itself. Write mutually recursive helpers at the top level.

Functions have fixed arity. Where Scheme uses variadic procedures, `snail-scheme`
uses macros (`list`, `string-append`) or lists.

## Proposed surface design

**Design for review, not implemented.** Everyday programs should be
comfortable to read and write without expertise in Lisp conventions.
Uniform S-expressions are useful for structured syntax and macros, but
they do not require every source operation to use the same punctuation.
Familiar projection syntax such as `a.b.c` should be considered on its
own merits, alongside bindings, calls, signatures and callback bodies.

The implemented [function type](types.md#functions) is `Fn`, with `→`
separating the result. Named functions use typed parameter pairs and
inline result, generic and constraint clauses. Definitions continue to use
`define`.

Direct field selection is `(● receiver label ...)`: each nominal record type
supplies its stored fields, and paths follow heap references.
`(set! (● receiver label ...) value)` writes the path's final field; `set!`
is a form, so it takes a field path where it is written and is not a
value to pass.
Every field is mutable. Computed getters are ordinary functions.

Direct-style [suspension](suspension.md) remains available: the compiler
turns the remaining computation into a one-shot callable. No type marks a
call that may suspend, and `!` retains its mutation convention. Dot
notation need not expose a runtime offset.

Evaluate candidates by rewriting complete examples: the tour's counter,
a nested update in an application, a higher-order collection operation,
and a `with-prompt`. Show the existing and proposed code side by side.
A useful syntax makes the receiver, arguments, binding scope and mutation
visible, works with multiline formatting, and gives useful diagnostics
for incomplete edits. Reducing the number of parentheses alone is not
enough to establish those properties.

Additional surface syntax must produce located, hygienic structure that
the existing expansion and checking pipeline understands. A projection
can remain unresolved until its receiver's type and writable-field
evidence are known. Parsing it must preserve evaluation order and evaluate
the receiver once. Before adopting dots, specify their interaction with
existing identifiers, numeric literals, quoted data and Scheme dotted
lists. Before adopting infix or brace syntax, specify precedence, scope
and macro matching. These are options for review, not selected changes.
The design should preserve one typed language and one compiler pipeline,
with editor, formatter, bootstrap and macro support developed together.

### Sweet-expression reader

**Candidate for review, not implemented.** Evaluate
[SRFI 110 sweet-expressions](https://srfi.schemers.org/srfi-110/srfi-110.html)
as the preferred source notation, selected by a language-reader directive
at the start of every file. A traditional S-expression reader is also
selectable. It combines indentation, call notation and
[SRFI 105 curly infix](https://srfi.schemers.org/srfi-105/srfi-105.html).
It accepts conventionally formatted S-expressions, but is not a
meaning-preserving superset of every traditional source file:

| Input at the start of a line | Traditional reader | Sweet reader |
| --- | --- | --- |
| `f(x)` | Two datums: `f` and `(x)` | One datum: `(f x)` |
| `(f) (g)` | Two datums | One datum: `((f) (g))` |

These distinctions are documented in the SRFI's compatibility section.
The directive selects parsing; parentheses can still be used within sweet
code. Backslash grouping/splitting is available, but explicit lists can
keep it out of routine examples. Curly infix does not supply conventional
operator precedence: write `{a + {b * c}}` to state the grouping.

With the existing definition form, the same callable could be written as:

```text
#lang snail/sweet
define square(n(I64)) (→ I64)
  {n * n}
```

Its expansion is the parenthesized definition in
[function signatures](types.md#functions). Sweet syntax
only changes how forms are written. Dot projection and typed locators also require their own rules;
adopting this reader does not itself specify field access.

New-file templates should choose sweet syntax, while every source file
declares its language reader. The header spellings `#lang snail/sweet` and
`#lang snail/sexp` are candidates, not implemented syntax. Parse that header
before invoking either reader. The traditional choice preserves exact
S-expression interpretation for generated code and imported libraries.
Both readers produce the same located syntax and share expansion,
checking and lowering. Selection is local to the file and does not
propagate into imports. A stream without a source-file header must have
its reader supplied explicitly by its caller. Supporting arbitrary
user-provided readers is separate from providing these two built-in choices.

During migration, compare both readers' output across the source tree and
add explicit headers or reformat files whose meaning changes. Do not guess
the reader from whether the first expression uses parentheses. Accepting
parenthesized expressions inside sweet source does not replace a true
traditional mode: generated `(f) (g)` must still be two forms when that
reader is selected. The source-file header selects one reader for that
file; support for SRFI parsing directives in data readers is a separate
conformance obligation, not an implicit replacement for the header.

Implement the source reader against the same located syntax consumed by
expansion. Preserve source locations and macro hygiene, and keep generated
binary syntax independent of textual notation. Reader equivalence tests
should compare structures while accounting for their different locations,
then execute equivalent programs. Include blank lines, indentation,
comments, quote forms and advanced markers. The formatter and editor must
agree with the compiler on mode and indentation; changing source syntax
must not silently change a program's data-reading protocol.

Chez reads the compiler's source directly during stage 0. Adding sweet
syntax to `snail-scheme`'s reader alone does not let Chez load a converted compiler.
Bootstrap-loaded sources need an explicit, tested header/reader adapter
or preprocessing solution with source mapping before source migration.
Claim SRFI 110 conformance only when its required reader behavior and APIs
are covered; an initial source-reader implementation must state its scope.

### Dot projection as a reader extension

**Candidate syntax, not implemented.** Reuse the neoteric reader's
postfix-to-form approach for field selection. SRFI 105 specifies postfix
calls and a bracket hook, `a[b]` becoming `($bracket-apply$ a b)`. It does
not give `a.b` field-access semantics; its `{a . b}` example produces an
improper form headed by `$nfx$`. Dot projection therefore needs a distinct
`snail-scheme` extension, rather than treating a standalone dot as an ordinary
infix operator. [SRFI 105](https://srfi.schemers.org/srfi-105/srfi-105.html)

The proposed structural translation is schematically:

```text
a.b.c  =>  (project a b c)
```

`project` stands for a located projection form whose actual name is still
open. `a` is an evaluated expression; `b` and `c` are field labels, not
variable reads. The traditional reader must admit an explicit form with
the same semantics so generated code can express it without dot syntax.
The reader-created form must have a defined hygienic binding; a local
variable must not accidentally change what punctuation means.

The translation should preserve the existing nominal projection semantics:
read `(● object field ...)`, or use that projection in `set!`.
Each step follows one object reference. Field lookup is resolved during
checking, and every stored field is mutable. Computed getters are ordinary
functions and do not become writable by punctuation.

Projection should compose left to right with calls, so `make().b.c` has
one receiver evaluation. Its lexical rules must distinguish decimal
literals, the standalone dotted-list marker, ellipses and escaped names
that contain dots. Under the traditional reader a dotted identifier keeps
its existing meaning. Compatibility tests must cover these boundaries;
the extension must not split arbitrary identifier strings after parsing.

## Toolchain terms

These names distinguish source organization, compilation and execution.
Workspaces, script builds and `snail-scheme lsp` are implemented.
The [application process and persistence workflow](applications.md#proposed-application-processes)
remains proposed.

| Term | Meaning |
| --- | --- |
| Workspace | A folder that holds `src/`. Its `snail-scheme-workspace.datum` can name one local base. |
| Layer | One workspace folder in a build's base chain. It contributes its `src/` to the shared library tree. |
| Script | A source file in a workspace, built for a platform named on the command line. Its build produces one output directory, which may contain multiple files. |
| Build attempt | One invocation of a script's build, with diagnostics and a success/failure result. |
| Application process | An OS process running a program. A browser frontend is a client of a server process. |
| Runtime | The scheduler and host services executing a program's tasks. It is distinct from compilation and the OS process. |
| Host | The platform environment, such as Node or a browser, providing APIs to the runtime. |
| Worker | A separate execution agent used for CPU work, such as a Node worker thread; it is not a browser Service Worker or a `snail-scheme` task. |
| Working state | In-memory values used by the running application, including changes not yet saved. |
| Persisted data | The application's chosen representation committed to storage independently of the running code. It need not encode every transient resource or cache. |

**Incremental compilation** reuses compiler work. **Restart** starts a fresh
application process; the application can reconstruct working state from
persisted data. **Hot reload** (also called live reload) would replace
running code while preserving application data under a stated contract; it is
not implemented. The proposal uses durable typed tables and disposable cached
views, recomputed on demand after ordinary startup.
Recompiling does not by itself preserve application state, and
moving execution into a worker does not supply a preservation contract.
