# `snail-scheme`

**`snail-scheme` is a statically-typed Scheme successor.** It has S-expressions,
hygienic macros, explicit types and capabilities passed as values. Ordinary
records and fixed-length arrays are immutable by default. Updating a shared
value preserves the version held by its other readers. The engine collects
heap objects and keeps primitive values unboxed.

A function type uses `Fn` and the Unicode `→` separator. Its effect row
includes operations reached through callbacks. A handler can supply those
operations and, for control operations, resume the computation. A top-level
value is initialized on its first read and every reader shares the result.

This is one language, with no R7RS compatibility layer, `call/cc` or
`dynamic-wind`. The compiler emits WasmGC and compiles itself; a small Chez
adapter runs its source for the first [bootstrap](bootstrap.md).

These chapters describe the language:

- [Terms](terms.md): programs, libraries, language forms and toolchain names.
- [Types](types.md): scalars, data, typeclasses, foreign functions, linked
  files and dynamic values.
- [Capabilities](capabilities.md): capabilities as values, how `main`
  asks its target for them and how effect rows describe calls.
- [Suspension](suspension.md): declared effects, ordinary handlers and abortive one-shot resumptions.
- [Values](values.md): immutable updates, sharing, closures and runtime resources.
- [Macros and generated libraries](macros.md): hygienic expansion and explicit
  build-time producers.
- [Notable omissions](omissions.md): what was left out, and why.
- [References](references.md): influences and further reading.

[Building programs](applications.md) covers applications, workspaces,
builds, the toolchain and the compiler; the [library reference](../libraries/index.md)
lists every library; and [proposed typed state](state.md) is an API for
review, not implemented functionality.
