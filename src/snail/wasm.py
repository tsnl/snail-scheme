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

from . import config, lir

__all__ = ["STACK_BYTES", "emit"]


#
# Public API
#


# The stack's size. A call that would pass its end traps.
STACK_BYTES = 1 << 20


def emit(module: lir.Module) -> str:
    memory = Memory.of(module)
    functions = module.functions
    sections = (
        *(emit_import(f) for f in functions if f.link_name is not None),
        *memory.fields(),
        *table_fields(module.table),
        *data_fields(module),
        memory.runtime(),
        *(emit_function(f, memory) for f in functions if f.link_name is None),
    )
    return "(module\n" + "\n".join(s for s in sections if s) + ")\n"


@dataclass(frozen=True)
class Memory:
    """Where memory keeps things, from address 0: the module's data, the
    allocator's lists of free blocks, the stack, then the heap."""

    pointer: lir.ValType
    lists: int
    stack: int
    heap: int

    @staticmethod
    def of(module: lir.Module) -> Memory:
        lists = round_up(module.data_end, 16)
        stack = lists + LISTS * word_bytes(module.pointer)
        return Memory(module.pointer, lists, stack, stack + STACK_BYTES)

    def fields(self) -> tuple[str, ...]:
        p = self.pointer
        index = "i64 " if p == "i64" else ""
        return (
            f'(memory (export "memory") {index}{self.heap // PAGE + 1})',
            f"(global {SP} (mut {p}) ({p}.const {self.stack}))",
            f"(global {HEAP} (mut {p}) ({p}.const {self.heap}))",
        )

    def runtime(self) -> str:
        word = word_bytes(self.pointer)
        return (
            runtime_text()
            .replace("LISTS", str(self.lists))
            .replace("WORD", str(word))
            .replace("SHIFT", str(3 if word == 8 else 2))
            .replace("BITS", str(8 * word))
            .replace("PTR", self.pointer)
        )


def word_bytes(pointer: lir.ValType) -> int:
    return 8 if pointer == "i64" else 4


def table_fields(table: tuple[str, ...]) -> tuple[str, ...]:
    declared = f"(table {len(table)} funcref)"
    if not table:
        return (declared,)
    return declared, f"(elem (i32.const 0) func {' '.join(map(identifier, table))})"


def data_fields(module: lir.Module) -> tuple[str, ...]:
    p = module.pointer
    return tuple(
        f"(data ({p}.const {d.address}) {quoted(d.content)})" for d in module.data
    )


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


def runtime_text() -> str:
    """The runtime; with `config.SANITIZE`, the functions that count owners
    and free blocks are the ones that check."""
    if not config.SANITIZE:
        return RUNTIME
    start = RUNTIME.index('(func $"@free"')
    end = RUNTIME.index('(func $"@release.env"')
    return RUNTIME[:start] + CHECKED + RUNTIME[end:]


# What `@free`, `@retain` and `@last` are under `config.SANITIZE`. A freed
# block is filled with 0xDE over the whole of its size, marked in its first
# word, and left off the lists, so nothing is given it again.
CHECKED = """\
(func $"@free" (param $at PTR) (param $size PTR)
  (local $bytes PTR)
  (global.set $"@live" (i32.sub (global.get $"@live") (i32.const 1)))
  (local.set $bytes
    (PTR.shl (PTR.const 1)
      (PTR.shr_u (PTR.sub (call $"@list" (local.get $size)) (PTR.const LISTS)) (PTR.const SHIFT))))
  (if (PTR.eq (PTR.load (local.get $at)) (PTR.const 0x7EADBEEF)) (then (unreachable)))
  (memory.fill (local.get $at) (i32.const 0xDE) (local.get $bytes))
  (PTR.store (local.get $at) (PTR.const 0x7EADBEEF)))
(func $"@retain" (param $at PTR)
  (if (PTR.eqz (local.get $at)) (then (return)))
  (if (PTR.lt_s (PTR.load (local.get $at)) (PTR.const 0)) (then (return)))
  (if (PTR.eq (PTR.load (local.get $at)) (PTR.const 0x7EADBEEF)) (then (unreachable)))
  (PTR.store (local.get $at) (PTR.add (PTR.load (local.get $at)) (PTR.const 1))))
(func $"@last" (param $at PTR) (result i32)
  (local $count PTR)
  (if (PTR.eqz (local.get $at)) (then (return (i32.const 0))))
  (local.set $count (PTR.load (local.get $at)))
  (if (PTR.lt_s (local.get $count) (PTR.const 0)) (then (return (i32.const 0))))
  (if (PTR.eqz (local.get $count)) (then (unreachable)))
  (if (PTR.eq (local.get $count) (PTR.const 0x7EADBEEF)) (then (unreachable)))
  (local.set $count (PTR.sub (local.get $count) (PTR.const 1)))
  (PTR.store (local.get $at) (local.get $count))
  (PTR.eqz (local.get $count)))
"""


