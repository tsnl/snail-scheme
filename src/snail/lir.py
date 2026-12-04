"""The lowered program: Wasm-shaped functions over expression trees.

Every source construct is gone. A value is a Wasm scalar, or it is bytes in
the one linear memory and the program handles its address, which is a scalar
too. Generic methods are specialized, methods are functions, and operators are
instructions. Control flow stays structured, as it was in source and as Wasm
wants it, so a function body is one expression. A `let` binds a local in its
body alone and names it by its binding site, which reads well but is not
unique: `f(1)(2)` binds one name for each call.

Memory a call keeps on the stack is its frame: `Frame(offset)` is an address
in it. doc/linear-memory.md describes the layout and the calls.
"""

import dataclasses
from collections.abc import Callable
from dataclasses import dataclass
from typing import Literal, cast

__all__ = [
    "Assign",
    "Builtin",
    "Call",
    "CallIndirect",
    "Const",
    "Copy",
    "Data",
    "Empty",
    "Expr",
    "Frame",
    "Function",
    "FunctionIndex",
    "Home",
    "If",
    "Let",
    "Load",
    "Local",
    "Module",
    "Nothing",
    "Scalar",
    "Seq",
    "Store",
    "Type",
    "Unreachable",
    "ValType",
    "Width",
    "format_lir",
    "map_children",
]


#
# Public API
#


def format_lir(module: Module) -> str:
    data = (f"data {d.address} = {d.content!r}" for d in module.data)
    functions = map(format_function, module.functions)
    return "\n\n".join((*data, *functions)) + "\n"


def map_children(expr: Expr, change: Callable[[Expr], Expr]) -> Expr:
    """The expression, with each expression directly inside it changed."""
    changes: dict[str, object] = {}
    for f in dataclasses.fields(expr):
        value = cast(object, getattr(expr, f.name))
        if isinstance(value, EXPRESSIONS):
            changes[f.name] = change(value)
        elif isinstance(value, tuple):
            items = cast(tuple[object, ...], value)
            changes[f.name] = tuple(
                change(i) if isinstance(i, EXPRESSIONS) else i for i in items
            )
    return dataclasses.replace(expr, **changes)


@dataclass(frozen=True)
class Module:
    """A program: its functions, the bytes its memory starts with, and the
    functions a closure can name by index, in index order.

    `pointer` is the type of an address: i32 on wasm32, i64 on wasm64. The
    stack and then the heap follow `data_end`.
    """

    functions: tuple[Function, ...]
    data: tuple[Data, ...]
    table: tuple[str, ...]
    pointer: ValType
    data_end: int


@dataclass(frozen=True)
class Data:
    """Bytes at an address the module's memory starts with."""

    address: int
    content: bytes


@dataclass(frozen=True)
class Function:
    """A function with a body, or an import when it has a link name instead.

    An exported function is visible to the host under its export name. `frame`
    is how many bytes of stack a call keeps: its memory parameters, which the
    caller put there, then its own slots.
    """

    name: str
    parameters: tuple[Local, ...]
    result: Type
    body: Expr | None
    link_name: str | None = None
    export: str | None = None
    frame: int = 0


#
# Types
#


type ValType = Literal["i32", "i64", "f32", "f64"]

# How many bits a value takes in memory, which for a narrow integer is fewer
# than the i32 that holds it in a local.
type Width = Literal[8, 16, 32, 64]


@dataclass(frozen=True)
class Scalar:
    valtype: ValType


@dataclass(frozen=True)
class Empty:
    """The representation of a type of size zero: nothing at all.

    A value of it is never stored, passed or returned, but the expression
    that makes it still runs.
    """


type Type = Scalar | Empty


#
# Expressions
#


@dataclass(frozen=True)
class Const:
    type: Scalar
    value: int | float


@dataclass(frozen=True)
class Nothing:
    """The value of a type of size zero, such as `()`."""

    @property
    def type(self) -> Type:
        return Empty()


@dataclass(frozen=True)
class Local:
    name: str
    type: Type


@dataclass(frozen=True)
class Let:
    name: str
    value: Expr
    body: Expr

    @property
    def type(self) -> Type:
        return self.body.type


@dataclass(frozen=True)
class Assign:
    """Change a local a `Let` bound. Reuse alone does this: it empties the
    local that holds a block once the block is taken."""

    name: str
    value: Expr

    @property
    def type(self) -> Type:
        return Empty()


@dataclass(frozen=True)
class Seq:
    """Evaluate first for its effects, then answer then."""

    first: Expr
    then: Expr

    @property
    def type(self) -> Type:
        return self.then.type


@dataclass(frozen=True)
class If:
    condition: Expr
    then: Expr
    otherwise: Expr

    @property
    def type(self) -> Type:
        return self.then.type


@dataclass(frozen=True)
class Builtin:
    """A primitive instruction template with `{0}`, `{1}` for its operands."""

    template: str
    operands: tuple[Expr, ...]
    type: Type


@dataclass(frozen=True)
class Call:
    """Call a function by name.

    With `into`, the function writes a memory result at that address, which it
    takes as its last argument, and the call's value is that address. `homes`
    says which arguments are the addresses of memory values, which a tail call
    has to move out of the frame it gives up.
    """

    function: str
    arguments: tuple[Expr, ...]
    type: Type
    into: Expr | None = None
    homes: tuple[Home, ...] = ()


