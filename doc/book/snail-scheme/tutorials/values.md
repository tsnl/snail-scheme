# Values and mutation

Binding a record to another name shares its value. A field replacement
returns a new value and preserves the original.

```scheme
(record Point
  ((x I64)
   (y I64)))

(let* ((start (Point 3 4)) (end (Point-x-set start 9)))
  (list (● start x) (● end x)))
;; (3 9)
```

The migration fixture below declares `(legacy-mutation)`. It demonstrates
the earlier behavior of shared records and cyclic values.

```scheme
{{#include ../../../../tests/programs/enum-mutation.scm}}
```

```text
{{#include ../../../../tests/programs/enum-mutation.out}}
```

The first three lines show two names observing one object. The last two
show a cyclic object's internal alias and a separate call to its factory.
Each call constructs a fresh graph; the second graph keeps its original value.
Bind a factory result once and pass it to callers that should share state.

Any value can be shared this way, with no borrow syntax or explicit cloning;
the collector reclaims it once nothing reaches it. See [values](../values.md)
for sharing, closures and resources.
