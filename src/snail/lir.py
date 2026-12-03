"""The lowered program: Wasm-shaped functions over expression trees.

Every source construct is gone. Types are Wasm representations, generic methods
are specialized, methods are functions, and operators are instructions. Control
flow stays structured, as it was in source and as Wasm wants it, so a function
body is one expression. A `let` binds a local in its body alone and names it by
its binding site, which reads well but is not unique: `f(1)(2)` binds one name
for each call.
"""

import dataclasses
from collections.abc import Callable
from dataclasses import dataclass
from typing import Literal, cast

__all__ = [
    "Array",
    "Builtin",
    "Call",
    "CallRef",
    "Cast",
    "Const",
    "Data",
    "Empty",
    "Expr",
    "Func",
    "Function",
    "Get",
    "If",
    "Index",
    "Layout",
    "Let",
    "Local",
    "Module",
    "New",
    "NewArray",
    "NewData",
    "Nothing",
    "Ref",
    "RefFunc",
    "Scalar",
    "Seq",
    "Signature",
    "Struct",
    "Type",
    "Unreachable",
    "ValType",
    "format_lir",
    "map_children",
]


#
# Public API
#


def format_lir(module: Module) -> str:
    layouts = map(format_layout, module.layouts)
    data = (f"data {d.name} = {d.content!r}" for d in module.data)
    functions = map(format_function, module.functions)
    return "\n\n".join((*layouts, *data, *functions)) + "\n"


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
    layouts: tuple[Layout, ...]
    functions: tuple[Function, ...]
    data: tuple[Data, ...] = ()


@dataclass(frozen=True)
class Data:
    """Bytes the module carries, for the text literals that copy them."""

    name: str
    content: bytes


@dataclass(frozen=True)
class Function:
    """A function with a body, or an import when it has a link name instead.

    An exported function is visible to the host under its export name. A
    closure's code declares its signature, so a reference to it has that type.
    """

    name: str
    parameters: tuple[Local, ...]
    result: Type
    body: Expr | None
    link_name: str | None = None
    export: str | None = None
    signature: str | None = None


#
# Types and layouts
#


type ValType = Literal["i32", "i64", "f32", "f64"]


@dataclass(frozen=True)
class Scalar:
    valtype: ValType


@dataclass(frozen=True)
class Ref:
    """A nullable reference to the named layout."""

    layout: str


@dataclass(frozen=True)
class Empty:
    """The representation of a type of size zero: nothing at all.

    A value of it is never stored, passed or returned, but the expression
    that makes it still runs.
    """


@dataclass(frozen=True)
class Func:
    """A reference to a function of the named signature."""

    signature: str


type Type = Scalar | Ref | Func | Empty


@dataclass(frozen=True)
class Struct:
    """A struct, final unless open; a case of an enum names the enum as parent."""

    name: str
    fields: tuple[Type, ...]
    parent: str | None = None
    open: bool = False


@dataclass(frozen=True)
class Array:
    """An array; UInt8 elements pack into bytes.

    Source cannot write to an array. Only builtins write, and only to an array
    they have just made, so only a writable array is spelled mutable.
    """

    name: str
    element: Type
    packed: bool = False
    writable: bool = False


@dataclass(frozen=True)
class Signature:
    """A function type, for the code a closure holds."""

    name: str
    parameters: tuple[Type, ...]
    result: Type


type Layout = Struct | Array | Signature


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
    function: str
    arguments: tuple[Expr, ...]
    type: Type


@dataclass(frozen=True)
class CallRef:
    """Call the function a reference holds, such as a closure's code."""

    signature: str
    callee: Expr
    arguments: tuple[Expr, ...]
    type: Type


@dataclass(frozen=True)
class RefFunc:
    function: str
    signature: str

    @property
    def type(self) -> Type:
        return Func(self.signature)


@dataclass(frozen=True)
class New:
    """Allocate a struct; an enum's case is typed as its enum."""

    layout: str
    operands: tuple[Expr, ...]
    type: Type


