"""Print the lowered program as Wasm text over one linear memory.

Every decision is already made in the IR, so printing cannot fail. Four things
are settled here because they are properties of where an expression sits or of
the module as a whole:

- A call in tail position becomes `return_call`, so recursion runs in constant
  stack. Recursion is the language's only loop, which makes this required. A
  tail call first gives up its frame: it moves the memory arguments it put in
  the next frame down over its own, and resets the stack pointer.
- A `let` or sequence in operand position is wrapped in a block; in a body or a
  branch, its instructions run in line.
- A `let` gets a Wasm local of its own. A Wasm local belongs to its whole
  function, so a name that the function binds more than once is numbered.
- Memory is laid out from address 0: a few bytes nothing is stored in, so no
  address is 0, the module's data, the allocator's lists, the stack, then the
  heap. The allocator and the counting of owners are emitted here, as Wasm; no
  host code allocates.
"""

import dataclasses
from collections.abc import Iterator, Mapping
from dataclasses import dataclass, field, replace
from typing import cast

from . import lir

__all__ = ["STACK_BYTES", "emit"]


#
# Public API
#


# The stack's size. A call that would pass its end traps.
STACK_BYTES = 1 << 20


def emit(module: lir.Module) -> str:
    functions = module.functions
    p = module.pointer
    word = 8 if p == "i64" else 4
    lists = align(module.data_end, 16)
    stack = lists + LISTS * word
    heap = stack + STACK_BYTES
    pages = heap // PAGE + 1
    index = "i64 " if p == "i64" else ""
    elements = (
        (f"(elem (i32.const 0) func {' '.join(map(ident, module.table))})",)
        if module.table
        else ()
    )
    runtime = (
        RUNTIME.replace("LISTS", str(lists))
        .replace("WORD", str(word))
        .replace("SHIFT", str(3 if p == "i64" else 2))
        .replace("BITS", str(8 * word))
        .replace("PTR", p)
    )
    sections = (
        *(emit_import(f) for f in functions if f.link_name is not None),
        f'(memory (export "memory") {index}{pages})',
        f"(global {SP} (mut {p}) ({p}.const {stack}))",
        f"(global {HEAP} (mut {p}) ({p}.const {heap}))",
        f"(table {len(module.table)} funcref)",
        *elements,
        *(f"(data ({p}.const {d.address}) {quote(d.content)})" for d in module.data),
        runtime,
        *(emit_function(f, p, heap) for f in functions if f.link_name is None),
    )
    return "(module\n" + "\n".join(s for s in sections if s) + ")\n"


#
# Module fields
#


PAGE = 65536
SP = '$"@sp"'
HEAP = '$"@heap"'
BASE = '$"@base"'

# How many lists of free blocks the allocator keeps: one for each power of
# two a block's size can be.
LISTS = 64

