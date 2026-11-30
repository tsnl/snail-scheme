# Values

Every value may be shared. Records and enums are heap objects with identity;
primitive numbers and booleans remain unboxed. Passing a record, binding it
to another name, storing it in a field or capturing it in a closure refers to
the same object, and the Wasm engine's collector reclaims it once nothing
reaches it. There are no linear types, reference counts, destructors or
borrows, and the compiler inserts no ownership operations.

## Programs with immutable data

A program uses immutable data by default. It can make that contract explicit
with `(immutable-data)` after its imports. Ordinary records and arrays
support value updates. The compiler
rejects a field assignment, `array-set!` or `array-copy!`, including
a renamed primitive passed as a function value. It checks the script's
own definitions and the concrete imported functions and methods that can
run from its entry points. An unused sibling function in an imported
library may still use mutation during migration.

The runtime privately owns its port buffers, scheduler queues and channel
state. An application holds their opaque handles. Queuing an array sends
its current value. A producer applying `array-set` obtains a new version
while the consumer can still read the version it received.
The [channel program](../../../tests/programs/channel-stream.scm) checks
this property. The backend may reuse an allocation after proving that an
earlier version cannot be observed. The [release benchmarks](../../../benches/immutability/README.md)
measure the cost for both private and retained values.

A host can also retain an immutable checkpoint and subscribe to later
versions. The producer publishes each replacement to a sender. The
host's stream yields those same managed values in order, and earlier
checkpoints still read as before. The [host fixture](../../../tests/host-boundary/snapshots.scm)
exercises this interface alongside the existing live-checkpoint fixture.

## Mutable records

During migration an entry script can declare `(legacy-mutation)` after its
imports to retain the existing mutation semantics throughout that program.
A field declaration is `(name Type)`;
there is no per-field mutability annotation and no separate `Ref` cell type. Local
bindings themselves are not reassigned. Aliases of a record observe writes to
that record, including writes through another enclosing record.

```scheme
(record Counter
  ((value I64)))

(define (increment! (counter Counter)) (→ Unit)
  (set! (● counter value) (+ (● counter value) 1)))
```

Whoever holds a record may select and update its fields: nothing in a
signature says which a function does, so one that writes is named with a
trailing `!`, and one that only reads is not
([capabilities](capabilities.md#what-a-signature-does-not-say)).
`snail-scheme format --check` reports a function that assigns a field of
one of its parameters, or stores into an array one holds, under a name
without one ([the formatter](toolchain.md#the-formatter)). To exchange a field's value, read it,
then `set!` the new one.

`Name-field-set` is a pure replacement operation: it returns another record
with that field replaced, sharing the values of the others. Use `set!` on a
`●` path for mutation. There are no generated mutable setters.

## Sharing

Sharing a value preserves its identity. There is no general `Clone` class or
implicit deep copy. Construct a new record or copy an array when independent
mutable state is needed.

A function that constructs a value makes a fresh one at each call. A
[top-level value](types.md#top-level-values) is constructed once and shared
by every reader.

## Closures

`(Fn A → B)` is the built-in callable type former. A closure may capture
any value, and may be called any number of times. A named top-level function
has no capture environment. The backend represents any closure without
captures as an immutable global. There is no separate code pointer type,
callable class, `FnMut`, `dyn`, or `impl` form.

A `with-prompt`'s `resume` is an `Fn` too, but the frames it holds run at
most once: calling it a second time panics with `resume called twice`. A
handler that never calls it leaves the suspended frames to the collector,
and nothing in them runs ([suspension](suspension.md#resuming-once)).

## Resources

A value that stands for something outside the managed heap, such as a socket,
a child process or a file read in flight, carries a host handle. Its library
offers an explicit operation that releases the handle, such as
`close-connection`; nothing releases it when the value becomes unreachable,
since there are no finalizers.

A fatal panic, a terminal Wasm trap or divergence ends the computation.
Hosts close the failed run or instance; they do not continue an interrupted
source activation.

## Representation

A case with fields is a WasmGC object. A field contains one scalar or one
managed reference; nested records are never flattened into their owners. A
type's cases decide its layout: a type whose cases all lack fields is its
case's tag, a number; a type of one case, as a record is, is that case's
struct; any other stores a case's tag before its fields. Arrays are WasmGC
arrays with fixed runtime lengths, of any element type. A closure is a
struct of its code followed by its captures. No object carries a header
beyond these fields, and the engine traces all of them.
