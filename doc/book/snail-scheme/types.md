# Types

## Types

Scalars are `U8`, `I32`, `I64`, `F32`, `F64`, `Bool`, `Char` and `Unit`.
There is no type of every value and no dynamic type test: code that holds
values of several types holds an enum of them, and code that works for any
type is generic over it.
`String` is the UTF-8 encoding of a sequence of Unicode scalars, always
well formed, and nothing writes one. Its length and offsets count bytes:
`string-length`, `substring`, `string-index` and `string-search` use them,
and `substring` traps unless both its offsets begin scalars. A program
that reads a text's scalars converts it explicitly, with
`string->utf32-array`, an `(Array Char)`, or `string->list`;
`utf32-array->string` and `list->string` go back. Bytes become text only
through `utf8->string`, which checks them. `(Array T)` has a fixed runtime
length. Element updates produce a new array value. Programs with
`(legacy-mutation)` can also overwrite a shared array.
Primitives occupy unboxed slots; records, enum cases and nested arrays occupy
reference slots. `Bytes` is an alias for `(Array U8)`, stored packed.

`(array item ...)` constructs an array of its items, as `(list item ...)`
does a list, and `(array)` an empty one; `make-array`, `array-generate` and
`list->array` construct fixed-length arrays. `array-ref` reads an element
and `array-set` returns a version with one element replaced. Indices and copy
ranges are checked at their full integer width before conversion to Wasm indices.
There are no push, pop, resize or capacity operations.

`array-copy`, `subarray` and `array-append` copy their elements shallowly.
`array-replace-range` returns a version with a range replaced. In legacy
programs `array-set!` overwrites one element and `array-copy!` overwrites
a range, with support for overlap. String and array conversions copy their
character storage. Use lists to accumulate values of an
unknown count, then convert once when indexed access is needed.