# The allocator and the counting of owners. PTR is the pointer type, WORD its
# size in bytes, BITS in bits, SHIFT the log of WORD, and LISTS the address of
# the lists of free blocks.
#
# A block's size is rounded up to a power of two, 16 at least, and each size
# has a list of the blocks freed at it, linked through their first words. An
# empty list takes a block from the end of the heap, growing the memory.
# Whoever frees a block says its size, so a block carries none.
#
# A counted block starts with its count of owners. A count of -1 marks data
# the module came with, which is never freed. `@last` gives up one owner and
# says whether none is left; what the block held is then for the caller to
# drop. `snail_alloc_bytes` makes a boxed array of bytes for the host to fill:
# a count of 1, the length, then the bytes. `snail_live_blocks` is how many
# blocks are allocated and not freed, which a program ends with at 0.
RUNTIME = """\
(global $"@live" (mut i32) (i32.const 0))
(func $"@list" (param $size PTR) (result PTR)
  (PTR.add
    (PTR.const LISTS)
    (PTR.shl
      (PTR.sub
        (PTR.const BITS)
        (PTR.clz
          (PTR.sub
            (select
              (local.get $size)
              (PTR.const 16)
              (PTR.gt_u (local.get $size) (PTR.const 16)))
            (PTR.const 1))))
      (PTR.const SHIFT))))
(func $"@alloc" (param $size PTR) (result PTR)
  (local $list PTR)
  (local $at PTR)
  (local $end PTR)
  (global.set $"@live" (i32.add (global.get $"@live") (i32.const 1)))
  (local.set $list (call $"@list" (local.get $size)))
  (local.set $at (PTR.load (local.get $list)))
  (if (PTR.ne (local.get $at) (PTR.const 0))
    (then
      (PTR.store (local.get $list) (PTR.load (local.get $at)))
      (return (local.get $at))))
  (local.set $at (global.get $"@heap"))
  (local.set $end
    (PTR.add
      (local.get $at)
      (PTR.shl
        (PTR.const 1)
        (PTR.shr_u (PTR.sub (local.get $list) (PTR.const LISTS)) (PTR.const SHIFT)))))
  (if (PTR.gt_u
        (PTR.shr_u (PTR.add (local.get $end) (PTR.const 65535)) (PTR.const 16))
        (memory.size))
    (then
      (if (PTR.eq
            (memory.grow
              (PTR.sub
                (PTR.shr_u (PTR.add (local.get $end) (PTR.const 65535)) (PTR.const 16))
                (memory.size)))
            (PTR.const -1))
        (then (unreachable)))))
  (global.set $"@heap" (local.get $end))
  (local.get $at))
(func $"@free" (param $at PTR) (param $size PTR)
  (local $list PTR)
  (global.set $"@live" (i32.sub (global.get $"@live") (i32.const 1)))
  (local.set $list (call $"@list" (local.get $size)))
  (PTR.store (local.get $at) (PTR.load (local.get $list)))
  (PTR.store (local.get $list) (local.get $at)))
(func $"@retain" (param $at PTR)
  (if (PTR.eqz (local.get $at)) (then (return)))
  (if (PTR.lt_s (PTR.load (local.get $at)) (PTR.const 0)) (then (return)))
  (PTR.store (local.get $at) (PTR.add (PTR.load (local.get $at)) (PTR.const 1))))
(func $"@last" (param $at PTR) (result i32)
  (local $count PTR)
  (if (PTR.eqz (local.get $at)) (then (return (i32.const 0))))
  (local.set $count (PTR.load (local.get $at)))
  (if (PTR.lt_s (local.get $count) (PTR.const 0)) (then (return (i32.const 0))))
  (if (PTR.eqz (local.get $count)) (then (unreachable)))
  (local.set $count (PTR.sub (local.get $count) (PTR.const 1)))
  (PTR.store (local.get $at) (local.get $count))
  (PTR.eqz (local.get $count)))
(func $"@release.env" (param $env PTR)
  (if (call $"@last" (local.get $env))
    (then
      (return_call_indirect (param PTR)
        (local.get $env)
        (i32.load offset=WORD (local.get $env))))))
(func $"@alloc_bytes" (export "snail_alloc_bytes") (param $length PTR) (result PTR)
  (local $box PTR)
  (local.set $box
    (call $"@alloc" (PTR.add (local.get $length) (PTR.const 16))))
  (PTR.store (local.get $box) (PTR.const 1))
  (PTR.store offset=WORD (local.get $box) (local.get $length))
  (local.get $box))
(func (export "snail_live_blocks") (result i32)
  (global.get $"@live"))"""


def emit_import(function: lir.Function) -> str:
    """Import an extern. A Unit result is the i32 a JS `undefined` converts to: 0."""
    assert function.link_name is not None
    return (
        f'(import "snail_runtime" {quote(function.link_name)} '
        f"(func {ident(function.name)} {signature(function)}))"
    )


@dataclass
class Context:
    """What an expression's place in its function decides: the pointer type,
    where the stack ends, the function's frame, and the locals that printing
    it has needed so far."""

    pointer: lir.ValType
    limit: int
    frame: int
    temporaries: list[tuple[str, lir.Type]] = field(
        default_factory=lambda: list[tuple[str, lir.Type]]()
    )

    def temporary(self, type_: lir.Type) -> str:
        name = f"@tail.{len(self.temporaries)}"
        self.temporaries.append((name, type_))
        return name

    def base(self) -> str:
        return f"(local.get {BASE})" if self.frame else f"(global.get {SP})"

    def top(self) -> str:
        if not self.frame:
            return f"(global.get {SP})"
        p = self.pointer
        return f"({p}.add (local.get {BASE}) ({p}.const {self.frame}))"


