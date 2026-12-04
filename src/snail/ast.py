"""Immutable syntax nodes for Snail.

Grammar list wrappers become tuples, identifiers become strings, and literal
values are decoded. Parentheses are retained; an empty pair represents unit.
All nodes carry their own source location. No parsing or type checking lives here.
Precedence levels of the grammar are not classes here: an operand is any Expr.
"""

from dataclasses import dataclass
from typing import Literal

from . import vocab
from .source import Loc

__all__ = [
    "ArrayExpr",
    "ArrayType",
    "BaseNode",
    "BinaryExpr",
    "BindPattern",
    "BoolExpr",
    "BoxType",
    "CallExpr",
    "CaseExpr",
    "CasePattern",
    "Const",
    "Constant",
    "ConstructionExpr",
    "ConversionExpr",
    "Def",
    "DerefExpr",
    "DotExpr",
    "Enum",
    "EnumCase",
    "Export",
    "Expr",
    "Field",
    "FieldPattern",
    "File",
    "FloatExpr",
    "FmtExpr",
    "FnType",
    "Formal",
    "IdType",
    "IfExpr",
    "Impl",
    "Import",
    "IndexExpr",
    "IntExpr",
    "LambdaExpr",
    "LambdaParam",
    "LetExpr",
    "LidExpr",
    "LiteralPattern",
    "MatchArm",
    "MatchExpr",
    "MethodCallExpr",
    "Param",
    "ParenExpr",
    "Pattern",
    "PrimitiveType",
    "RecordExpr",
    "RecordField",
    "RecordType",
    "SequenceExpr",
    "StaticMethodCallExpr",
    "StringExpr",
    "Struct",
    "StructPattern",
    "Trait",
    "Type",
    "UnaryExpr",
    "UpdateExpr",
    "WildcardPattern",
]


#
# Public API
#


@dataclass(frozen=True, kw_only=True)
class BaseNode:
    loc: Loc


#
# Source file
#


@dataclass(frozen=True, kw_only=True)
class File(BaseNode):
    """A module: what it exports, what it imports, and what it declares."""

    definitions: tuple[Struct | Enum | Trait | Impl, ...] = ()
    constants: tuple[Constant, ...] = ()
    docs: tuple[str, ...] = ()
    exports: tuple[Export, ...] = ()
    imports: tuple[Import, ...] = ()


@dataclass(frozen=True, kw_only=True)
class Export(BaseNode):
    names: tuple[str, ...] = ()


@dataclass(frozen=True, kw_only=True)
class Import(BaseNode):
    """Names from one module: `geo.points { Point }`."""

    module: str
    names: tuple[str, ...] = ()


#
# Definitions
#


@dataclass(frozen=True, kw_only=True)
class Constant(BaseNode):
    """`const name: Type = value`: a value named for the whole module, worked
    out when the program is compiled."""

    docs: tuple[str, ...] = ()
    name: str
    type: Type
    value: Expr


@dataclass(frozen=True, kw_only=True)
class Struct(BaseNode):
    """A record type, named. Its methods are in impl blocks."""

    formals: tuple[Formal, ...] = ()
    formals_trailing_comma: bool = False
    docs: tuple[str, ...] = ()
    derives: tuple[IdType, ...] = ()
    name: str
    field_list: tuple[Field, ...] = ()


@dataclass(frozen=True, kw_only=True)
class Enum(BaseNode):
    """A value that is one of its cases, each with fields of its own."""

    formals: tuple[Formal, ...] = ()
    formals_trailing_comma: bool = False
    docs: tuple[str, ...] = ()
    derives: tuple[IdType, ...] = ()
    name: str
    cases: tuple[EnumCase, ...]


@dataclass(frozen=True, kw_only=True)
class EnumCase(BaseNode):
    """`Rgb { r: UInt8, g: UInt8, b: UInt8 }`, or `Red` with no fields."""

    name: str
    fields: tuple[Field, ...] = ()


@dataclass(frozen=True, kw_only=True)
class Trait(BaseNode):
    """Methods; those without a body are required of each impl.

    A trait's supertraits must be implemented by every type that implements it.
    """

    docs: tuple[str, ...] = ()
    name: str
    supers: tuple[Type, ...] = ()
    body: tuple[Def, ...] = ()


@dataclass(frozen=True, kw_only=True)
class Impl(BaseNode):
    """Methods for a type: its own, or with `trait`, a trait's for it."""

    formals: tuple[Formal, ...] = ()
    formals_trailing_comma: bool = False
    docs: tuple[str, ...] = ()
    trait: Type | None = None
    type: Type
    def_list: tuple[Def, ...] = ()