@dataclass(frozen=True)
class CallIndirect:
    """Call the function at an index of the table, as a closure's code is."""

    index: Expr
    arguments: tuple[Expr, ...]
    type: Type
    into: Expr | None = None
    homes: tuple[Home, ...] = ()


@dataclass(frozen=True)
class Home:
    """A memory argument of a call: which argument is its address, and the
    room the callee's frame keeps for a value of its size, at an offset from
    the frame's start. A call passes the address of the value where it is. A
    tail call cannot, for a value in the frame it gives up: it moves the value
    into the room and passes that. `kept` says the argument is this function's
    own parameter for the same room: it is in an older frame, or in that very
    room, so it stays."""

    argument: int
    offset: int
    size: int
    kept: bool = False


@dataclass(frozen=True)
class FunctionIndex:
    """A function's index in the table, which names it in memory."""

    function: str
    index: int

    @property
    def type(self) -> Type:
        return Scalar("i32")


@dataclass(frozen=True)
class Load:
    """Read a scalar at an address plus a constant offset."""

    type: Scalar
    address: Expr
    offset: int
    width: Width
    signed: bool = False


@dataclass(frozen=True)
class Store:
    """Write a scalar at an address plus a constant offset."""

    address: Expr
    offset: int
    value: Expr
    width: Width

    @property
    def type(self) -> Type:
        return Empty()


@dataclass(frozen=True)
class Copy:
    """Copy `size` bytes from one address to another."""

    target: Expr
    source: Expr
    size: int

    @property
    def type(self) -> Type:
        return Empty()


@dataclass(frozen=True)
class Frame:
    """An address in the current call's frame."""

    offset: int
    type: Scalar


@dataclass(frozen=True)
class Unreachable:
    """A trap, where checking proved control cannot arrive."""

    type: Type


type Expr = (
    Const
    | Nothing
    | Local
    | Let
    | Assign
    | Seq
    | If
    | Builtin
    | Call
    | CallIndirect
    | FunctionIndex
    | Load
    | Store
    | Copy
    | Frame
    | Unreachable
)

EXPRESSIONS = (
    Const,
    Nothing,
    Local,
    Let,
    Assign,
    Seq,
    If,
    Builtin,
    Call,
    CallIndirect,
    FunctionIndex,
    Load,
    Store,
    Copy,
    Frame,
    Unreachable,
)


#
# Readable formatting
#


def format_function(function: Function) -> str:
    parameters = ", ".join(
        f"{p.name}: {format_type(p.type)}" for p in function.parameters
    )
    signature = f"{function.name}({parameters}) -> {format_type(function.result)}"
    if function.link_name is not None:
        return f"extern {signature} from {function.link_name!r}"
    assert function.body is not None
    frame = f" frame {function.frame}" if function.frame else ""
    return f"func {signature}{frame} =\n  {format_expr(function.body, '  ')}"


def format_type(type_: Type) -> str:
    match type_:
        case Scalar(valtype=valtype):
            return valtype
        case Empty():
            return "empty"


def format_expr(expr: Expr, indent: str) -> str:
    """One line per binding or branch; everything else nests in parentheses."""
    inner = indent + "  "
    match expr:
        case Const(value=value):
            return str(value)
        case Nothing():
            return "()"
        case Local(name=name):
            return name
        case Let(name=name, value=value, body=body):
            value_ = format_expr(value, inner)
            return f"let {name} = {value_} in\n{indent}{format_expr(body, indent)}"
        case Assign(name=name, value=value):
            return f"({name} := {format_expr(value, inner)})"
        case Seq(first=first, then=then):
            return f"{format_expr(first, indent)};\n{indent}{format_expr(then, indent)}"
        case If(condition=condition, then=then, otherwise=otherwise):
            return (
                f"if {format_expr(condition, inner)}\n"
                f"{inner}then {format_expr(then, inner + '  ')}\n"
                f"{inner}else {format_expr(otherwise, inner + '  ')}"
            )
        case Builtin(template=template, operands=operands):
            return template.format(*(format_expr(o, inner) for o in operands))
        case Call(function=function, arguments=arguments, into=into):
            target = f" into {format_expr(into, inner)}" if into else ""
            return f"(call {function} {format_list(arguments, inner)}{target})"
        case CallIndirect(index=index, arguments=arguments, into=into):
            target = f" into {format_expr(into, inner)}" if into else ""
            index_ = format_expr(index, inner)
            return f"(call_indirect {index_} {format_list(arguments, inner)}{target})"
        case FunctionIndex(function=function):
            return f"(index {function})"
        case Load(address=address, offset=offset, width=width):
            return f"(load{width} {format_expr(address, inner)} +{offset})"
        case Store(address=address, offset=offset, value=value, width=width):
            address_, value_ = format_expr(address, inner), format_expr(value, inner)
            return f"(store{width} {address_} +{offset} {value_})"
        case Copy(target=target, source=source, size=size):
            target_, source_ = format_expr(target, inner), format_expr(source, inner)
            return f"(copy {target_} {source_} {size})"
        case Frame(offset=offset):
            return f"frame+{offset}"
        case Unreachable():
            return "unreachable"


def format_list(exprs: tuple[Expr, ...], indent: str) -> str:
    return " ".join(format_expr(e, indent) for e in exprs)
