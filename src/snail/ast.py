"""Immutable syntax nodes for Snail.

Grammar list wrappers become tuples, identifiers become strings, and literal
values are decoded. Parentheses are retained; an empty pair represents unit.
All nodes carry their own source location. No parsing or type checking lives here.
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
    "BoolExpr",
    "CastCondition",
    "Class",
    "ConstructionExpr",
    "Def",
    "DotExpr",
    "DowncastBinding",
    "Expr",
    "ExprCondition",
    "Field",
    "File",
    "FloatExpr",
    "IdType",
    "IfCondition",
    "IfExpr",
    "IndexExpr",
    "IntExpr",
    "Interface",
    "LetExpr",
    "LidExpr",
    "MethodCallExpr",
    "Param",
    "ParenExpr",
    "PostfixExpr",
    "PostfixType",
    "PrimaryExpr",
    "PrimaryType",
    "PrimitiveType",
    "RecordExpr",
    "RecordField",
    "RecordType",
    "SequenceExpr",
    "StaticMethodCallExpr",
    "StringExpr",
    "Type",
    "UnaryExpr",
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
    definitions: tuple[Class | Interface, ...] = ()
    docs: tuple[str, ...] = ()


#
# Definitions
#


@dataclass(frozen=True, kw_only=True)
class Class(BaseNode):
    formals: tuple[str, ...] = ()
    formals_trailing_comma: bool = False
    with_list_trailing_comma: bool = False
    docs: tuple[str, ...] = ()
    name: str
    super: Type | None = None
    with_list: tuple[Type, ...] = ()
    field_list: tuple[Field, ...] = ()
    def_list: tuple[Def, ...] = ()


@dataclass(frozen=True, kw_only=True)
class Interface(BaseNode):
    super_trailing_comma: bool = False
    docs: tuple[str, ...] = ()
    name: str
    body: tuple[Def | Field, ...]
    super: tuple[Type, ...] = ()


@dataclass(frozen=True, kw_only=True)
class Field(BaseNode):
    docs: tuple[str, ...] = ()
    declaration: Param


@dataclass(frozen=True, kw_only=True)
class Def(BaseNode):
    link_name: str | None = None
    has_self: bool = False
    formals: tuple[str, ...] = ()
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
class PostfixExpr(Expr):
    pass


@dataclass(frozen=True, kw_only=True)
class PrimaryExpr(PostfixExpr):
    pass


@dataclass(frozen=True, kw_only=True)
class BoolExpr(PrimaryExpr):
    value: bool


@dataclass(frozen=True, kw_only=True)
class ArrayExpr(PrimaryExpr):
    trailing_comma: bool = False
    elements: tuple[Expr, ...] = ()


@dataclass(frozen=True, kw_only=True)
class RecordExpr(PrimaryExpr):
    trailing_comma: bool = False
    fields: tuple[RecordField, ...] = ()


@dataclass(frozen=True, kw_only=True)
class RecordField(BaseNode):
    name: str
    value: Expr


@dataclass(frozen=True, kw_only=True)
class IntExpr(PrimaryExpr):
    value: int


@dataclass(frozen=True, kw_only=True)
class FloatExpr(PrimaryExpr):
    value: float


@dataclass(frozen=True, kw_only=True)
class StringExpr(PrimaryExpr):
    value: str


@dataclass(frozen=True, kw_only=True)
class LidExpr(PrimaryExpr):
    name: str


@dataclass(frozen=True, kw_only=True)
class ParenExpr(PrimaryExpr):
    value: Expr | None = None


@dataclass(frozen=True, kw_only=True)
class LetExpr(PrimaryExpr):
    bind: Param
    init: Expr
    body: Expr


@dataclass(frozen=True, kw_only=True)
class IfExpr(PrimaryExpr):
    condition: IfCondition
    consequence: Expr
    alternative: Expr


@dataclass(frozen=True, kw_only=True)
class IfCondition(BaseNode):
    pass


@dataclass(frozen=True, kw_only=True)
class ExprCondition(IfCondition):
    expr_condition: Expr


@dataclass(frozen=True, kw_only=True)
class CastCondition(IfCondition):
    """The cast alternative of an if condition."""

    cast_condition: DowncastBinding


@dataclass(frozen=True, kw_only=True)
class DowncastBinding(BaseNode):
    """Bind name to value narrowed to type when the cast succeeds."""

    name: str
    type: Type
    value: Expr


@dataclass(frozen=True, kw_only=True)
class ConstructionExpr(PostfixExpr):
    type: IdType
    fields: tuple[RecordField, ...] = ()
    trailing_comma: bool = False


@dataclass(frozen=True, kw_only=True)
class IndexExpr(PostfixExpr):
    receiver: PostfixExpr
    index: Expr


@dataclass(frozen=True, kw_only=True)
class MethodCallExpr(PostfixExpr):
    type_arguments: tuple[Type, ...] = ()
    type_arguments_trailing_comma: bool = False
    arguments_trailing_comma: bool = False
    receiver: PostfixExpr
    method: str
    arguments: tuple[Expr, ...] = ()


@dataclass(frozen=True, kw_only=True)
class StaticMethodCallExpr(PostfixExpr):
    type_arguments: tuple[Type, ...] = ()
    type_arguments_trailing_comma: bool = False
    arguments_trailing_comma: bool = False
    receiver: IdType
    method: str
    arguments: tuple[Expr, ...] = ()


@dataclass(frozen=True, kw_only=True)
class DotExpr(PostfixExpr):
    receiver: PostfixExpr
    member: str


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
class PrimaryType(Type):
    pass


@dataclass(frozen=True, kw_only=True)
class RecordType(PrimaryType):
    trailing_comma: bool = False
    fields: tuple[Param, ...] = ()


@dataclass(frozen=True, kw_only=True)
class IdType(PrimaryType):
    name: str
    arguments: tuple[Type, ...] = ()
    arguments_trailing_comma: bool = False


@dataclass(frozen=True, kw_only=True)
class PrimitiveType(PrimaryType):
    name: vocab.PrimitiveType


@dataclass(frozen=True, kw_only=True)
class PostfixType(Type):
    pass


@dataclass(frozen=True, kw_only=True)
class ArrayType(PostfixType):
    element: Type


#
# Helpers
#


@dataclass(frozen=True, kw_only=True)
class Param(BaseNode):
    name: str
    type: Type | None = None