def emit_import(function: lir.Function) -> str:
    """Import an extern. A Unit result is the i32 a JS `undefined` converts to: 0."""
    assert function.link_name is not None
    return (
        f'(import "snail_runtime" {quoted(function.link_name)} '
        f"(func {identifier(function.name)} {signature(function)}))"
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


def emit_function(function: lir.Function, memory: Memory) -> str:
    assert function.body is not None
    context = Context(memory.pointer, memory.heap, function.frame)
    scoped = Renaming({p.name for p in function.parameters}).rename(function.body, {})
    body = instructions_for(scoped, True, context)
    if function.frame:
        body = (*enter_frame(context), *body, *leave_frame(function.result))
    locals_ = {
        **{n: t for n, t in bound_locals(scoped) if not isinstance(t, lir.Empty)},
        **dict(context.temporaries),
        **frame_locals(function, memory.pointer),
    }
    spelled = "".join(
        f"\n  (local {identifier(n)} {value_type(t)})" for n, t in locals_.items()
    )
    export = f" (export {quoted(function.export)})" if function.export else ""
    return (
        f"(func {identifier(function.name)}{export} {signature(function)}{spelled}\n"
        f"{indented(body)})"
    )


def enter_frame(context: Context) -> tuple[str, ...]:
    """Take a frame from the stack; a call that would pass its end traps."""
    p = context.pointer
    return (
        f"(local.set {BASE} (global.get {SP}))",
        f"(global.set {SP} ({p}.add (local.get {BASE}) ({p}.const {context.frame})))",
        f"(if ({p}.gt_u (global.get {SP}) ({p}.const {context.limit}))"
        " (then (unreachable)))",
    )


def leave_frame(result: lir.Type) -> tuple[str, ...]:
    """Give the frame back, keeping the result that is on Wasm's stack."""
    leave = f"(global.set {SP} (local.get {BASE}))"
    if isinstance(result, lir.Empty):
        return (leave,)
    return '(local.set $"@result")', leave, '(local.get $"@result")'


def frame_locals(function: lir.Function, pointer: lir.ValType) -> dict[str, lir.Type]:
    if not function.frame:
        return {}
    if isinstance(function.result, lir.Empty):
        return {"@base": lir.Scalar(pointer)}
    return {"@base": lir.Scalar(pointer), "@result": function.result}


@dataclass
class Renaming:
    """Name each `let` apart from every other binding in its function.

    A `let` binds its name in its body alone, so one function may bind a name
    twice, even at two types: `f(1)(2)` binds `closure@1:1` for each call. The
    first binding of a name keeps it; a later one is numbered.
    """

    taken: set[str]

    def fresh(self, name: str) -> str:
        count, candidate = 1, name
        while candidate in self.taken:
            count += 1
            candidate = f"{name}#{count}"
        self.taken.add(candidate)
        return candidate

    def rename(self, expr: lir.Expr, names: Mapping[str, str]) -> lir.Expr:
        match expr:
            case lir.Local(name=name):
                return replace(expr, name=names.get(name, name))
            case lir.Let(name=name, value=value, body=inner):
                value = self.rename(value, names)
                bound = self.fresh(name)
                inside = self.rename(inner, {**names, name: bound})
                return lir.Let(bound, value, inside)
            case _:
                return lir.map_children(expr, lambda e: self.rename(e, names))


def signature(function: lir.Function) -> str:
    parameters = " ".join(
        f"(param {identifier(p.name)} {value_type(p.type)})"
        for p in function.parameters
        if not isinstance(p.type, lir.Empty)
    )
    return f"{parameters}{result_clause(function.result)}"


def result_clause(type_: lir.Type) -> str:
    """A result clause; a type of size zero has none."""
    return "" if isinstance(type_, lir.Empty) else f" (result {value_type(type_)})"


#
# Expressions
#


def instructions_for(expr: lir.Expr, tail: bool, context: Context) -> tuple[str, ...]:
    """Instructions that leave the expression's value on the stack.

    A value of size zero leaves nothing, but what computes it still runs.
    """
    match expr:
        case lir.Let(value=value, body=body) if isinstance(value.type, lir.Empty):
            return (
                *instructions_for(value, False, context),
                *instructions_for(body, tail, context),
            )
        case lir.Let(name=name, value=value, body=body):
            return (
                f"(local.set {identifier(name)} {operand(value, context)})",
                *instructions_for(body, tail, context),
            )
        case lir.Seq(first=first, then=then):
            return (
                *run_for_effects(first, context),
                *instructions_for(then, tail, context),
            )
        case lir.Call(into=into) | lir.CallIndirect(into=into) if into is not None:
            # The callee writes its result at `into`, which is the call's value.
            made = call_instruction(expr, "call", (*expr.arguments, into), context)
            return (made, *instructions_for(into, False, context))
        case lir.Call() | lir.CallIndirect() if tail and (context.frame or expr.homes):
            return tail_call(expr, context)
        case _:
            return (one_instruction(expr, tail, context),)


def tail_call(expr: lir.Call | lir.CallIndirect, context: Context) -> tuple[str, ...]:
    """Give up the frame, then `return_call`.

    Arguments are computed first, while the frame they may read is whole. A
    memory argument is the address of a value that may be in this frame, so
    each is copied past the frame, and from there down into the room the
    callee's frame keeps for it, whose address is passed instead. An argument
    that is this function's own parameter for the same room stays where it is.
    """
    before, held = held_operands(expr, context)
    passed = held[:-1] if isinstance(expr, lir.CallIndirect) else held
    moves, spelled = moved_to_homes(expr, passed, context)
    leave = (f"(global.set {SP} (local.get {BASE}))",) if context.frame else ()
    if isinstance(expr, lir.CallIndirect):
        expr = replace(expr, index=held[-1])
    made = call_instruction(expr, "return_call", passed, context, spelled)
    return (*before, *moves, *leave, made)


def held_operands(
    expr: lir.Call | lir.CallIndirect, context: Context
) -> tuple[tuple[str, ...], tuple[lir.Expr, ...]]:
    """A call's arguments, and the index of one through the table, each
    computed into a local unless nothing could change it: what computes them,
    and what then reads them. One of size zero is only computed."""
    index = (expr.index,) if isinstance(expr, lir.CallIndirect) else ()
    before: list[str] = []
    held: list[lir.Expr] = []
    for argument in (*expr.arguments, *index):
        if isinstance(argument.type, lir.Empty):
            before.extend(run_for_effects(argument, context))
        elif isinstance(argument, lir.Local | lir.Const):
            held.append(argument)
        else:
            name = context.temporary(argument.type)
            before.append(
                f"(local.set {identifier(name)} {operand(argument, context)})"
            )
            held.append(lir.Local(name, argument.type))
    return tuple(before), tuple(held)


def moved_to_homes(
    expr: lir.Call | lir.CallIndirect, passed: tuple[lir.Expr, ...], context: Context
) -> tuple[tuple[str, ...], tuple[str, ...]]:
    """Move each memory argument to its home in the callee's frame: the
    copies, and the arguments as they are then passed. Every one is copied
    out past the frame before any is copied down, so none is overwritten
    before it is read."""
    p = context.pointer
    spelled = tuple(operand(a, context) for a in passed)
    stored = [i for i, a in enumerate(expr.arguments) if not is_empty(a)]
    moving = tuple((stored.index(h.argument), h) for h in expr.homes if not h.kept)
    aside = {at: address_plus(context.top(), home.offset, p) for at, home in moving}
    rooms = {at: address_plus(context.base(), home.offset, p) for at, home in moving}
    out = tuple(
        f"(memory.copy {aside[at]} {spelled[at]} ({p}.const {home.size}))"
        for at, home in moving
    )
    down = tuple(
        f"(memory.copy {rooms[at]} {aside[at]} ({p}.const {home.size}))"
        for at, home in moving
    )
    return (*out, *down), tuple(rooms.get(i, s) for i, s in enumerate(spelled))


def is_empty(expr: lir.Expr) -> bool:
    return isinstance(expr.type, lir.Empty)


def call_instruction(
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
        return f"({how} {identifier(expr.function)} {spelled})"
    taken = " ".join(
        f"(param {value_type(a.type)})"
        for a in arguments
        if not isinstance(a.type, lir.Empty)
    )
    returned = "" if expr.into is not None else result_clause(expr.type)
    index = operand(expr.index, context)
    return f"({how}_indirect {taken}{returned} {spelled} {index})"


def run_for_effects(expr: lir.Expr, context: Context) -> tuple[str, ...]:
    """Run an expression for its effects alone."""
    if isinstance(expr.type, lir.Empty):
        return instructions_for(expr, False, context)
    return (f"(drop {operand(expr, context)})",)


def operand(expr: lir.Expr, context: Context) -> str:
    """One folded instruction, as an operand must be."""
    instructions = instructions_for(expr, False, context)
    if len(instructions) == 1:
        return instructions[0]
    if not instructions:
        return "(nop)"
    return f"(block{result_clause(expr.type)}\n{indented(instructions)})"


def one_instruction(expr: lir.Expr, tail: bool, context: Context) -> str:
    p = context.pointer
    match expr:
        case lir.Const(type=type_, value=value):
            return f"({type_.valtype}.const {value})"
        case lir.Nothing():
            return "(nop)"
        case lir.Local(type=lir.Empty()):
            return "(nop)"
        case lir.Local(name=name):
            return f"(local.get {identifier(name)})"
        case lir.If():
            return if_instruction(expr, tail, context)
        case lir.Builtin(template=template, operands=values):
            return template.format(*(operand(v, context) for v in values))
        case lir.Call() | lir.CallIndirect():
            how = "return_call" if tail else "call"
            return call_instruction(expr, how, expr.arguments, context)
        case lir.FunctionIndex(index=index):
            return f"(i32.const {index})"
        case lir.Load(address=address, offset=offset):
            return f"({load_opcode(expr)}{offset_clause(offset)} {operand(address, context)})"
        case lir.Store():
            return store_instruction(expr, context)
        case lir.Copy(target=target, source=source, size=size):
            to, from_ = operand(target, context), operand(source, context)
            return f"(memory.copy {to} {from_} ({p}.const {size}))"
        case lir.Frame(offset=offset):
            return address_plus(f"(local.get {BASE})", offset, p)
        case lir.Unreachable():
            return "(unreachable)"
        case lir.Let() | lir.Seq():
            return operand(expr, context)


def if_instruction(expr: lir.If, tail: bool, context: Context) -> str:
    then = indented(instructions_for(expr.then, tail, context), 2)
    otherwise = indented(instructions_for(expr.otherwise, tail, context), 2)
    return (
        f"(if{result_clause(expr.type)} {operand(expr.condition, context)}\n"
        f"  (then\n{then})\n"
        f"  (else\n{otherwise}))"
    )


def store_instruction(expr: lir.Store, context: Context) -> str:
    assert isinstance(expr.value.type, lir.Scalar)
    valtype = expr.value.type.valtype
    narrow = str(expr.width) if valtype == "i32" and expr.width < 32 else ""
    address, value = operand(expr.address, context), operand(expr.value, context)
    return f"({valtype}.store{narrow}{offset_clause(expr.offset)} {address} {value})"


def load_opcode(expr: lir.Load) -> str:
    valtype = expr.type.valtype
    if valtype == "i32" and expr.width < 32:
        return f"i32.load{expr.width}_{'s' if expr.signed else 'u'}"
    return f"{valtype}.load"


def offset_clause(offset: int) -> str:
    return f" offset={offset}" if offset else ""


def address_plus(address: str, offset: int, pointer: lir.ValType) -> str:
    return (
        f"({pointer}.add {address} ({pointer}.const {offset}))" if offset else address
    )


def bound_locals(expr: lir.Expr) -> Iterator[tuple[str, lir.Type]]:
    """Every local a body binds, with its type."""
    if isinstance(expr, lir.Let):
        yield expr.name, expr.value.type
    for child in subexpressions(expr):
        yield from bound_locals(child)


def subexpressions(expr: lir.Expr) -> tuple[lir.Expr, ...]:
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


def identifier(name: str) -> str:
    """A quoted identifier, so names can read as source spells them."""
    return f'$"{name}"'


def quoted(text: str | bytes) -> str:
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


def indented(lines: tuple[str, ...], depth: int = 1) -> str:
    prefix = "  " * depth
    return "\n".join(prefix + line.replace("\n", "\n" + prefix) for line in lines)


def round_up(value: int, to: int) -> int:
    return (value + to - 1) // to * to
