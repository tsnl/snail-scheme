# The type checker: a sketch

*1 December 2026. A proposal: none of this is built. The front end
(`crates/resin`: `source`, `feedback`, `ast`, `parse`, `load`, `scope`)
stops where this begins. Everything here is proposed; section 14 lists
what the owner has to decide.*

The checker is an elaborator in the style of normalization by
evaluation, as [`unit`](https://github.com/tsnl/unit)'s was. Four sentences carry it:

1. **Types are expressions.** The grammar already has it so: `Vec(u8)` is
   a call, `(A, i64)` is a tuple, `def Vec3f: Type = Vec3(f32)` is a
   definition. So checking a program means evaluating part of it.
2. **There are two stages.** What is known when the program is compiled
   is static: types, rows, an array's length, which `impl` is meant.
   Everything else is dynamic. A type may depend on any static value and
   on no dynamic one.
3. **Equality of types is equality of values.** Two types are the same
   when they evaluate to the same value. A type that cannot be evaluated
   yet, because it mentions `T`, is a stuck value, and stuck values are
   compared as they stand.
4. **Copying a generic function is evaluation too.** Running the static
   stage with every `for` parameter known leaves the dynamic stage behind:
   one copy for that use, with no type left in it.

```
text ─parse─▶ AST ─load, scope─▶ Program ─elaborate─▶ core ─own─▶ core
     ─specialize─▶ monomorphic core ─lower─▶ WebAssembly
```

## 1. What comes in

`scope.rs` hands over a `Program`: the modules in dependency order, each
with its AST and what its top-level names mean (a declaration, an
effect's operation, a trait's member, a builtin, or several operations
that share a name), and one table of every declaration. Local names are
not resolved there. A local name is found in the checker's own context,
which is where its type is.

## 2. Two stages

| Static | Dynamic |
| --- | --- |
| A `for` parameter: `for (T: Type, n: usize)`. | Any other parameter whose type is a run-time type. |
| A parameter whose type exists only at compile time: `B: Type` in `Mapped(B: Type)`. | `let`, `match` and lambda bindings of run-time values. |
| A declaration's parameters: `struct Vec3(T: Type)`, `effect Yield(T: Type)`. | |
| A definition whose type exists only at compile time: `def Vec3f: Type`. | A definition of a run-time type: `def pi: f64`. |

There are two sorts. **`Type`** is the sort of types whose values exist
when the program runs: `i64`, `Vec(u8)`, `Fn(A) E -> B`. Every such type
has a layout. **`Kind`** is the sort of what exists only in the compiler:
`Type` itself, `Effect`, and function types over them such as
`Fn(B: Type) -> Type`. `Kind` has no name in the language, since nothing
abstracts over it.

A binder is static when it is written in a `for` list or a declaration's
parameter list, or when its type has sort `Kind`. So in
`def Command(D: Type, F: Type, M: Type) -> Type` every parameter is
static, and no code is emitted for `Command`: each call of it is
evaluated where it stands. A function type with a static parameter has
sort `Kind` itself: such a function is never a value at run time, only
something to be copied for the static arguments it is given.

**The rule that makes this "dependent types, staged":** an expression in
a static position (an annotation, an argument for a static parameter, a
row) is evaluated by the checker, so it may mention only static binders,
top-level definitions, and calls of functions with the empty row.

```
for (T: Type, n: usize)
def first(xs: Array(T, n)) -> T = ...          # the type depends on n

def bad(n: usize) -> Array(f32, n) = ...       # refused: n is dynamic
```

The core language has one dependent function type and does not know
this rule. The rule is a check in the elaborator. Lifting it later, for
a type that depends on a run-time value, changes that check and the back
end, not the calculus.

**Purity is what makes the static stage safe to run.** A function with
the empty row has no effect to perform at compile time, so any of them
may be called in a type. It may not return, so evaluation is budgeted: a
depth limit, and a clean message naming the call that ran away, as
`unit` had. Top-level values are pure, so a static position may read
`def width: usize = 16`.

## 3. Core terms

Elaboration turns the AST into core terms. Names are gone: a local is a
de Bruijn index, a top-level thing is its `ItemId`. Sugar is gone:
operators are calls of builtins, `e?` is one node, a struct pattern is a
match on its one case.

```rust
enum Term {
    Local(Index),                  // 0 is the nearest binder
    Item(ItemId),                  // a declaration, operation or member
    Builtin(Builtin),              // i64, Box, Array, IO, clone, +, ...
    Meta(MetaId),                  // not yet known; section 5
    Sort(Sort),                    // Type, Kind
    Literal(Literal),

    Function(Box<FunctionType>),   // Fn, FnOnce, and static functions
    Lambda(Box<Lambda>),
    Call { function: Box<Term>, arguments: Vec<Term> },

    Tuple(Vec<Term>), TupleType(Vec<Term>),
    Construct { case: Case, fields: Vec<Term> },
    Field { value: Box<Term>, field: FieldIndex },
    Member { instance: Box<Term>, member: MemberIndex },   // section 9
    Row(Vec<Term>),                                        // section 7

    Let { .. }, If { .. }, Match { .. }, Handle { .. },
    Try(Box<Term>),
}

struct FunctionType {
    kind: FunctionKind,            // Fn, FnOnce, or Static
    implicit: Vec<Binder>,         // the `for` list, solved at each use
    where_: Vec<Constraint>,       // instances the caller supplies
    parameters: Vec<Binder>,       // each may mention the ones before it
    row: Term,
    result: Term,                  // may mention every binder
}
```

A function takes all its arguments at once, as it is written. The
parameters are a telescope: each binder's type is checked with the
earlier ones in scope. That is the whole of the dependency.

Each binder, and each occurrence of a dynamic local, carries what the
elaborator learned and later passes need: the stage, and for an
occurrence whether it copies the value, takes it, or reads it in place
(section 11).

## 4. Values, evaluation and conversion

`eval` takes a term and an environment to a value. `quote` takes a value
back to a term in normal form. `conv` compares two values.

```rust
enum Value {
    Sort(Sort),
    Scalar(ScalarType),                        // i64, f32, bool, ...
    Integer(i128), Float(f64), Bool(bool), Char(char), Text(Rc<str>),
    Data { item: ItemId, arguments: Vec<Value> },      // Vec3(u8), Yield(T)
    Applied { builtin: Builtin, arguments: Vec<Value> },   // Box(T)
    Tuple(Vec<Value>), TupleType(Vec<Value>),
    Variant { case: Case, fields: Vec<Value> },        // compile-time data
    Function(Rc<FunctionValueType>),           // binders with closures
    Closure(Rc<Closure>),                      // a function known now
    Row(Row),                                  // section 7
    Instance(Rc<Instance>),                    // an impl, section 9
    Stuck(Neutral),
}

struct Neutral { head: Head, spine: Vec<Elimination> }
enum Head { Variable(Level), Meta(MetaId), Extern(ItemId) }
enum Elimination { Call(Vec<Value>), Field(FieldIndex), Member(MemberIndex),
                   Operator(Builtin, Vec<Value>), Match(Rc<StuckMatch>) }
```

- **A stuck value is a variable with what was done to it.** Under
  `for (T: Type)`, `T` evaluates to `Stuck(Variable(level))`, and
  `Vec(T)` to `Data { Vec, [T] }`. `n + 1` with `n` static and unknown
  is stuck on `n` with one `Operator` in its spine. This is what `unit`
  called a neutral, except that the head here is usually a rigid
  variable and not a metavariable, so two of them can be told apart.
- **A declared type is its name applied.** `struct` and `enum` are
  generative: `List(i64)` is `Data { List, [i64] }` and is never
  unfolded to its cases. That is what lets a type mention itself through
  a `Box`. Cases and fields are looked up when a `match`, a construction
  or the layout asks.
- **`Ref` of a `Box` is `Ref` of what it holds.** `Ref(Box(U))`
  evaluates to `Applied { Ref, [U] }`, and `Ref(T)` is stuck on `T` until
  `T` is known. So generic code and the code it is copied into agree on
  what a reference to a box is, and nothing else has to know the rule.
- **A static definition is unfolded.** `Vec3f` evaluates to
  `Data { Vec3, [f32] }`. A static definition that mentions itself other
  than through a declared type is refused when its value is first
  demanded.
- **`conv`** forces both sides (following solved metavariables), then
  compares by shape. Same declared type and convertible arguments. Two
  function types: apply both to the same fresh variables and compare
  what comes back. Two stuck values: the same head and convertible
  spines. Two rows: section 7. Nothing knows arithmetic: `n + m` and
  `m + n` are different stuck values.
- **Dynamic code is not evaluated.** `unit` ran one walk that gave every
  expression a type and a value. Here the elaborator gives an expression
  a core term and a type, and evaluates only what stands in a static
  position or is called from one. The program is compiled, not run.

Messages print types by `quote` and a printer for terms in surface
syntax. A mismatch against an annotation also points at the annotation,
so an unfolded alias can be read beside the name that was written.

## 5. Elaboration

Two judgments, as in any bidirectional checker, each in a context and
under an ambient row (section 7):

```
check(expression, expected type) -> term
infer(expression)                -> (term, type)
```

The context is a stack of binders: name, type, stage, and for a static
one its value. Looking a name up walks the stack and then the module's
scope.

**The expected type chooses the reading.** `(A, i64)` checked against
`Type` is a tuple type; against `(Type, Type)` or with nothing expected
it is a tuple of two values. `()` is the unit type or the unit value the
same way. `IO + E` is a row because `Effect` is expected.

**`for` parameters are solved at each use.** A reference to
`map : for (A: Type, B: Type, E: Effect) Fn(...) E -> List(B)` makes one
metavariable for each of `A`, `B` and `E`. In a call the result type is
unified with the expected type first, then each argument is checked, so
`let held: Vec(u8) = empty() in` solves `empty`'s `T` from the left. A
metavariable still unsolved when its definition has been checked is an
error at the reference: "cannot tell what `T` is here".

**Metavariables are first-order.** One is solved when it stands bare
against a value, and only by a value whose variables were all in scope
where it was made. Under a `Ref` it counts as bare: `Ref(?T)` against
`Ref(X)` solves `?T` to `X`. A `Ref(X)` is never a reference to a box as
such, so `clone(&b)` of a `Box(i64)` is an `i64`, and a `Box(i64)` is
asked for by writing `T`. Two types that are both stuck wait until one
is solved. `?F(A)` against `Box(A)` is not solved. `unit` left
the scope check out and accepted any two stuck values as equal; both are
closed here.

**Subsumption is the one directed rule**, applied where an inferred type
meets an expected one, and never inside a type's arguments:

- `Never` fits any type;
- an `Fn` fits where an `FnOnce` of the same signature is expected;
- a function fits where one with a larger row is expected.

Everything else is `conv`. A definition's name used as a value is an
`Fn` that captured nothing.

**A top level is checked in two passes**, which works because every
top-level definition states its type. First every signature, in any
order, demanding static definitions' values as they are needed. Then
every body against its signature. So definitions may refer to each other
freely, and no use decides a definition's type.

**Numbers.** A literal is checked against the type expected: `256`
against `u8` is refused with the range. With nothing expected it gets a
metavariable that only an integer type (or a float type) may solve, and
one never solved becomes `i64` (or `f64`). Arithmetic and ordering are
builtins over the scalar types. `==` on anything else is the `Eq`
trait's member.

## 6. Places

A function takes what it is handed. Three forms do not take their
operand, and the elaborator has one extra judgment for it:

```
place(expression) -> (place term, type)
```

- **`&e`** makes a `Ref` to the place `e`.
- **A path**, `e.x`, reads a field of the place `e`. If `e` is a `Ref`,
  it reads through it.
- **`e.*`** is the place the `Ref` `e` points at.

A place is a local, a field of a place, what a place that is a `Box`
holds, or `e.*`. A path or a `.*` that ends in a `Copy` part is a read
that copies. One that ends in an owner is allowed only under `&` or a
longer path: through a `Ref` it is an error to take it, and that is
decided by the type alone, never by a count. Anything else in a value
position takes the value. `at`, `length`, `whole` and `clone` are
ordinary functions over a `Ref` and need nothing here.

`&e` is the one form that makes a reference, and `Ref` is only a type.
In a lambda, a name used only under `&` is captured as a `Ref` and any
other use captures the value, so the elaborator knows what a closure
holds when it has read its body.

The three readings of an occurrence (copy, take, read in place) are
decided here, because they depend on types: whether the part is known to
be `Copy`. What follows from them is the ownership pass's (section 11).

## 7. Rows

A row is a value of type `Effect`:

```rust
struct Row { labels: Vec<Value>, tail: Option<Neutral> }
```

The labels are `IO` or a declared effect applied to its arguments, kept
sorted by effect, at most one for each effect. The tail is a row
variable: a `for (E: Effect)` parameter, or a metavariable.

- **`+` is union.** Two labels of one effect unify their arguments, so
  `Yield(i64) + Yield(String)` is refused. Two different tails are
  refused: a row ends in at most one variable.
- **Every body has an ambient row**: what it is allowed to perform. For
  a `def` or a `fun` it is the row written. A call's row, and an
  operation's label, must be included in it.
- **A lambda's row is the least its body needs.** Checked against
  `Fn(A) E -> B`, its ambient row is `E`. Inferred, its ambient row is a
  metavariable. Inclusions into a metavariable are collected, and when
  the enclosing definition has been checked each one becomes the union
  of what flowed into it. Then every inclusion is checked.
- **Inclusion, not equality, where a function is handed over.** That is
  the third subsumption rule. In a type's argument rows must be equal: a
  `Ref(Fn(A) -> B)` is not a `Ref(Fn(A) Exn -> B)`, because a closure
  with the empty row is called as a WebAssembly function and one with
  `Exn` is handed a frame to return to (README, section 5), and nothing
  behind a `Ref` can be wrapped.

These are the rules the Scheme prototype checks (tsnl/snail-scheme#1048), restated
over values.

## 8. Handlers

`handle body with var state: S = start` and its clauses, checked with
ambient row `R`:

1. The clauses other than `drop` name the operations of exactly one
   effect. Its parameters become metavariables: `Yield(?T)`.
2. `S` is evaluated, and `start` is checked against it.
3. `body` is checked with ambient row `Yield(?T) + R`. Its type is `B`.
4. The `handle`'s type `H` is what is expected of it, or the `drop`
   clause's result, or `B` when there is none. That clause takes a `B`.
5. A clause's row must be included in `R`: a clause runs outside its own
   `handle`.
6. A `fun` clause has its operation's signature, compared by `conv`, and
   its body is checked against the operation's result. The state is in
   scope as a place of type `S`: it is read, and not taken.
7. A `ctl` clause has its operation's parameters and the result `H`.
   Two names are in scope that are local to it. For an operation that
   answers `A`: `continue: FnOnce(answer: A) R -> H`, or with a state
   `FnOnce(answer: A, state: S) R -> H`; and the state's name, a local
   of type `S` that the clause owns.
8. In the `drop` clause the state's name is a local the clause owns,
   too.

`continue` is an owner like any `FnOnce`, and the state is an owner like
any local: each is called, handed on or dropped, once on every path. So
nothing here says that `continue` runs once, or that a state is handed
back: the ownership pass does, by its ordinary rules. It also decides
what a clause costs from where `continue` is called (README, section 4).

A clause mentions what is around its `handle` only as a copy or under
`&`, and mentions no owner the body takes. A `handle` whose clause keeps
`continue` captures as a lambda does.

A clause for an operation that answers `Never`, such as `raise`, cannot
answer, so it is a `ctl` or it does not return.

## 9. Traits

A trait is a static record type, an `impl` is a static value of it, and
a `where` is a static parameter the compiler fills in.

```
trait Container =                        # Container(Self: Type) : Kind
    Item: Type
    fun Mapped(B: Type) -> Type
    fun first_item(container: Self) -> Option(Self.Item)

impl Container for Numbers = ...         # an Instance of Container(Numbers)

for (T: Type) where T :? Describe
impl Describe for List(T) = ...          # a function from T's instance
```

- **A member used as a function** has the type its trait gives it, with
  `Self` as one more `for` parameter and `Self :? Trait` as its `where`.
  `to_hex(rgb)` solves `Self` to `Vec3(u8)` from the argument, then finds
  the instance, and elaborates to `Member(instance, to_hex)`.
- **Finding an instance** looks at the evaluated type's head. A declared
  or built-in type: the one `impl` of that trait whose head matches, its
  own `for` parameters solved by matching and its `where` found in turn.
  A stuck type, such as `T` or `C.Item`: a `where` in the context.
  `impl` heads may not overlap; that is checked when they are declared.
  A constraint whose type is still a metavariable waits until it is
  solved.
- **An associated type is a member that is a type.** `C.Item` under
  `where C :? Container` evaluates to a stuck `Member` of the instance
  variable. With `C` known it evaluates to `i64`. `Mapped(B)` is a call
  of a static function. Nothing in the checker is special to associated
  types or to generic ones.
- **`a.b` in general** is decided by what `a` is. A value of a struct
  type: its field. Otherwise `a` is a type or an effect, and `b` is a
  member of it: an enum's case, an effect's operation (`Exn.raise`), or
  a member of the one trait in scope that `a` implements and that has a
  `b`. The elaborator infers `a` first, and its type says which.
- **`a :? B`** is the checker's own judgments, asked as a question: for
  a value and a type, whether `a` checks against `B`; for a type and a
  trait, whether an instance is found; for two traits or two rows,
  whether the first is included in the second. Its answer is a static
  `bool`. A `where` is such a condition, and its `:?`s joined by `and`
  are the instances the caller supplies. With an operand that is still
  stuck, the answer is stuck too, unless a `where` in scope says it.
- **`Copy` and `Drop`** are built-in traits, and every type has exactly
  one of them. `Drop(E: Effect)` takes the row that letting go performs,
  and a type is `Drop(E)` for one `E`: the union of its parts' rows, or
  the row its `impl` names, which must include that union. `Drop` alone
  is `Drop` of the empty row. A stuck `T` is `Copy` under a
  `where T :? Copy`, `Drop(E)` under a `where T :? Drop(E)`, and `Drop`
  of the empty row otherwise, so a type whose drop performs fits only a
  parameter that says so.
- **`Copy`** is decided by a type's shape: scalars, `Ref`s, and
  aggregates of them, unless the type has an `impl Drop`. For a stuck
  type it is known only from a `where T :? Copy`. Otherwise a `T` moves.
  A closure is never `Copy`, whatever it captured: `Fn(A) E -> B` does
  not say.
- **`impl Drop(E) for T`** is the one instance of `Drop` a program
  writes (README, section 2). Its member is
  `dispose(value: Ref(Self)) E -> ()`. `drop(x)` at such a `T`
  elaborates to `dispose(&x)` and then the builtin that drops part by
  part; at any other type it is the builtin alone. Either way the call
  has the row `E` of `T :? Drop(E)`. `dispose` is no name in scope: a
  program writes it in an `impl` and calls it nowhere.
- **A value whose drop performs** is tracked by the ownership pass, which
  knows each local's `E`: such a value is not alive across a call whose
  row holds more than `IO`, is not captured by a lambda, and is not a
  handler's state; and every drop the program did not write, at a `?` or
  a `_`, needs `E` in the row of the function it is in.
- **`[derive(Eq, Repr)]`** makes the `impl` from the declaration's
  fields, in core, before bodies are checked.

## 10. Patterns

A `match` infers its scrutinee and forces its type to a head. A
constructor pattern's path is resolved against that enum, and its
arguments are checked against the case's fields with the type's
arguments put in. Matching through a `Ref(T)` binds a part as itself
when it is known to be `Copy`, as a `Ref` to it otherwise, and as a
`Ref(U)` into the box when it is a `Box(U)`.

Coverage is the usual check on the matrix of patterns: an arm that can
never be reached is a warning, a value no arm takes is an error that
names one such value. Arms are checked against the expected type, or
against the first arm's when none is expected; an arm of type `Never`
decides nothing.

## 11. After elaboration: ownership

A separate pass over core, definition by definition, before copying. It
needs what elaboration left on each occurrence (copy, take or read) and
decides what the README's section 2 says in terms of names:

- a name taken is finished; a later use is an error that points at the
  take;
- an owner is handed over, taken apart or dropped on every path; one
  still held at the end of a path is an error there;
- which fields of a value have been taken, for `{ v with x = e }`;
- where a `Ref` is let go, after its last use, and where one is copied,
  which adds to a count;
- that no owner is dropped while a `Ref` made from it in the same
  function is still to be used;
- which locals are referred to and so have a count;
- that no result is built from a `Ref` to a local of the same function,
  where that can be seen without looking into a call;
- whether a lambda or a local `fun` gives away a capture, which makes it
  an `FnOnce`;
- what a clause does with `continue` and with its state, which are
  owners like any other; that a clause takes nothing from around its
  `handle`; and that a `Ref` in a local that is referred to is let go
  when the local ends.

It inserts no drop: the program wrote them, and this pass only checks.
So a call written last is a tail call with nothing after it.

It checks generic definitions as they are written, once. So what it
needs to know of a type variable has to be in a `where`, and a `T` it
knows nothing of is an owner.

Five findings of the third reading are settled here and nowhere else:
what a `handle` captures (1), where an update looks at the count (2),
the state taken and handed back (4), `continue` in a local `fun` (9),
and a tail call past a referred-to local (10).

## 12. After that: one copy for each use

The specializer is `eval` and `quote` again. Starting from `main`, it
evaluates a definition's body in an environment where the static binders
have their values and the dynamic ones are variables. What comes back
from `quote` is the body with every type closed, every member replaced
by the `impl`'s function, and every call of a generic definition
pointing at a copy named by the definition and its static arguments in
normal form. A new name goes on the work list. This is what `unit`
called the codegen seam.

A definition that asks for a copy of itself whose arguments contain the
arguments it was copied for is refused there, with the chain. That is
the README's "may not call itself at a type that grows".

The result has no `for`, no `where`, no `Type` and no metavariable. The
back end starts from it: closures, layout, WebAssembly. Which functions
keep their frames in memory it reads off each one's row.

## 13. Examples, worked

**`map`** (`examples/list.resin`).

```
for (A: Type, B: Type, E: Effect)
def map(f: Ref(Fn(A) E -> B), xs: List(A)) E -> List(B) = ...
```

The signature evaluates under three static variables to a function type
whose parameters are `Applied { Ref, [Function { [A], row E, B }] }` and
`Data { List, [A] }`. In the body, `f(x)` is a call through the `Ref`;
its row is `E`, which is the ambient row. `map(f, unbox(rest))` makes
`?A ?B ?E`, solved to `A B E` by the arguments.

In `squares_and_cubes`, `let square = |x| x * x` infers
`Fn(?T) ?e -> ?T`, and `*` leaves the constraint that `?T` be a number
type. `map(&square, clone(&xs))` unifies `Ref(Fn(?A) ?E -> ?B)` with
`Ref(Fn(?T) ?e -> ?T)` and `List(?A)` with `List(i64)`: so
`?A = ?B = ?T = i64`, which is a number type, and `?E = ?e`, which ends
as the empty row since nothing flowed into it.

**`counted`** (`examples/effects.resin`).

```
for (A: Type, E: Effect)
def counted(body: FnOnce() Counter + E -> A) E -> (A, i64) =
    handle body() with
        var count: i64 = 0
        fun drop(value: A) -> (A, i64) = (value, count)
        ctl next() E -> (A, i64) = continue(count, count + 1)
```

`next` names `Counter`. The body `body()` has row `Counter + E`, which
is the ambient row inside the `handle`, `Counter + R` with `R = E`. `B`
is `A`, and `0` is checked against the state's type, `i64`. `drop` takes
an `A` and gives `(A, i64)`, which is `H` and the result expected;
`count` there is the state. `next` is a `ctl`, so `count` is its own,
and `continue` is an `FnOnce(answer: i64, state: i64) E -> (A, i64)`:
the operation's result, the state, the row of the body besides
`Counter`, and `H`. Calling it performs `E`, which is the clause's row.
Its call is the clause's last act, so the clause is a call.

**`to_hex`** (`examples/colors.resin`). In `impl ToHex for Color`,
`to_hex(rgb)` with `rgb: Vec3(u8)` solves `Self = Vec3(u8)` and finds
`impl ToHex for Vec3(u8)` by its head `Vec3` and argument `u8`. In
`hex_of_all`, `map(&to_hex, colors)` checks `&to_hex` against
`Ref(Fn(?A) ?E -> ?B)` first. `to_hex` used as a value is the member
for some `Self`, so `Self = ?A`, `?B = String`, and the constraint
`?A :? ToHex` waits. Then `colors: Span(Color)` solves `?A`, and the
constraint finds `impl ToHex for Color`.

## 14. For the owner to decide

1. **Staged dependency** (section 2): a type may depend on any static
   value and on no dynamic one. The alternative is types that depend on
   run-time values, which needs proofs or run-time checks and a back end
   that can lay out what it cannot size.
2. **Two sorts, `Type` and an unnamed `Kind`**, where `unit` had `type`
   as its own type. Two sorts make the stage of a binder a matter of its
   type's sort.
3. **Any pure function may run in a type**, under a budget. Then
   `Array(T, n + m)` means something: equal to another length when both
   evaluate to the same number or the same stuck expression. The README
   says lengths are not computed yet; this would compute them and prove
   nothing about them.
4. **A static parameter beside dynamic ones**:
   `def zeros(T: Type, n: usize) -> Vec(T)` falls out of section 2 and
   would be allowed. `for` parameters are always solved, never written
   at a call.
5. **An integer literal nobody constrains is an `i64`**, a float an
   `f64`.
6. **Rows are equal, not included, inside a type's arguments**
   (section 7), so a pure closure behind a `Ref` is not passed where an
   effectful one is expected without a lambda around it.
7. **Generic definitions are checked once, as written**, so ownership
   needs `where T :? Copy` to copy a `T`. The alternative checks each
   copy and reports errors in terms of a use.
8. **`for` only on definitions and `impl`s.** A generic function used as
   a value is one copy of it, chosen there. `unit` let the `∀` travel
   with the value.
9. **`a:f(args)` never reaches the elaborator**: the parser has made it
   `f(a, args)`. So nothing here refers to a receiver unasked, and
   `a.f(args)` is always the call of a member or of a field.
10. **Indices and levels**, where `unit` gave every binder a number of
    its own.

## 15. The order of building it

Each step ends in programs that are checked, and refused with the right
feedback when they are wrong.

1. Core, values, `eval`, `quote`, `conv`, contexts. Functions over
   scalars, `let`, `if`, local `fun`s, literals.
2. Tuples, structs, enums, `Array(T, n)`, `match` and coverage.
3. `for`, metavariables, static definitions, and the specializer. `Box`,
   `Option` and `Vec` are generic, so this cannot wait for the README's
   sixth slice.
4. Places and the three readings; then the ownership pass.
5. Closures, `Fn` and `FnOnce`.
6. Traits, instances, associated types, `derive`.
7. Rows, then handlers.
