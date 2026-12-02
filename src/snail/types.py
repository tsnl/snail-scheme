"""Concrete types and the declarations they name.

Lowering checks a body only once it knows every type argument, so every type
here is concrete: there are no type variables, schemes or substitutions. A
struct type aliases its declaration, and declarations compare by identity, so
types are nominal.
"""

from dataclasses import dataclass

from . import ast, vocab

__all__ = [
    "ArrayType",
    "Bundle",
    "EnumDecl",
    "EnumType",
    "Field",
    "FnType",
    "ImplDecl",
    "ParamType",
    "PrimitiveType",
    "RecordType",
    "SpanType",
    "StructDecl",
    "StructType",
    "TraitDecl",
    "Type",
    "describe",
    "erase",
]


#
# Public API
#


def describe(type_: Type) -> str:
    """Spell a type as source would; this also names its specializations."""
    match type_:
        case PrimitiveType(name=name):
            return name
        case ArrayType(element=element, length=length):
            return f"[{length}]{describe(element)}"
        case SpanType(element=element):
            return f"[]{describe(element)}"
        case RecordType(fields=fields):
            return (
                "{" + ", ".join(f"{f.name}: {describe(f.type)}" for f in fields) + "}"
            )
        case (
            StructType(declaration=declaration, arguments=arguments)
            | EnumType(declaration=declaration, arguments=arguments)
        ):
            spelled = ", ".join(map(describe, arguments))
            return declaration.name + (f"<{spelled}>" if arguments else "")
        case FnType(params=params, result=result):
            return f"Fn({', '.join(map(describe, params))}) -> {describe(result)}"
        case ParamType(name=name):
            return name


def erase(type_: Type) -> Type:
    """Replace each type parameter by the type it stands for."""
    match type_:
        case ParamType(actual=actual):
            return erase(actual)
        case ArrayType(element=element, length=length):
            return ArrayType(erase(element), length)
        case SpanType(element=element):
            return SpanType(erase(element))
        case RecordType(fields=fields):
            return RecordType(tuple(Field(f.name, erase(f.type)) for f in fields))
        case StructType(declaration=declaration, arguments=arguments):
            return StructType(declaration, tuple(map(erase, arguments)))
        case EnumType(declaration=declaration, arguments=arguments):
            return EnumType(declaration, tuple(map(erase, arguments)))
        case FnType(params=params, result=result):
            return FnType(tuple(map(erase, params)), erase(result))
        case PrimitiveType():
            return type_


type Type = (
    PrimitiveType
    | ArrayType
    | SpanType
    | RecordType
    | StructType
    | EnumType
    | FnType
    | ParamType
)


#
# Declarations
#


@dataclass(frozen=True, eq=False)
class StructDecl:
    node: ast.Struct

    @property
    def name(self) -> str:
        return self.node.name


@dataclass(frozen=True, eq=False)
class EnumDecl:
    node: ast.Enum

    @property
    def name(self) -> str:
        return self.node.name


@dataclass(frozen=True, eq=False)
class TraitDecl:
    node: ast.Trait

    @property
    def name(self) -> str:
        return self.node.name


@dataclass(frozen=True, eq=False)
class ImplDecl:
    """An impl block; without a trait it is the anonymous trait of its type."""

    node: ast.Impl
    trait: TraitDecl | None


@dataclass(frozen=True)
class Bundle:
    """What is exported together under one name: a declaration and its impls.

    An impl joins the bundle of the type it is for when that type is declared
    here, and otherwise its trait's. Every bundle is in scope until there are
    imports.
    """

    name: str
    declaration: StructDecl | EnumDecl | TraitDecl | None
    impls: tuple[ImplDecl, ...]


#
# Types
#


@dataclass(frozen=True)
class PrimitiveType:
    name: vocab.PrimitiveType


@dataclass(frozen=True)
class ArrayType:
    """`[n]T`: exactly `length` values."""

    element: Type
    length: int


@dataclass(frozen=True)
class SpanType:
    """`[]T`: a view of some count of values held by an array."""

    element: Type


@dataclass(frozen=True)
class RecordType:
    """A structural record; its fields are kept sorted by name."""

    fields: tuple[Field, ...]

    def __post_init__(self) -> None:
        if list(self.fields) != sorted(self.fields, key=lambda f: f.name):
            raise ValueError("record fields must be sorted by name")


@dataclass(frozen=True)
class StructType:
    declaration: StructDecl
    arguments: tuple[Type, ...] = ()


@dataclass(frozen=True)
class EnumType:
    declaration: EnumDecl
    arguments: tuple[Type, ...] = ()


@dataclass(frozen=True)
class FnType:
    """A closure taking `params` and answering `result`."""

    params: tuple[Type, ...]
    result: Type


@dataclass(frozen=True)
class ParamType:
    """A type parameter inside the body it parameterizes.

    It stands for `actual`, which decides its layout, but it is a type of its
    own: it equals no other type, and it has the methods of its bounds alone.
    """

    name: str
    bounds: tuple[TraitDecl, ...]
    actual: Type


@dataclass(frozen=True)
class Field:
    name: str
    type: Type
