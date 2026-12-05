"""Types and the declarations they name.

There are no type variables, schemes or substitutions. Inside the body it
parameterizes, a type parameter is a type of its own, `ParamType`, and a method
is lowered only once every type parameter stands for a concrete type. A struct
type aliases its declaration, and declarations compare by identity, so types
are nominal.
"""

from dataclasses import dataclass, field
from functools import partial

from . import ast, vocab

__all__ = [
    "BOOL",
    "FLOAT32",
    "FLOAT64",
    "INT32",
    "TEXT",
    "UINT8",
    "UNIT",
    "USIZE",
    "ArrayType",
    "BoxType",
    "Bundle",
    "ConstDecl",
    "Declaration",
    "EnumDecl",
    "EnumType",
    "Field",
    "FnType",
    "ImplDecl",
    "LengthType",
    "Module",
    "ParamType",
    "PrimitiveType",
    "RecordType",
    "SpanType",
    "StructDecl",
    "StructType",
    "TraitDecl",
    "Type",
    "VecType",
    "describe",
    "erase",
    "is_generic",
    "is_rigid",
    "number",
]


#
# Public API
#


def describe(type_: Type, qualified: bool = False) -> str:
    """Spell a type as source would, or qualified by module to name what is emitted."""

    match type_:
        case PrimitiveType(name=name):
            return name
        case ArrayType(element=element, length=length):
            return f"Arr<{describe(element, qualified)}, {describe(length)}>"
        case LengthType(value=value):
            return str(value)
        case SpanType(element=element):
            return f"Span<{describe(element, qualified)}>"
        case BoxType(element=element):
            return f"&{describe(element, qualified)}"
        case VecType(element=element):
            return f"Vec<{describe(element, qualified)}>"
        case RecordType(fields=fields):
            return (
                "{"
                + ", ".join(f"{f.name}: {describe(f.type, qualified)}" for f in fields)
                + "}"
            )
        case (
            StructType(declaration=declaration, arguments=arguments)
            | EnumType(declaration=declaration, arguments=arguments)
        ):
            spelled = ", ".join(map(partial(describe, qualified=qualified), arguments))
            name = declaration.qualified if qualified else declaration.name
            return name + (f"<{spelled}>" if arguments else "")
        case FnType(params=params, result=result):
            return f"Fn({', '.join(map(partial(describe, qualified=qualified), params))}) -> {describe(result, qualified)}"
        case ParamType(name=name):
            return name


def is_rigid(type_: Type) -> bool:
    """Whether a type mentions a parameter that stands for nothing, as every
    type parameter does while a method is checked where it is declared."""
    match type_:
        case ParamType(actual=actual):
            return actual is None or is_rigid(actual)
        case ArrayType(element=element, length=length):
            return is_rigid(element) or is_rigid(length)
        case SpanType(element=element):
            return is_rigid(element)
        case BoxType(element=element) | VecType(element=element):
            return is_rigid(element)
        case RecordType(fields=fields):
            return any(is_rigid(f.type) for f in fields)
        case StructType(arguments=arguments) | EnumType(arguments=arguments):
            return any(map(is_rigid, arguments))
        case FnType(params=params, result=result):
            return any(map(is_rigid, (*params, result)))
        case PrimitiveType() | LengthType():
            return False


def is_generic(type_: Type) -> bool:
    """Whether a type mentions a type parameter, whatever it stands for."""
    match type_:
        case ParamType(const=const):
            return not const
        case ArrayType(element=element) | SpanType(element=element):
            return is_generic(element)
        case BoxType(element=element) | VecType(element=element):
            return is_generic(element)
        case RecordType(fields=fields):
            return any(is_generic(f.type) for f in fields)
        case StructType(arguments=arguments) | EnumType(arguments=arguments):
            return any(map(is_generic, arguments))
        case FnType(params=params, result=result):
            return any(map(is_generic, (*params, result)))
        case PrimitiveType() | LengthType():
            return False


def number(length: LengthType | ParamType) -> int:
    """The number a length is, or the one a const parameter stands for. A
    parameter that stands for nothing counts as none, since what is lowered
    for it is thrown away."""
    if isinstance(length, ParamType):
        actual = length.actual
        return actual.value if isinstance(actual, LengthType) else 0
    return length.value


def erase(type_: Type) -> Type:
    """Replace each type parameter by the type it stands for."""
    match type_:
        case ParamType(actual=None, const=True):
            return LengthType(0)
        case ParamType(actual=actual):
            # What is lowered for a parameter that stands for nothing is thrown
            # away, so any type will do: take the one that is not stored.
            return PrimitiveType("Unit") if actual is None else erase(actual)
        case ArrayType(element=element):
            return ArrayType(erase(element), LengthType(type_.count))
        case SpanType(element=element):
            return SpanType(erase(element))
        case BoxType(element=element):
            return BoxType(erase(element))
        case VecType(element=element):
            return VecType(erase(element))
        case RecordType(fields=fields):
            return RecordType(tuple(Field(f.name, erase(f.type)) for f in fields))
        case StructType(declaration=declaration, arguments=arguments):
            return StructType(declaration, tuple(map(erase, arguments)))
        case EnumType(declaration=declaration, arguments=arguments):
            return EnumType(declaration, tuple(map(erase, arguments)))
        case FnType(params=params, result=result):
            return FnType(tuple(map(erase, params)), erase(result))
        case PrimitiveType() | LengthType():
            return type_


