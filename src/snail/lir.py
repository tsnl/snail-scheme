"""The lowered program: Wasm-shaped functions over expression trees.

Every source construct is gone. Types are Wasm representations, generic methods
are specialized, operators are instructions, and interface calls are loads from a
vtable. Control flow stays structured, as it was in source and as Wasm wants it,
so a function body is one expression and a local is named by its binding site.
"""

from dataclasses import dataclass
from typing import Literal

__all__ = [
    "Array",
    "Builtin",
    "Call",
    "CallRef",
    "Cast",
    "Const",
    "Expr",
    "Func",
    "Function",
    "Get",
    "Global",
    "If",
    "Index",
    "Layout",
    "Let",
    "Local",
    "Module",
    "New",
    "NewArray",
    "Object",
    "Ref",
    "Scalar",
    "Seq",
    "Signature",
    "Struct",
    "Test",
    "Type",
    "ValType",
    "Vtable",
    "format_lir",
]


#
# Public API
#


def format_lir(module: Module) -> str:
    return (
        "\n\n".join(
            (
                *map(format_layout, module.layouts),
                *map(format_vtable, module.vtables),
                *map(format_function, module.functions),
            )
        )
        + "\n"
    )


@dataclass(frozen=True)
class Module:
    layouts: tuple[Layout, ...]
    vtables: tuple[Vtable, ...]
    functions: tuple[Function, ...]
    entry: str


@dataclass(frozen=True)
class Function:
    """A function with a body, or an import when it has a link name instead.

    A function stored in a vtable declares the slot's signature as its type.
    """

    name: str
    parameters: tuple[Local, ...]
    result: Type
    body: Expr | None
    link_name: str | None = None
    signature: str | None = None


@dataclass(frozen=True)
class Vtable:
    """A global holding one struct's implementations of one interface's methods."""

    name: str
    layout: str
    functions: tuple[str, ...]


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
class Object:
    """Any struct or array, as an interface value holds it (Wasm's eqref)."""


@dataclass(frozen=True)
class Func:
    """A reference to a function of the named signature."""

    signature: str


type Type = Scalar | Ref | Object | Func


@dataclass(frozen=True)
class Struct:
    name: str
    fields: tuple[Type, ...]


@dataclass(frozen=True)
class Array:
    """An immutable array; UInt8 elements pack into bytes."""

    name: str
    element: Type
    packed: bool = False


@dataclass(frozen=True)
class Signature:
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
    signature: str
    callee: Expr
    arguments: tuple[Expr, ...]
    type: Type


@dataclass(frozen=True)
class New:
    layout: str
    operands: tuple[Expr, ...]

    @property
    def type(self) -> Type:
        return Ref(self.layout)


@dataclass(frozen=True)
class NewArray:
    layout: str
    elements: tuple[Expr, ...]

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
class Global:
    name: str
    type: Type


@dataclass(frozen=True)
class Test:
    """Whether an object is an instance of the named struct."""

    layout: str
    value: Expr

    @property
    def type(self) -> Type:
        return Scalar("i32")


@dataclass(frozen=True)
class Cast:
    layout: str
    value: Expr

    @property
    def type(self) -> Type:
        return Ref(self.layout)


type Expr = (
    Const
    | Local
    | Let
    | Seq
    | If
    | Builtin
    | Call
    | CallRef
    | New
    | NewArray
    | Get
    | Index
    | Global
    | Test
    | Cast
)


#
# Readable formatting
#


def format_layout(layout: Layout) -> str:
    match layout:
        case Struct(name=name, fields=fields):
            return f"struct {name} {{ {', '.join(map(format_type, fields))} }}"
        case Array(name=name, element=element, packed=packed):
            return f"array {name} {{ {'i8' if packed else format_type(element)} }}"
        case Signature(name=name, parameters=parameters, result=result):
            spelled = ", ".join(map(format_type, parameters))
            return f"signature {name} ({spelled}) -> {format_type(result)}"


def format_vtable(vtable: Vtable) -> str:
    return f"vtable {vtable.name}: {vtable.layout} {{ {', '.join(vtable.functions)} }}"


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
        case Object():
            return "object"
        case Func(signature=signature):
            return f"func %{signature}"


def format_expr(expr: Expr, indent: str) -> str:
    """One line per binding or branch; everything else nests in parentheses."""
    inner = indent + "  "
    match expr:
        case Const(value=value):
            return str(value)
        case Local(name=name):
            return name
        case Let(name=name, value=value, body=body):
            return f"let {name} = {format_expr(value, inner)} in\n{indent}{format_expr(body, indent)}"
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
            return f"(call_ref {format_expr(callee, inner)} {format_list(arguments, inner)})"
        case New(layout=layout, operands=operands):
            return f"(new {layout} {format_list(operands, inner)})"
        case NewArray(layout=layout, elements=elements):
            return f"(new_array {layout} {format_list(elements, inner)})"
        case Get(index=index, receiver=receiver):
            return f"{format_expr(receiver, inner)}.{index}"
        case Index(receiver=receiver, index=index):
            return f"{format_expr(receiver, inner)}[{format_expr(index, inner)}]"
        case Global(name=name):
            return name
        case Test(layout=layout, value=value):
            return f"(test {layout} {format_expr(value, inner)})"
        case Cast(layout=layout, value=value):
            return f"(cast {layout} {format_expr(value, inner)})"


def format_list(exprs: tuple[Expr, ...], indent: str) -> str:
    return " ".join(format_expr(e, indent) for e in exprs)