A byte array literal, `#u8(137 80 78 71)`, embeds exactly those bytes. Use
[linked files](#linked-files) for external assets. A library producer may read a
linked resource and emit a byte literal when embedding is appropriate; the
reader performs no file inclusion.

A closure has type `(Fn Param ... → Result)`. This is a built-in type
former, with the same spelling in arguments, fields, collections and
results; there is no `dyn`, `impl`, `FnMut` or callable-class hierarchy,
and no annotation for what calling it does: that is in what the function
was made with ([capabilities](capabilities.md#what-a-signature-does-not-say)).
A typed function header carries its type where it is defined. Every parameter has a
mandatory `(name Type)` annotation, and the header must state its result
with `(→ Result)`. Optional generic-variable and constraint clauses follow
the parameter list at the start of the definition, before its body:

```scheme
(define (map-with (function (Fn A → B)) (values (List A)))
  (→ (List B))
  (∀ (A B))
  (map function values))
(define (sum (zero T) (values (List T)))
  (→ T)
  (∀ (T))
  (⊨ (Num T))
  (fold-left + zero values))
```

A lambda takes the same header, and `(define (name parameter ...) clause
... body ...)` is shorthand for defining one:

```scheme
{{#include ../../../tests/programs/typed-lambdas.scm:lambdas}}
```

A lambda either writes the whole header, every parameter as `(name Type)`
and `(→ Result)`, or annotates nothing and has its type inferred from its
use.

A value definition states its type in the same header position, as
`(define zero (→ I64) 0)`.
Class methods use `declare` with the same typed function header and no
body, for example `(declare (describe (value T)) (→ String))`. A colon
signature is not a language form. Type-level callable signatures use the Unicode `→`;
universal quantification and requirements use `∀` and `⊨`. These are the only
spellings: `->`, `All` and `requires` are not aliases.

Integer literals check against any integer or float type and are
range-checked; float literals check against `F32` or `F64`. A literal whose
type nothing determines defaults to `I64` or `F64`. Numeric values never
change numeric type implicitly: use `i64->i32`, `i32->f64` and the other
conversions. Integer arithmetic wraps.

Every top-level definition states its type, a function by its header and a
value by `(→ Type)`, so each is checked alone against it and no use decides
it, in its library or an importer's. Inside a body, a local binding or a
lambda that annotates nothing has its type inferred, and stays monomorphic:
only a top-level function, which states its quantifiers, is generic.

### Tables

A table of numbers is an array defined at the top level: its initializer
runs once, on the first read, and every read shares the array
([top-level values](#top-level-values)). `array` is a macro of
`(snail core base)`, and each item takes the element type the definition
states (`tests/programs/array-literals.scm`):

```scheme
{{#include ../../../tests/programs/array-literals.scm:literals}}
```

Nothing makes such a table constant. It is an array like any other, which
whoever holds it may write, and a function that only reads it says so by
its name. A table of floats is written as floats; one large enough to
matter is a [linked file](#linked-files).

## Top-level values

A top-level `(define name value)` is a cached thunk. Its initializer runs at
most once in a program, the first time something reads `name`, and every
read shares the result: a record or an array defined this way is one object,
and writes to it are seen by every reader. Types, macros, classes, imports
and exports remain declarations, and a program starts by calling its root
`main`; importing or linking a library runs nothing.

```scheme
{{#include ../../../tests/programs/global-values.scm:values}}
```

- **No capability.** An initializer takes nothing, so it holds no
  capability and reaches nothing of the host's. It may read and write
  mutable objects it can name, so a value computed from one depends on
  when it is first read.
  A [suspended initializer](suspension.md) keeps its final cache write in
  the continuation. Reading the same value before initialization completes
  traps. An abandoned initializer stays unfinished.
- **Order.** Values are read in the order expressions reach them, whatever
  their order in the source, and one that nothing reads never runs. An
  initializer that reads its own value, directly or through another, panics
  with `initialization cycle`.
- **One type.** A value states its type, as
  `(define empty (→ (List I64)) (Nil))`, and is not generic, since it is
  one object. Write a generic one as a function of no arguments,
  `(define (empty) (→ (List A)) (∀ (A)) (Nil))`, which makes a fresh value
  at each call.
- **Functions.** A definition whose initializer is a lambda is a function,
  as `square` above is: it is code, with nothing to cache, and may be
  generic, recursive and exposed to the host. Any other initializer makes
  a value, even when the value is a function, as `alias` above is; calling
  it reads the value first.

To have a fresh object at each use, write a function that constructs one.
Application state that must survive a restart still belongs in an explicit
Save.

## Data

```scheme
(record (Vec3 T)
  ((x T)
   (y T)
   (z T)))

(enum Shape
  (Circle ((radius F64)))
  (Polygon ((points (List (Vec3 F64)))))
  (Empty))
```

The language has one data declaration, `enum`: a type and its cases, each
a constructor with named fields. Every case with fields is a heap object.
Its fields have declared types. A program’s data mode applies to the whole record.

**A record is an enum of one case named after it.** `record` is a macro of
`(snail core base)` that writes exactly that, so the declaration above is

```scheme
(enum (Vec3 T)
  (Vec3 ((x T) (y T) (z T))))
```

and the compiler knows enums alone. The name is then the type's and its
constructor's at once, and that is what makes a type a record: whoever can
name the type can build one and select its fields.

A constructor is a function, applied by position, `(Vec3 1.0 2.0 3.0)` and
`(Empty)`, or passed as the function it is. `new` builds any case by its
fields' labels instead, naming every field exactly once
(`tests/programs/record-constructors.scm`):

```scheme
(new Vec3 (z 3.0) (x 1.0) (y 2.0))
```

Fields may appear in any order. Initializers run once each, from left to right
as written; their names select the destination slots. Unknown, repeated and
missing fields are compile errors. Field types and the expected type
guide inference, including generic records and callback fields. There are no
defaults or spreads. A visible type alias does not grant access to a hidden
constructor. Patterns are positional: `(match point ((Point x y) ...))`.
Function arguments remain positional; `new` does not add keyword arguments
to `Fn` or change its calling convention.

Read a record's fields by path: `(● segment from x)`. Each step follows an
ordinary object reference. Field reads are pure. In a legacy program
`(set! (● segment from x) 3)` writes the resolved slot, evaluating the
receiver and incoming value once.
A record `Name` also has pure `Name-field-set` operations, which
produce shallow replacement records. There are no field getters or setter
functions, field typeclasses, computed property overloads,
or borrowed receiver types.

Only a record's fields are selected by label. The fields of any other
case, one of several or one named otherwise than its type, are bound where
`match` selects the case, so a library that exports a type without its
case keeps what its values hold to itself
([capabilities](capabilities.md#host)). For mutable payloads of an enum
of several cases, store a record in the case and access its fields after
matching.

A field read shares the value the field holds; see [values](values.md).

```scheme
{{#include ../../../tests/programs/field-paths.scm:paths}}
```

Patterns are `_`, variables, literals (numbers, characters, strings,
booleans) and constructor patterns, nested freely. `(List T)` is an ordinary
enum with cases `Nil` and `Cons`.

## Typeclasses

A typeclass declares methods over its parameters; instances may be generic
and may require other instances:

```scheme
(typeclass (Describe T)
  (declare (describe (value T)) (→ String)))

(instance (Describe (List T))
  (⊨ (Describe T))
  (define describe
    (lambda (items) (string-join (map describe items) ", "))))
```

The checker chooses each instance when it checks a use and records that
choice; monomorphization copies the chosen method for each type, so no
dictionary exists at run time. Instance heads must not overlap. Classes have
no superclasses: a signature lists every class it needs. Unbound names in an
instance head are its type variables.

Every class parameter is a type, and all of them together choose the
instance.

### Associated types

A type that depends on the instance is an **associated type**: a function
of types the class declares and each instance defines. A container says
what it holds (`tests/programs/associated-types.scm`):

```scheme
(typeclass (Container C)
  (type (Item-Of C))
  (declare (first-item (container C)) (→ (Option (Item-Of C))))
  (declare (with-item (container C) (item (Item-Of C))) (→ C)))

(instance (Container Numbers)
  (type (Item-Of Numbers) I64)
  (define (first-item (container Numbers)) (→ (Option I64)) ...)
  (define (with-item (container Numbers) (item I64)) (→ Numbers) ...))
```

The class declares `(type (Name parameter ...))`, whose first parameters
are the class's own, in order, and an instance defines it for its own
types, written again: `(type (Item-Of Numbers) I64)`. The name is a type's,
bound where the class is and exported like one. An instance defines each
of its class's associated types once.

`(Item-Of Numbers)` is `I64`: once its arguments choose an instance, an
associated type is the type that instance gives. Until then it is a type
of its own, equal only to itself. So a function over the class names it
and learns nothing more of it:

```scheme
(define (doubled (container C)) (→ C) (∀ (C)) (⊨ (Container C))
  (match (first-item container)
    ((Some item) (with-item container item))
    ((None) container)))
```

`item` is an `(Item-Of C)`, which is all `with-item` asks. A requirement
may be of one, `(⊨ (Container C) (Repr (Item-Of C)))`, and each copy of the
function is made with what it turned out to be.

An associated type may take parameters of its own after the class's, as a
type that says what a container becomes when its items are mapped to a
`B`:

```scheme
(typeclass (Mappable F)
  (type (Mapped F B))
  (declare (map-items (container F) (change (Fn I64 → B))) (→ (Mapped F B)) (∀ (B))))

(instance (Mappable Numbers)
  (type (Mapped Numbers B) (List B))
  ...)
```

The class's parameters alone choose the instance, so a call must fix
them: a method that mentions the class's parameter only through an
associated type is refused where it is called, since many instances may
give that type (`tests/programs/error-associated-undecided.scm`). An
associated type does not say which instance it came from.

An instance's requirements are solved where its head matches. A requirement
that leads back to its own goal, or a chain that keeps growing, is refused
as non-terminating; a requirement at a smaller type, as `(Describe T)` for
`(Describe (List T))`, is ordinary.

Arithmetic and comparison are the classes `Num`, `Eq`, `Ord`, `Integral`
and `Fractional`. Each takes one type, as in `(Num T)`. `Eq` is equality,
`=`, and `Ord` is order, `<` and its kin: a type may have the first
without the second. A record or an enum derives `Eq` with
`(deriving Eq)`, by which two values are equal when they are the same case
and their fields are equal (`tests/programs/deriving-eq.scm`):

```scheme
{{#include ../../../tests/programs/deriving-eq.scm:eq}}
```

`Repr` is the class of values with a notation: `(Repr T)` supplies
`(repr value) → String`, a number's digits and a string's text in quotes. `(snail core io)`'s `write` prints that
representation to a port. Records and enums can generate instances
with `(deriving Repr)`; see [ports](../libraries/core.md#ports).

## What a call may do

A function type includes its effect row. `(Fn → Unit ! IO Suspend)` describes
a call that may perform I/O or suspend. A function can obtain a particular
port from a parameter or a closure and its row still records a write.
A nominal handler can discharge its declared effect. See
[capabilities](capabilities.md) and [declared effects](suspension.md#declared-effects).

## Functions

A closure can capture an ordinary value or a runtime handle and can be called
multiple times. Its effect row applies on every invocation.

```scheme
(define (twice (function (Fn I64 → I64)) (value I64)) (→ I64)
  (function (function value)))
```

An opaque `(Resume A)` accepts an `A` through the primitive `resume`.
All aliases share a single invocation. [Resuming once](suspension.md#resuming-once)

## Foreign functions

`extern` declares a foreign function; the declaration is the boundary's
unsafe assumption.

A foreign call may take a final `String` or `Bytes` argument. The compiler
copies it into the runtime's staging buffer just before the call. A String
arrives as its count of bytes, its UTF-8 packed in staging.
Bytes arrive as an `i32` address: a little-endian `u32` length followed by
that many packed bytes. The host reads the current memory buffer and copies
any bytes it retains before returning or awaiting; later calls reuse staging.
Imports are leaves and must not call back into `snail-scheme` while reading staging.

An exposed function passes scalars directly and managed values as opaque engine
references. JavaScript can retain those references and pass them to synchronous
Wasm constructors/projectors, but cannot inspect their fields or substitute a
JavaScript object, string or typed array. Exposed `String` and `Bytes` are opaque
managed references; the staging convention above applies to calls into foreign imports.
Exposed signatures remain monomorphic; a parameter whose type the
target provides is a capability the build supplies, and the rest are the host's.
A generic function has no one entry, so it cannot be exposed.
The host must respect the declared `snail-scheme` types: Wasm representation checks do not
prove nominal identity or permit treating a `String` as its `Bytes`.

An exposed function's parameters and result cross as the references they
are, never null: an `Option` crosses as its enum, which the host holds
without opening. A host builds no
managed value for a typed host operation: its imports take and answer
scalars, and the library builds the result from them, in the waiting task's
own call ([the native boundary](../runtimes/networking.md#wasm-boundary)).
A task's capabilities are values its saved frames hold, so nothing about
them crosses the host. See
[waiting on the host](../runtimes/tasks.md#waiting-on-the-host).

## Linked files

`(snail shell resource)` ties a file to a library as one of its dependencies
instead of embedding it, as Python's `importlib.resources` addresses a
package's data, and the library reads it when it needs it:

```scheme
(import
 (snail core base)
 (snail shell resource))


(define (hero) (→ Resource) (link-file "art/hero.png"))


(define (hero-bytes (resources Host-Resources)) (→ Bytes)
  (read-resource resources (hero)))
```

- **Found beside the library.** The path is relative to the file the form is
  written in, or the `generate-library` recipe's directory for a
  producer's own forms, and may not leave its directory: `.`
  and `..` are resolved, and an absolute path, an empty name or a path that
  climbs out is an error. A file that is missing fails the build with the
  library and the path.
- **Shipped by content.** The build places the file as an object of the
  program's store, at `STORE/sha256/AB/DIGEST`, where DIGEST is the
  SHA-256 of its bytes in hex and AB its first two digits, in every build
  that produces one. A program's store
  is `store/` beside its module. The name is
  never a path or a library's: libraries that link the same bytes ship one
  object, an object is written once and never rewritten, and a file's name
  changes exactly when its bytes do. The module itself records what it
  links: `link-file` becomes a call to an import from `snail.runtime.link`
  named for the digest, which answers the file's handle. Editing a linked
  file therefore compiles again the library that links it, and its
  importers, whose modules name the new digest.
- **A handle, not the bytes.** `link-file` evaluates to a `Resource`, which
  names a file and nothing more. The type is exported without its
  constructor, so a program cannot make one from a string: holding a
  `Resource` is evidence that its file ships. `(read-resource resources r)`
  returns the file's `Bytes`, and `(read-resources resources (list a b))`
  the bytes of each, read
  together: every read starts before the task waits for any. Both take a
  `Resources`, which every target provides, on Node and in the browser. It
  is not `Fs`: a page has no filesystem, and a program with none still
  reads its own files.

**A file is read when the program asks for it.** A host reads nothing a
module links when it instantiates the module. `read-resource` waits for the
host as a task does (`through-host` in `(snail core task)`), so it runs
in a task. The first read of a file reads it, Node from
the payload's directory and the browser by fetching beside the
page's module, and later reads of it from the same module return the same
bytes. A file the program never reads is never fetched, so a library may link
far more than any one program uses. A file that cannot be read traps the task
that reads it. The bytes under a digest never change, so a host keeps what it
has read by digest: a module linked again reads a file it still links without
fetching it, and an edited file, under its new digest, is read anew. For the
same reason a server may let a browser cache the store for good, as the
development server does.

