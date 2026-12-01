# Core

`(snail core …)` imports nothing outside itself, and every program builds
on it. The compiler imports only `base`, `table` and `io`, so it compiles
itself, and Chez runs the same three as stage 0 of the
[bootstrap](../snail-scheme/bootstrap.md).

## `(snail core forms)`

The core forms and the builtin types: `define`, `lambda`, `if`, `begin`,
`let`, `define-syntax` and `syntax-rules`, `quote`, `new`, `enum`,
`type`, `typeclass`, `instance`, `match`, `ann`, `extern`,
`expose` and the field read `●`, with `I32`, `I64`, `F32`, `F64`, `U8`,
`Bool`, `Char`, `Unit`, `String`, `Array`, `Bytes`, `Fn` and their kin. The
compiler serves it, so it has no file; `(snail core base)` re-exports it,
and a program imports that instead ([terms](../snail-scheme/terms.md),
[types](../snail-scheme/types.md)).

## `(snail core primitive)`

The operations the backend implements directly, each declared with its type
by `(primitive name type)`, a form accepted only here: as `extern` declares
a foreign function, `primitive` declares one the compiler supplies. An
operation that is one WebAssembly instruction names it there,
`(primitive i64-add (Fn I64 I64 → I64) "i64.add")`, so the backend holds no
table of them. The
library has no module of its own, since nothing it declares has a body.
`(snail core base)` gives most of these their everyday names, so a program
seldom imports it.

Of all of them, only `array-set!`, `array-copy!` and the mutable cells'
writers change anything; some, such as integer division by zero, can trap.

### Mutable cells

