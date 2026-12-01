# Text and data

Pure libraries over values: numbers, text, and the encodings that carry
values to files, to the host and to the compiler.

## `(snail shell math)`

`pi`, `sin`, `cos`, `tan`, `asin`, `acos`, `atan`, `atan2`, `exp`, `log`
and `expt` on `F64`. They are FreeBSD's msun (fdlibm) as Rust's libm crate
carries it: the same polynomials, argument reductions and special cases, so
each result is within one ulp of the true value and equal to libm's bit for
bit, as `tests/programs/math` checks. WebAssembly has no floating-point
exception flags, so the originals' arithmetic done only to raise them is
left out.

`half-bits` rounds an `F32` to the nearest f16, ties to even, and answers
its 16 bits; `half-value` answers the value of such bits, exactly. Data
that the GPU reads as f16s packs them two to a 32-bit word, low first, as
WGSL's `unpack2x16float` reads them (`halves` in
[`(snail shell tensor)`](tensors.md)).

The point of porting rather than importing is that both hosts agree: the
same program gives the same bits on Node, on a page and on stage 0.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/math.sld)

## `(snail shell random)`

A SplitMix64 generator as a value: `make-random` from a seed, and
`random-next`, the generator after it. `random-value` is a generator's
number and `random-below` that number below a bound. Nothing is global, so
a program that threads its generator replays exactly, as the trainer
picks the order of its photographs.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/random.sld)

## `(snail shell text)`

Unicode character properties and case mapping: `char-upcase`,
`char-downcase` and `char-foldcase`, the `char-unicode-…?` and
`char-…-case?` tests, `char-digit-value`, and `string-upcase`,
`string-downcase` and `string-foldcase`. A character maps to one
character; a string's mapping is the full one, so `(string-upcase "ß")` is
`"SS"`. `string->grapheme-cluster-array` divides a text into its extended
grapheme clusters, what a reader takes for its characters: a letter with
its combining marks, a flag, an emoji joined by zero-width joiners. The
runtime computes them all with
[ICU4X](https://icu4x.unicode.org)'s compiled Unicode data
(`crates/snail-scheme-support/src/text.rs`, under the
[Unicode License](https://github.com/tsnl/snail-scheme/blob/main/doc/unicode-license.txt)),
and a program that imports the library is linked with the runtime's
`unicode` feature.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/text.sld)

## `(snail shell json)`

The `Json` value, with integer numbers apart from others and objects as
ordered members, and `json->string`, which writes what JavaScript's
`JSON.stringify` writes for the same value.

`string->json` reads any JSON text back as a `Json`, such as a language
server's message or a glTF scene, and `json-member` finds an object's
member. A program that only writes JSON carries no parser: a build emits
what a program reaches.

`string->json-values` reads a stream of consecutive JSON values, including adjacent objects. It returns `Some` with an empty list for an empty stream and `None` if any value is malformed.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/json.sld)

## `(snail shell wire)`

Values as bytes and back. `(deriving Serialize Deserialize)` at the end of a
record or enum makes both instances, with the library's `derive-serialize`
and `derive-deserialize` ([deriving](../snail-scheme/macros.md#deriving));
`serialize` writes a value and `deserialize` reads it:

```scheme
(record Point
  ((x I64)
   (y I64))
  (deriving Serialize Deserialize))

(ann (deserialize (serialize (new Point (x 1) (y 2)))) Point)
```

Each record and enum case has a 32-bit TypeId hashed from its library, its
name and its fields' schema, and a value is written as its case's TypeId
followed by its fields. So data written for another schema fails to read at
the first type that changed, instead of being misread. The games encode
their saves this way.

An `Encoder` is the reversed prefix of bytes written so far. Each
`encode` returns the next prefix. A `Decoder` holds the input and its
position. Each `decode` returns a pair containing its value and the
remaining decoder. `(read-wire bytes reader)` handles `Invalid-Wire` and
returns a `Result`. A schema mismatch, truncated field or trailing bytes
return `Err`. A game can report the error in its pause menu and keep the current state.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/wire.sld)

## `(snail shell syntax)`

The `Syntax` a `generate-library` recipe returns: the `define-library` form
of the library it generates, built with `form` and `library-syntax`. Its
producer writes the form as bytes (`write-generated-library`), which the
compiler decodes, so no text is printed or parsed in between and a byte
array reaches the compiler as the bytes it holds. Generated syntax has no
locations: the compiler places every generated form at the recipe
([generated libraries](../snail-scheme/macros.md)). `linked-files` is the
definition of a list of files, each by a path of its own with the linked
file it names, as a dataset's library holds them
([datasets](datasets.md)), and `files-library` the library a producer
writes to embed a build: one whose accessor links every file of the
build's output, by its path there
([embedding a build](../snail-scheme/workspaces.md#embedding-a-build)).

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/syntax.sld)

## `(snail shell zip)`

Zip archives, read a member at a time, as from a server that answers any
range of an archive's bytes: `zip-directory` finds the directory from the
archive's last `end-bytes`, `zip-entries` reads it into `Zip-Entry`
records, each with its span of the archive, from its local header to the
next member's, and `entry-contents` gives a member's bytes from its span,
kept as they are or deflated, checked against the directory's length and
CRC-32 (`crc32`). An archive past 4 GiB, or of more than 65,535 members,
keeps its wide numbers in Zip64's records, which every function reads.
Each function reads the bytes it receives. Malformed input performs a
private `Invalid-Zip` operation. The entry points handle it and return
`Err`, so callers can decode bytes in a function with an empty effect row.
Encrypted members, other methods and names that are not UTF-8 are refused.

`inflate`, which decodes a DEFLATE stream (RFC 1951), the format a zip
archive's members, gzip files and PNG images keep their bytes in, into the
number of bytes it must make, as a zip archive's directory gives it. Its
bit reader uses a lookup table for Huffman codes up to ten bits long and
reads longer codes a bit at a time. The parser checks decoded lengths and
collects literal bytes, stored input spans and backward copies. A single
loop expands them into a fresh byte array. An overlapping copy can double
its available prefix on each step. A malformed stream or one with the
wrong output size produces an error. `inflate` returns that error as a
`Result` and declares `Suspend`. `inflate-or-panic` returns bytes and
traps on malformed input.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/zip.sld)

## `(snail shell compiler digest)`

`sha256` over a byte array, and `bytes->hex`, the lowercase hex Node's
`digest('hex')` writes. The compiler names each file it links by this
digest, so stage 0 must compute the same one: a word is an `I64` holding an
unsigned 32-bit value, masked back to 32 bits after each sum and shift,
where WebAssembly's `i32` would wrap and Chez's integers would grow.

The module also holds the layout of what a digest names, which the
compiler encodes in links and builders, producers and hosts share: the
part size and prefix of a file stored in parts (`blob-part-size`,
`blob-parts-prefix`, `blob-parts`), an object's paths (`blob-raw-path`,
`blob-directory`), and `blob-digest?`, whether a text is a digest.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/compiler/digest.sld)