type Type = (
    PrimitiveType
    | ArrayType
    | SpanType
    | BoxType
    | VecType
    | RecordType
    | StructType
    | EnumType
    | FnType
    | ParamType
    | LengthType
)


#
# Modules and declarations
#


@dataclass(eq=False)
class Module:
    """A file's module: the names visible in it and the impls in scope there.

    Declaring fills both, after which they are only read. Each declaration
    points to its module, so a body is resolved where it is written.
    """

    name: str
    visible: dict[str, Declaration] = field(
        default_factory=lambda: dict[str, Declaration]()
    )
    impls: list[ImplDecl] = field(default_factory=lambda: list[ImplDecl]())
    # The consts visible here, by their names, which are lower case as no
    # type's is.
    constants: dict[str, ConstDecl] = field(
        default_factory=lambda: dict[str, ConstDecl]()
    )


type Declaration = StructDecl | EnumDecl | TraitDecl


@dataclass(frozen=True, eq=False)
class StructDecl:
    node: ast.Struct
    module: Module

    @property
    def name(self) -> str:
        return self.node.name

    @property
    def qualified(self) -> str:
        return f"{self.module.name}.{self.node.name}"


@dataclass(frozen=True, eq=False)
class EnumDecl:
    node: ast.Enum
    module: Module

    @property
    def name(self) -> str:
        return self.node.name

    @property
    def qualified(self) -> str:
        return f"{self.module.name}.{self.node.name}"


@dataclass(frozen=True, eq=False)
class TraitDecl:
    node: ast.Trait
    module: Module

    @property
    def name(self) -> str:
        return self.node.name

    @property
    def qualified(self) -> str:
        return f"{self.module.name}.{self.node.name}"


@dataclass(frozen=True, eq=False)
class ConstDecl:
    node: ast.Constant
    module: Module

    @property
    def name(self) -> str:
        return self.node.name


@dataclass(frozen=True, eq=False)
class ImplDecl:
    """An impl block; without a trait it is the anonymous trait of its type."""

    node: ast.Impl
    trait: TraitDecl | None
    module: Module


@dataclass(frozen=True)
class Bundle:
    """What comes with a name: a declaration and the impls under it.

    Every impl of a trait is under the trait, whichever module it is written
    in, so a trait's methods are in scope wherever the trait is. A type's own
    impl, the anonymous trait of the type, is under the type. A module sees
    the impls under every name visible in it.
    """

    name: str
    declaration: StructDecl | EnumDecl | TraitDecl
    impls: tuple[ImplDecl, ...]


#
# Types
#


@dataclass(frozen=True)
class PrimitiveType:
    name: vocab.PrimitiveType


@dataclass(frozen=True)
class ArrayType:
    """`Arr<T, n>`: exactly `length` values. The length is a number, or a
    const parameter inside the body it parameterizes."""

    element: Type
    length: LengthType | ParamType

    @property
    def count(self) -> int:
        """How many values the array holds."""
        return number(self.length)


@dataclass(frozen=True)
class SpanType:
    """`Span<T>`: a view of some count of values in a boxed array."""

    element: Type


@dataclass(frozen=True)
class BoxType:
    """`&T`: a counted box on the heap that holds one `T`. It is the only
    pointer, so a type that holds itself holds a box of itself."""

    element: Type


@dataclass(frozen=True)
class VecType:
    """`Vec<T>`: a counted block of values side by side, its length before
    them. It is one pointer, to what a span's box is."""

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
    Where a body is checked for every type at once, it stands for nothing.
    """

    name: str
    bounds: tuple[TraitDecl, ...]
    actual: Type | None
    # A const parameter, `n: USize`: it stands for a number, a `LengthType`,
    # where a type argument is written, and has no bounds.
    const: bool = False


@dataclass(frozen=True)
class LengthType:
    """A number where a type argument stands: `3` in `Arr<Int32, 3>`, and
    what a const parameter stands for. It is no value's type."""

    value: int


@dataclass(frozen=True)
class Field:
    name: str
    type: Type


BOOL = PrimitiveType("Bool")
INT32 = PrimitiveType("Int32")
USIZE = PrimitiveType("USize")
FLOAT32 = PrimitiveType("Float32")
FLOAT64 = PrimitiveType("Float64")
TEXT = PrimitiveType("Text")
UNIT = PrimitiveType("Unit")
UINT8 = PrimitiveType("UInt8")