def emit_function(function: lir.Function, pointer: lir.ValType, limit: int) -> str:
    assert function.body is not None
    context = Context(pointer, limit, function.frame)
    scoped = scope_lets(function.body, function.parameters)
    body = sequence(scoped, True, context)
    returns = not isinstance(function.result, lir.Empty)
    locals_: dict[str, lir.Type] = {
        n: t for n, t in lets(scoped) if not isinstance(t, lir.Empty)
    }
    locals_.update(context.temporaries)
    if function.frame:
        locals_["@base"] = lir.Scalar(pointer)
        enter = (
            f"(local.set {BASE} (global.get {SP}))",
            f"(global.set {SP} ({pointer}.add (local.get {BASE})"
            f" ({pointer}.const {function.frame})))",
            f"(if ({pointer}.gt_u (global.get {SP}) ({pointer}.const {limit}))"
            " (then (unreachable)))",
        )
        leave = (f"(global.set {SP} (local.get {BASE}))",)
        if returns:
            locals_["@result"] = function.result
            leave = ('(local.set $"@result")', *leave, '(local.get $"@result")')
        body = (*enter, *body, *leave)
    spelled = "".join(
        f"\n  (local {ident(n)} {value_type(t)})" for n, t in locals_.items()
    )
    export = f" (export {quote(function.export)})" if function.export else ""
    return (
        f"(func {ident(function.name)}{export} {signature(function)}{spelled}\n"
        f"{indent(body)})"
    )


def scope_lets(body: lir.Expr, parameters: tuple[lir.Local, ...]) -> lir.Expr:
    """Name each `let` apart from every other binding in its function.

    A `let` binds its name in its body alone, so one function may bind a name
    twice, even at two types: `f(1)(2)` binds `closure@1:1` for each call. The
    first binding of a name keeps it; a later one is numbered.
    """
    taken = {p.name for p in parameters}

    def fresh(name: str) -> str:
        count, candidate = 1, name
        while candidate in taken:
            count += 1
            candidate = f"{name}#{count}"
        taken.add(candidate)
        return candidate

    def rename(expr: lir.Expr, names: Mapping[str, str]) -> lir.Expr:
        match expr:
            case lir.Local(name=name):
                return replace(expr, name=names.get(name, name))
            case lir.Let(name=name, value=value, body=inner):
                value = rename(value, names)
                bound = fresh(name)
                return lir.Let(bound, value, rename(inner, {**names, name: bound}))
            case _:
                return lir.map_children(expr, lambda e: rename(e, names))

    return rename(body, {})


def signature(function: lir.Function) -> str:
    parameters = " ".join(
        f"(param {ident(p.name)} {value_type(p.type)})"
        for p in function.parameters
        if not isinstance(p.type, lir.Empty)
    )
    return f"{parameters}{result(function.result)}"


def result(type_: lir.Type) -> str:
    """A result clause; a type of size zero has none."""
    return "" if isinstance(type_, lir.Empty) else f" (result {value_type(type_)})"


#
# Expressions
#


def sequence(expr: lir.Expr, tail: bool, context: Context) -> tuple[str, ...]:
    """Instructions that leave the expression's value on the stack.

    A value of size zero leaves nothing, but what computes it still runs.
    """
    match expr:
        case lir.Let(value=value, body=body) if isinstance(value.type, lir.Empty):
            return (*sequence(value, False, context), *sequence(body, tail, context))
        case lir.Let(name=name, value=value, body=body):
            return (
                f"(local.set {ident(name)} {operand(value, context)})",
                *sequence(body, tail, context),
            )
        case lir.Seq(first=first, then=then):
            return (*discard(first, context), *sequence(then, tail, context))
        case lir.Call(into=into) | lir.CallIndirect(into=into) if into is not None:
            # The callee writes its result at `into`, which is the call's value.
            made = call(expr, "call", (*expr.arguments, into), context)
            return (made, *sequence(into, False, context))
        case lir.Call() | lir.CallIndirect() if tail and (context.frame or expr.homes):
            return tail_call(expr, context)
        case _:
            return (instruction(expr, tail, context),)