`(Ref T)` is one mutable slot and `(Mut-Array T)` a fixed count of them.
Every operation on either but `mut-array-length`, as a length never
changes, performs `Mut`
([effects](../snail-scheme/effects.md#the-two-built-in-labels)).
`make-ref`, `ref-get` and `ref-set!` make, read and write a `Ref`;
`make-mut-array`, `mut-array-ref`, `mut-array-set!` and `mut-array-copy!`
do the same for a `Mut-Array`, whose indices are checked at full width as
an `Array`'s are, and `mut-array-copy!` copies correctly between
overlapping ranges. `array->mut-array` and `mut-array->array` copy, so a
later write to either does not show in the other. A `Mut-Array` is laid out
as the `Array` of its items is, and a `Ref` as a struct of one mutable
field. `(snail core base)` exports them all.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/core/primitive.sld)

## `(snail core base)`

The prelude. Its exports, by kind:

- **Forms**: the core forms, and derived syntax: `record`, an enum of one
  case named after it, `let*`, `cond`,
  `case`, `when`, `unless`, `and`, `or`, `not` and `set!`. A loop is a
  named `let`.
- **Data**: `Option`, `Result` with `result-let*`, `result-for-each` and
  `ignore` (a body may not drop a `Result`,
  [terms](../snail-scheme/terms.md)), `Pair`, `List`, and `Never` with
  `absurd`.
- **Comparison**: `=` is `Eq`'s and `<`, `<=`, `>` and `>=` are `Ord`'s, on
  numbers, characters, booleans and text alike; there is no `string=?` or
  `char<?` beside them.
- **Numbers**: the classes `Num`, `Eq`, `Ord`, `Integral` and `Fractional`, with
  their operations, and every conversion between `I32`, `I64`, `F32` and
  `F64`, including their bits.
- **Text**: characters, strings, `Repr` (`repr`,
  `derive-repr`), and `i64->string`, `string->i64` and `f64->string`. A
  String is UTF-8 and its offsets count bytes
  ([strings](../snail-scheme/types.md#types)): `string->utf8`, and
  `utf8->string`, which answers a `Utf8-Error` with the offset of the first
  ill-formed sequence rather than replacing it, as a fatal `TextDecoder`
  does; `string->utf32-array` and `utf32-array->string` for its scalars;
  and `string-index`, `string-index-right`, `string-search`,
  `string-prefix?` and `string-suffix?`, by byte.
- **Collections**: lists and their operations, arrays, written out with
  `(array item ...)`, and `Bytes`. `array-set` answers a new array; `array-set!` and `array-copy!`
  write the one they are given.
- **Control**: `panic`, and the one-shot continuation primitives `call/cc` and `resume`
  ([suspension](../snail-scheme/suspension.md)).

`(list-sort before? items)` is stable: items for which neither precedes the
other keep their input order. It is a merge sort, O(n log n) comparisons,
and the compiler and the build use it; stage 0 supplies a stable sort of
its own on Chez.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/core/base.sld)

## `(snail core task)`

Cooperative tasks on a scheduler, written in `snail-scheme`. A host makes
the scheduler, hands it to each turn and wake, and closes it; a program
starts tasks with `dispatch` (or `dispatch-in!` a scheduler) and waits with
`yield`, `sleep` and `await`. Those stop the task wherever it is, however
deep in its calls, and the scheduler keeps the rest of it to run later. No
function between the wait and the task's start says so in its type, and
none takes anything for it ([suspension](../snail-scheme/suspension.md)).
`through-host` is how every host operation waits: it starts the operation
under a `ticket` and suspends until the host wakes it. Tasks exchange values through
[runtime channels](../runtimes/tasks.md#channels-and-streams).

A task runs until it finishes: nothing cancels one, and tasks that want to
stop each other can close a shared channel. `tasks-turn!`, `tasks-wake!`
and `tasks-close!` are the host's side, which a program never calls.

[Task operations](../runtimes/tasks.md) and [driving the
scheduler](../runtimes/scheduling.md) describe the model in full.
[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/core/task.sld)

## `(snail core io)`

The capabilities a program starts with: `Host`, the standard streams
`Standard-Output`, `Standard-Error` and `Standard-Input`, `Fs`,
`Host-Clock`, `Arguments` and `Host-Environment`. A clock and an
environment are values of types with instances of the classes `Clock` and
`Process-Environment`, so a program gives a type of its own an instance to
fix the time or the variables. A port is a value of a type with a
`Write-Port` or `Read-Port` instance, so a program makes its own as it
makes any type. `Fs` holds nothing: having it is the permission to use the
host's file system. The host's own are made from a `Host` by
`standard-output`, `standard-error`, `standard-input`, `host-fs`,
`host-clock`, `host-arguments` and `host-environment`, and only a target
holds a `Host`: `unsafe-host` makes one from nothing, which a target does
and nothing else should ([capabilities](../snail-scheme/capabilities.md)).

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/core/io.sld)

### Ports

Ports read and write bytes. Two classes say how:

- `(write-all port bytes)` writes every byte or fails.
- `(read-some port maximum)` answers the next bytes, at most `maximum` and
  at least one, or `None` at the end.

Each answers a `Result` whose error is an `Io-Error`, and a body may not
drop one ([terms](../snail-scheme/terms.md)). Every reading and writing
function takes its port first, so a function reads and writes only the
ports it was given, and a program chooses another stream by passing
another port ([making one's own](../snail-scheme/capabilities.md#making-ones-own)).

Text is bytes that are UTF-8, and the text functions are generic over any
port of the class:

- `write-string`, `write-line`, `newline` and `write` write to
  a `Write-Port`.
- A `Buffered-Reader` over a `Read-Port` keeps what one read held past what
  was asked for, for the next. `(read-line! reader)` answers the next line
  without its LF: an empty line is `(Some "")`, the end after a partial line
  answers that line, and the end before any byte is `(None)`. Every other
  byte, CR among them, is kept, and a line that is not UTF-8 is an
  `Io-Error`. `(read-exactly! reader count)` answers the next `count` bytes,
  or fewer at the end.
- `(read-all port)` answers every byte to the end.

The host's ports, the standard streams and files, wait for the host as a
task does ([tasks](../runtimes/tasks.md)): each read or write starts on
the host and suspends its task until the host is done, so no read or
write holds up another task, as a read of standard input with nothing
typed would. Nothing is buffered: each write is one write of the host's,
done before it answers, so a prompt appears before the program waits.

```scheme
(read-line! (buffered-reader (byte-reader (string->utf8 "one\ntwo"))))
; (Ok (Some "one"))
```

`(call-with-input-file fs path body)` and `(call-with-output-file fs path body)` open a file, pass a `File-Input` or a `File-Output` to the callback, close the handle when the callback returns, and return its result. Use the port inside that callback.

In memory, a `Byte-Writer` keeps what is written, which `written-bytes`
and `written-text` answer, and a `Byte-Reader` reads the bytes it was made
with. A port a program makes is an instance of its own type, as one that
brackets what it writes through another:

```scheme
(record (Bracketed P)
  ((inner P)))

(instance (Write-Port (Bracketed P))
  (⊨ (Write-Port P))
  (define (write-all (port (Bracketed P)) (bytes Bytes)) (→ (Result Unit Io-Error))
    (result-let* ((_ (write-string (● port inner) "["))
                  (_ (write-all (● port inner) bytes)))
      (write-string (● port inner) "]"))))
```

`(write-string out text)` prints a text as it is, and `(write out value)`
prints a value's `Repr`, its notation: a number as its digits, a string
with its quotes and escapes, a character in `#\` notation, and a container
with its elements' notation. Neither adds a newline; `(newline out)` and
`(write-line out text)` do.

```scheme
(write-string out "hello")   ; prints hello
(write out 42)               ; prints 42
(write out (Some "hello"))   ; prints (Some "hello")
(write out (list "a" "b"))   ; prints ("a" "b")
```

There is one class of text for a value, `Repr`. What a program shows a
person is a text it makes: a string is already one, a number's is its
`repr`, and anything else is said by a function that says it, as
`file-error-message` does for a `File-Error`.

`(repr value)` answers the same representation as a `String`. Base gives
`Repr` instances for the numeric scalars, booleans, characters, strings,
`Unit`, lists, arrays, `Option`, `Result` and `Pair`: lists as
`(element ...)`, arrays as `#(element ...)`, and the others by their
constructors, such as `(Pair 1 "one")`. A record or
enum derives constructor notation:

```scheme
(enum Action
  (Rock)
  (Paper)
  (Scissors)
  (deriving Repr))

(write out (Rock)) ; prints (Rock)
```

A derived instance represents each field in declaration order; records
print named construction, `(new Name (field value) ...)`, and enum cases
stay positional. Generic parameters require `Repr`. An explicit
`(instance (Repr T) (define repr (lambda (value) ...)))` chooses other
notation.

### Files and directories

Every file operation takes an `Fs` first, `(read-text-file fs path limit)`,
which the Node target provides; the table below leaves it out. Each path
operation answers a `Result`, so a failure a program can act on is a value:
`(Err (Not-Found))` for a missing path, `(Err (Already-Exists))` for a name
already taken. A whole file is read and written the same way, and a read
takes a limit in bytes, `any-length` for a file however long. A program
that cannot go on without a file says so where it reads it:
`(expect-file (read-text-file fs path any-length) path)` ends the program,
naming the path and what went wrong.

| Operation | Result |
| --- | --- |
| `(make-directory path)` | One directory, whose parent must exist. |
| `(make-directories path)` | The directory and each missing parent; one already there is success. |
| `(rename-file from to)` | Renames a file or directory, replacing a file at `to` at once: a reader sees the old file or the new one, never neither. |
| `(remove-file path)`, `(remove-directory path)` | A file or symbolic link; an empty directory. |
| `(remove-tree path)` | What is at `path` and everything in it, never following a link. |
| `(list-directory path)` | The names in a directory, without `.` and `..`, in scalar order whatever the host's order. |
| `(file-status path)` | A `File-Status`: the `File-Kind` (`Regular-File`, `Directory`, `Symbolic-Link` or `Other-Kind`), the size in bytes and the modification time in nanoseconds since the Unix epoch, without following a link. |
| `(followed-status path)` | The `File-Status` of what a read of `path` finds, following each link, so never `Symbolic-Link`; a link to nothing is `Not-Found`. |
| `(make-symbolic-link target path)`, `(read-symbolic-link path)` | A link and its target, kept as given. |
| `(make-hard-link existing path)` | Another name for a file, which is not copied; it fails across file systems. |
| `(read-text-file path limit)` | The text of the regular file at `path`, if it holds at most `limit` bytes of UTF-8, as one version of the file: its length and modification time stayed the same while it was read. A link is not followed. Else `Not-Regular-File`, `Too-Long`, `Not-Text`, `Changed-While-Read`, or the path's own failure. |
| `(read-binary-file path limit)` | The bytes of the file at `path`, a link followed, if it holds at most `limit`, read as a task waits ([whole files](../runtimes/tasks.md#whole-files-a-task-waits-for)). Else `Not-Found`, `Permission-Denied`, `Too-Long` past the limit, or `Other-Error`, as for a negative limit. |
| `(write-text-file path text mode)` | The whole text, by a `Write-Mode`: `Create-New` refuses an existing leaf, even a dangling link; `Replace-Existing` refuses a missing file; `Create-Or-Replace` takes either. |
| `(write-binary-file path bytes)` | The whole bytes, the file made or replaced, written as a task waits. |

A `File-Error` is `Not-Found`, `Already-Exists`, `Not-A-Directory` (a path
through a file), `Permission-Denied`, one of the four a whole file's read
adds (`Not-Regular-File`, `Too-Long`, `Not-Text`, `Changed-While-Read`) or
`Other-Error`, and `file-error-message` describes it. Each kind is one some
program acts on; every other failure, such as
removing a directory that is not empty, is `Other-Error`. The runtime does
each operation through WASI preview1
(`crates/snail-scheme-support/src/paths.rs`). WASI has no file modes or
owners, and Rust exposes its device and inode numbers only as unstable API,
so a `File-Status` holds none of these. A page has no preopened directory,
so every path operation there fails with `Other-Error`.

### The clock, arguments and environment

`(monotonic-nanoseconds clock)` reads a `Clock`. The host's is WASI's
monotonic clock, from an origin the host chooses, so only differences mean
anything.

`(command-line arguments)` lists what the program was started with.
`(environment-variable environment name)` is a variable of the
`Process-Environment` the program started with, or `None` when it is unset,
and `(working-directory environment)` the working directory, against which a
relative path resolves, or `None` on a host with no file system. The host's
own channel for the working directory, `SNAIL_CWD`, reads as unset.

## `(snail core table)`

Immutable tables. An `Int-Table` is from 64-bit integers to values:
`empty-int-table`, `int-table-ref` (an `Option`), `int-table-set` and
`int-table-remove`. It is a Patricia trie on the key, after Okasaki and
Gill: an update copies the path to one leaf and shares the rest with the
table it came from, so a pass may keep every version it made. A `Table` is
from strings to values: `empty-table`, `table-ref`, `table-set`,
`table-remove`, `table-contains?`, `table-count`, `table-keys` and
`table-values`. It is an `Int-Table` keyed by each string's 64-bit FNV-1a
hash, whose leaves hold the strings that collide, so a key that is already
an integer, as the checker's identities are, pays for no text and no hash.

The order `table-keys` lists keys in is the trie's, which stage 0's tables
on Chez do not share, so the compiler never depends on it.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/core/table.sld)