@dataclass(frozen=True, kw_only=True)
class Formal(BaseNode):
    """A type parameter and the traits its argument must implement, or a
    const parameter, `n: USize`, which has a type and no bounds."""

    name: str
    bounds: tuple[Type, ...] = ()
    type: Type | None = None


@dataclass(frozen=True, kw_only=True)
class Field(BaseNode):
    docs: tuple[str, ...] = ()
    declaration: Param


@dataclass(frozen=True, kw_only=True)
class Def(BaseNode):
    """A method, an extern (with a link name), or an abstract method (neither)."""

    link_name: str | None = None
    has_self: bool = False
    formals: tuple[Formal, ...] = ()
    formals_trailing_comma: bool = False
    params_trailing_comma: bool = False
    docs: tuple[str, ...] = ()
    name: str
    params: tuple[Param, ...] = ()
    return_type: Type | None = None
    body: Expr | None = None


#
# Expressions
#


@dataclass(frozen=True, kw_only=True)
class Expr(BaseNode):
    pass


@dataclass(frozen=True, kw_only=True)
class BoolExpr(Expr):
    value: bool


@dataclass(frozen=True, kw_only=True)
class ArrayExpr(Expr):
    trailing_comma: bool = False
    elements: tuple[Expr, ...] = ()


@dataclass(frozen=True, kw_only=True)
class RecordExpr(Expr):
    trailing_comma: bool = False
    fields: tuple[RecordField, ...] = ()


@dataclass(frozen=True, kw_only=True)
class UpdateExpr(Expr):
    """`{ v with f = e }`: `v` with its fields replaced, in place."""

    value: Expr
    fields: tuple[RecordField, ...]


@dataclass(frozen=True, kw_only=True)
class RecordField(BaseNode):
    name: str
    value: Expr


@dataclass(frozen=True, kw_only=True)
class IntExpr(Expr):
    value: int


@dataclass(frozen=True, kw_only=True)
class FloatExpr(Expr):
    value: float


@dataclass(frozen=True, kw_only=True)
class StringExpr(Expr):
    value: str


@dataclass(frozen=True, kw_only=True)
class LidExpr(Expr):
    name: str


@dataclass(frozen=True, kw_only=True)
class ParenExpr(Expr):
    value: Expr | None = None


@dataclass(frozen=True, kw_only=True)
class LetExpr(Expr):
    """`let pattern = init in body`; the pattern matches every value."""

    pattern: Pattern
    type: Type | None = None
    init: Expr
    body: Expr


@dataclass(frozen=True, kw_only=True)
class IfExpr(Expr):
    condition: Expr
    consequence: Expr
    alternative: Expr


@dataclass(frozen=True, kw_only=True)
class MatchExpr(Expr):
    value: Expr
    arms: tuple[MatchArm, ...]


@dataclass(frozen=True, kw_only=True)
class MatchArm(BaseNode):
    pattern: Pattern
    body: Expr
    # `in cell`: the Box taken apart keeps its block as a `Hole`, named so.
    keep: str | None = None


@dataclass(frozen=True, kw_only=True)
class CaseExpr(Expr):
    """`Color.Red`, or with its fields `Color.Rgb { r = 1, g = 2, b = 3 }`."""

    type: IdType
    case: str
    fields: tuple[RecordField, ...] = ()
    trailing_comma: bool = False


@dataclass(frozen=True, kw_only=True)
class LambdaExpr(Expr):
    """A closure: `|x: Int32| x + 1`. A parameter's type may come from context."""

    params: tuple[LambdaParam, ...] = ()
    body: Expr


@dataclass(frozen=True, kw_only=True)
class LambdaParam(BaseNode):
    name: str
    type: Type | None = None


@dataclass(frozen=True, kw_only=True)
class CallExpr(Expr):
    """Calling a closure: `f(x)`."""

    callee: Expr
    arguments: tuple[Expr, ...] = ()
    arguments_trailing_comma: bool = False


@dataclass(frozen=True, kw_only=True)
class ConversionExpr(Expr):
    type: PrimitiveType
    value: Expr


@dataclass(frozen=True, kw_only=True)
class FmtExpr(Expr):
    """`fmt("a{}b{}c", x, y)`: `pieces` are the format's text around its holes,
    one more than the holes, with `{{` and `}}` already read as braces."""

    pieces: tuple[str, ...]
    arguments: tuple[Expr, ...] = ()
    trailing_comma: bool = False


@dataclass(frozen=True, kw_only=True)
class ConstructionExpr(Expr):
    type: IdType
    fields: tuple[RecordField, ...] = ()
    trailing_comma: bool = False