def tail_call(expr: lir.Call | lir.CallIndirect, context: Context) -> tuple[str, ...]:
    """Give up the frame, then `return_call`.

    Arguments are computed first, while the frame they may read is whole. A
    memory argument is the address of a value that may be in this frame, so
    each is copied past the frame, and from there down into the room the
    callee's frame keeps for it, whose address is passed instead. Copying out
    first means none is overwritten before it is read. An argument that is
    this function's own parameter for the same room stays where it is.
    """
    p = context.pointer
    held: list[lir.Expr] = []
    before: list[str] = []
    index = (expr.index,) if isinstance(expr, lir.CallIndirect) else ()
    for argument in (*expr.arguments, *index):
        if isinstance(argument.type, lir.Empty):
            before.extend(discard(argument, context))
        elif isinstance(argument, lir.Local | lir.Const):
            held.append(argument)
        else:
            name = context.temporary(argument.type)
            before.append(f"(local.set {ident(name)} {operand(argument, context)})")
            held.append(lir.Local(name, argument.type))
    passed = held[:-1] if isinstance(expr, lir.CallIndirect) else held
    spelled = [operand(a, context) for a in passed if not isinstance(a.type, lir.Empty)]
    places = [
        i for i, a in enumerate(expr.arguments) if not isinstance(a.type, lir.Empty)
    ]
    moving = tuple(
        (places.index(home.argument), home) for home in expr.homes if not home.kept
    )
    for at, home in moving:
        aside = plus(context.top(), home.offset, p)
        before.append(f"(memory.copy {aside} {spelled[at]} ({p}.const {home.size}))")
    for at, home in moving:
        aside = plus(context.top(), home.offset, p)
        room = plus(context.base(), home.offset, p)
        before.append(f"(memory.copy {room} {aside} ({p}.const {home.size}))")
        spelled[at] = room
    if context.frame:
        before.append(f"(global.set {SP} (local.get {BASE}))")
    if isinstance(expr, lir.CallIndirect):
        expr = replace(expr, index=held[-1])
    return (*before, call(expr, "return_call", tuple(passed), context, tuple(spelled)))


def call(
    expr: lir.Call | lir.CallIndirect,
    how: str,
    arguments: tuple[lir.Expr, ...],
    context: Context,
    given: tuple[str, ...] | None = None,
) -> str:
    """A call instruction; a call through the table spells its type in line.
    `given` are the arguments already spelled, when the caller changed some."""
    spelled = operands(arguments, context) if given is None else " ".join(given)
    if isinstance(expr, lir.Call):
        return f"({how} {ident(expr.function)} {spelled})"
    taken = " ".join(
        f"(param {value_type(a.type)})"
        for a in arguments
        if not isinstance(a.type, lir.Empty)
    )
    returned = "" if expr.into is not None else result(expr.type)
    index = operand(expr.index, context)
    return f"({how}_indirect {taken}{returned} {spelled} {index})"


def discard(expr: lir.Expr, context: Context) -> tuple[str, ...]:
    """Run an expression for its effects alone."""
    if isinstance(expr.type, lir.Empty):
        return sequence(expr, False, context)
    return (f"(drop {operand(expr, context)})",)


def operand(expr: lir.Expr, context: Context) -> str:
    """One folded instruction, as an operand must be."""
    instructions = sequence(expr, False, context)
    if len(instructions) == 1:
        return instructions[0]
    if not instructions:
        return "(nop)"
    return f"(block{result(expr.type)}\n{indent(instructions)})"