@dataclass(frozen=True)
class NewArray:
    layout: str
    elements: tuple[Expr, ...]

    @property
    def type(self) -> Type:
        return Ref(self.layout)


@dataclass(frozen=True)
class NewData:
    """A new array of bytes, copied whole from the named data."""

    layout: str
    data: str
    length: int

    @property
    def type(self) -> Type:
        return Ref(self.layout)


@dataclass(frozen=True)
class Get:
    layout: str
    index: int
    receiver: Expr
    type: Type


@dataclass(frozen=True)
class Index:
    layout: str
    receiver: Expr
    index: Expr
    type: Type
    packed: bool = False


@dataclass(frozen=True)
class Cast:
    """Narrow an enum to the case its tag says it is."""

    layout: str
    value: Expr

    @property
    def type(self) -> Type:
        return Ref(self.layout)


@dataclass(frozen=True)
class Unreachable:
    """A trap, where checking proved control cannot arrive."""

    type: Type


type Expr = (
    Const
    | Nothing
    | Local
    | Let
    | Seq
    | If
    | Builtin
    | Call
    | CallRef
    | RefFunc
    | New
    | NewArray
    | NewData
    | Get
    | Index
    | Cast
    | Unreachable
)

EXPRESSIONS = (
    Const,
    Nothing,
    Local,
    Let,
    Seq,
    If,
    Builtin,
    Call,
    CallRef,
    RefFunc,
    New,
    NewArray,
    NewData,
    Get,
    Index,
    Cast,
    Unreachable,
)


#
# Readable formatting
#


def format_layout(layout: Layout) -> str:
    match layout:
        case Struct(name=name, fields=fields, parent=parent):
            extends = f" <: {parent}" if parent else ""
            return f"struct {name}{extends} {{ {', '.join(map(format_type, fields))} }}"
        case Array(name=name, element=element, packed=packed, writable=writable):
            spelled = "i8" if packed else format_type(element)
            return f"array {name} {{ {'mut ' if writable else ''}{spelled} }}"
        case Signature(name=name, parameters=parameters, result=result):
            spelled = ", ".join(map(format_type, parameters))
            return f"signature {name} ({spelled}) -> {format_type(result)}"


def format_function(function: Function) -> str:
    parameters = ", ".join(
        f"{p.name}: {format_type(p.type)}" for p in function.parameters
    )
    signature = f"{function.name}({parameters}) -> {format_type(function.result)}"
    if function.link_name is not None:
        return f"extern {signature} from {function.link_name!r}"
    assert function.body is not None
    return f"func {signature} =\n  {format_expr(function.body, '  ')}"


def format_type(type_: Type) -> str:
    match type_:
        case Scalar(valtype=valtype):
            return valtype
        case Ref(layout=layout):
            return f"%{layout}"
        case Empty():
            return "empty"
        case Func(signature=signature):
            return f"func %{signature}"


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
        case Call(function=function, arguments=arguments):
            return f"(call {function} {format_list(arguments, inner)})"
        case CallRef(callee=callee, arguments=arguments):
            callee_ = format_expr(callee, inner)
            return f"(call_ref {callee_} {format_list(arguments, inner)})"
        case RefFunc(function=function):
            return f"(ref.func {function})"
        case New(layout=layout, operands=operands):
            return f"(new {layout} {format_list(operands, inner)})"
        case NewArray(layout=layout, elements=elements):
            return f"(new_array {layout} {format_list(elements, inner)})"
        case NewData(layout=layout, data=data):
            return f"(new_data {layout} {data})"
        case Get(index=index, receiver=receiver):
            return f"{format_expr(receiver, inner)}.{index}"
        case Index(receiver=receiver, index=index):
            return f"{format_expr(receiver, inner)}[{format_expr(index, inner)}]"
        case Cast(layout=layout, value=value):
            return f"(cast {layout} {format_expr(value, inner)})"
        case Unreachable():
            return "unreachable"


def format_list(exprs: tuple[Expr, ...], indent: str) -> str:
    return " ".join(format_expr(e, indent) for e in exprs)
