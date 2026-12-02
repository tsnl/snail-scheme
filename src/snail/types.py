"""Concrete types and the declarations they name.

Lowering checks a body only once it knows every type argument, so every type
here is concrete: there are no type variables, schemes or substitutions. A
struct or interface type aliases its declaration, and declarations compare by
identity, so types are nominal.
"""

from collections.abc import Mapping
from dataclasses import dataclass

from . import ast, vocab

__all__ = [
    "ArrayType",
    "Field",
    "InterfaceDecl",
    "InterfaceType",
    "Method",
    "PrimitiveType",
    "RecordType",
    "StructDecl",
    "StructType",
    "Type",
    "View",
    "describe",
]


#
# Public API
#


def describe(type_: Type) -> str:
    """Spell a type as source would; this also names its specializations."""
    match type_:
        case PrimitiveType(name=name):
            return name
        case ArrayType(element=element):
            return f"Array<{describe(element)}>"
        case RecordType(fields=fields):
            return (
                "{" + ", ".join(f"{f.name}: {describe(f.type)}" for f in fields) + "}"
            )
        case StructType(declaration=declaration, arguments=arguments):
            spelled = ", ".join(map(describe, arguments))
            return declaration.name + (f"<{spelled}>" if arguments else "")
        case InterfaceType(declaration=declaration):
            return declaration.name


type Type = PrimitiveType | ArrayType | RecordType | StructType | InterfaceType


#
# Declarations
#


@dataclass(frozen=True, eq=False)
class InterfaceDecl:
    node: ast.Interface

    @property
    def name(self) -> str:
        return self.node.name


@dataclass(frozen=True, eq=False)
class StructDecl:
    node: ast.Struct
    interfaces: tuple[InterfaceDecl, ...]

    @property
    def name(self) -> str:
        return self.node.name


#
# Types
#


@dataclass(frozen=True)
class PrimitiveType:
    name: vocab.PrimitiveType

    @property
    def methods(self) -> Mapping[str, Method | View]:
        # Builtins describe primitive types, so they import this module.
        from . import builtins

        return builtins.views(self)


@dataclass(frozen=True)
class ArrayType:
    element: Type

    @property
    def methods(self) -> Mapping[str, Method | View]:
        return {}


@dataclass(frozen=True)
class RecordType:
    """A structural record; its fields are kept sorted by name."""

    fields: tuple[Field, ...]

    def __post_init__(self) -> None:
        if list(self.fields) != sorted(self.fields, key=lambda f: f.name):
            raise ValueError("record fields must be sorted by name")

    @property
    def methods(self) -> Mapping[str, Method | View]:
        return {}


@dataclass(frozen=True)
class StructType:
    declaration: StructDecl
    arguments: tuple[Type, ...] = ()

    @property
    def methods(self) -> Mapping[str, Method | View]:
        """Its own methods, then the bodies its interfaces give every implementation.

        Declarations guarantee the two never share a name: nothing overrides.
        """
        inherited = {
            m.name: Method(InterfaceType(i), m)
            for i in self.declaration.interfaces
            for m in i.node.body
            if m.body is not None
        }
        own = {m.name: Method(self, m) for m in self.declaration.node.def_list}
        return inherited | own


@dataclass(frozen=True)
class InterfaceType:
    declaration: InterfaceDecl

    @property
    def methods(self) -> Mapping[str, Method | View]:
        return {m.name: Method(self, m) for m in self.declaration.node.body}


#
# Members
#


@dataclass(frozen=True)
class Field:
    name: str
    type: Type


@dataclass(frozen=True)
class Method:
    """A method in source, with the struct or interface that declares it."""

    owner: StructType | InterfaceType
    node: ast.Def

    @property
    def is_abstract(self) -> bool:
        return self.node.body is None and self.node.link_name is None


@dataclass(frozen=True)
class View:
    """A builtin method that returns its receiver unchanged, typed anew."""

    result: Type