def instruction(expr: lir.Expr, tail: bool, context: Context) -> str:
    p = context.pointer
    match expr:
        case lir.Const(type=type_, value=value):
            return f"({type_.valtype}.const {value})"
        case lir.Nothing():
            return "(nop)"
        case lir.Local(type=lir.Empty()):
            return "(nop)"
        case lir.Local(name=name):
            return f"(local.get {ident(name)})"
        case lir.If(condition=condition, then=then, otherwise=otherwise):
            return (
                f"(if{result(expr.type)} {operand(condition, context)}\n"
                f"  (then\n{indent(sequence(then, tail, context), 2)})\n"
                f"  (else\n{indent(sequence(otherwise, tail, context), 2)}))"
            )
        case lir.Builtin(template=template, operands=values):
            return template.format(*(operand(v, context) for v in values))
        case lir.Call() | lir.CallIndirect():
            how = "return_call" if tail else "call"
            return call(expr, how, expr.arguments, context)
        case lir.FunctionIndex(index=index):
            return f"(i32.const {index})"
        case lir.Load(address=address, offset=offset):
            return f"({load(expr)}{at(offset)} {operand(address, context)})"
        case lir.Store(address=address, offset=offset, value=value, width=width):
            assert isinstance(value.type, lir.Scalar)
            valtype = value.type.valtype
            narrow = str(width) if valtype == "i32" and width < 32 else ""
            return (
                f"({valtype}.store{narrow}{at(offset)}"
                f" {operand(address, context)} {operand(value, context)})"
            )
        case lir.Copy(target=target, source=source, size=size):
            return (
                f"(memory.copy {operand(target, context)} {operand(source, context)}"
                f" ({p}.const {size}))"
            )
        case lir.Frame(offset=offset):
            return plus(f"(local.get {BASE})", offset, p)
        case lir.Unreachable():
            return "(unreachable)"
        case lir.Let() | lir.Seq():
            return operand(expr, context)


def load(expr: lir.Load) -> str:
    valtype = expr.type.valtype
    if valtype == "i32" and expr.width < 32:
        return f"i32.load{expr.width}_{'s' if expr.signed else 'u'}"
    return f"{valtype}.load"


def at(offset: int) -> str:
    return f" offset={offset}" if offset else ""


def plus(address: str, offset: int, pointer: lir.ValType) -> str:
    return (
        f"({pointer}.add {address} ({pointer}.const {offset}))" if offset else address
    )


def lets(expr: lir.Expr) -> Iterator[tuple[str, lir.Type]]:
    """Every local a body binds, with its type."""
    if isinstance(expr, lir.Let):
        yield expr.name, expr.value.type
    for child in children(expr):
        yield from lets(child)


def children(expr: lir.Expr) -> tuple[lir.Expr, ...]:
    """The expressions directly inside one."""
    found: list[lir.Expr] = []
    for f in dataclasses.fields(expr):
        value = cast(object, getattr(expr, f.name))
        if isinstance(value, lir.EXPRESSIONS):
            found.append(value)
        elif isinstance(value, tuple):
            items = cast(tuple[object, ...], value)
            found.extend(i for i in items if isinstance(i, lir.EXPRESSIONS))
    return tuple(found)


#
# Spelling
#


def value_type(type_: lir.Type) -> str:
    match type_:
        case lir.Scalar(valtype=valtype):
            return valtype
        case lir.Empty():
            raise AssertionError("a value of size zero has no Wasm type")


def ident(name: str) -> str:
    """A quoted identifier, so names can read as source spells them."""
    return f'$"{name}"'


def quote(text: str | bytes) -> str:
    # WAT strings use byte escapes, not JSON's Unicode escapes.
    content = text.encode() if isinstance(text, str) else text
    return (
        '"'
        + "".join(
            chr(b) if 32 <= b < 127 and b not in (34, 92) else f"\\{b:02x}"
            for b in content
        )
        + '"'
    )


def operands(exprs: tuple[lir.Expr, ...], context: Context) -> str:
    return " ".join(operand(e, context) for e in exprs)


def indent(lines: tuple[str, ...], depth: int = 1) -> str:
    prefix = "  " * depth
    return "\n".join(prefix + line.replace("\n", "\n" + prefix) for line in lines)


def align(value: int, to: int) -> int:
    return (value + to - 1) // to * to