@dataclass(frozen=True, kw_only=True)
class IndexExpr(Expr):
    receiver: Expr
    index: Expr


@dataclass(frozen=True, kw_only=True)
class MethodCallExpr(Expr):
    type_arguments: tuple[Type, ...] = ()
    type_arguments_trailing_comma: bool = False
    arguments_trailing_comma: bool = False
    receiver: Expr
    method: str
    arguments: tuple[Expr, ...] = ()


@dataclass(frozen=True, kw_only=True)
class StaticMethodCallExpr(Expr):
    type_arguments: tuple[Type, ...] = ()
    type_arguments_trailing_comma: bool = False
    arguments_trailing_comma: bool = False
    receiver: IdType | PrimitiveType | ArrayType | BoxType
    method: str
    arguments: tuple[Expr, ...] = ()


@dataclass(frozen=True, kw_only=True)
class DotExpr(Expr):
    receiver: Expr
    member: str


@dataclass(frozen=True, kw_only=True)
class DerefExpr(Expr):
    """`p.*`: the value a box holds."""

    receiver: Expr


@dataclass(frozen=True, kw_only=True)
class UnaryExpr(Expr):
    operator: vocab.UnaryOperator
    operand: Expr


@dataclass(frozen=True, kw_only=True)
class BinaryExpr(Expr):
    left: Expr
    operator: vocab.BinaryOperator
    right: Expr


@dataclass(frozen=True, kw_only=True)
class SequenceExpr(Expr):
    left: Expr
    right: Expr
    operator: Literal[";"] = ";"


#
# Type specifiers
#


@dataclass(frozen=True, kw_only=True)
class Type(BaseNode):
    pass


@dataclass(frozen=True, kw_only=True)
class RecordType(Type):
    trailing_comma: bool = False
    fields: tuple[Param, ...] = ()


@dataclass(frozen=True, kw_only=True)
class IdType(Type):
    name: str
    arguments: tuple[Type, ...] = ()
    arguments_trailing_comma: bool = False


@dataclass(frozen=True, kw_only=True)
class PrimitiveType(Type):
    name: vocab.PrimitiveType


@dataclass(frozen=True, kw_only=True)
class ArrayType(Type):
    """`Arr<T, n>` holds n values; `Span<T>`, with no length, is a view of any
    count."""

    element: Type
    length: Const | None = None


@dataclass(frozen=True, kw_only=True)
class BoxType(Type):
    """`Arc<T>`: a counted box that holds one `T`. `Box<T>` has one owner,
    `Ref<T>` refers to what an owner keeps, and `Hole<T>` is a Box's block
    once its value is taken out."""

    element: Type
    kind: Literal["counted", "unique", "hole", "vec"] = "counted"


@dataclass(frozen=True, kw_only=True)
class FnType(Type):
    """A closure's type: `Fn(Int32) -> Bool`."""

    params: tuple[Type, ...] = ()
    result: Type


@dataclass(frozen=True, kw_only=True)
class Const(Type):
    """A constant known when the program is compiled, where a type argument
    stands: a number, or the name of a const parameter."""

    value: int | str


#
# Helpers
#


@dataclass(frozen=True, kw_only=True)
class Param(BaseNode):
    name: str
    type: Type


#
# Patterns
#


@dataclass(frozen=True, kw_only=True)
class Pattern(BaseNode):
    pass


@dataclass(frozen=True, kw_only=True)
class WildcardPattern(Pattern):
    pass


@dataclass(frozen=True, kw_only=True)
class BindPattern(Pattern):
    name: str


@dataclass(frozen=True, kw_only=True)
class LiteralPattern(Pattern):
    """A literal to compare with: an int, float, string, Bool or `()`."""

    value: Expr


@dataclass(frozen=True, kw_only=True)
class CasePattern(Pattern):
    """`Color.Rgb { r, g = 0 }`: the case, and the fields it names. A field it
    does not name is not tested."""

    type: str
    case: str
    fields: tuple[FieldPattern, ...] = ()
    trailing_comma: bool = False


@dataclass(frozen=True, kw_only=True)
class StructPattern(Pattern):
    """`Point { x, y = 0 }`, or without a type `{ x, y = 0 }`, which matches a
    record's fields."""

    type: str | None
    fields: tuple[FieldPattern, ...] = ()
    trailing_comma: bool = False


@dataclass(frozen=True, kw_only=True)
class FieldPattern(BaseNode):
    """`name = pattern`, or `name` alone to bind the field to its own name."""

    name: str
    pattern: Pattern | None = None
