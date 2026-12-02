"""Immutable types, polymorphic schemes, and substitutions."""

from abc import ABC, abstractmethod
from collections.abc import Iterator, Mapping
from dataclasses import dataclass, field, replace
from typing import Literal
from uuid import UUID, uuid4

from . import vocab
from .excepts import TypeCheckError
from .source import Loc

__all__ = [
    "ArrayType",
    "ClassType",
    "Context",
    "Definition",
    "DefinitionKind",
    "Field",
    "Method",
    "MethodType",
    "PrimitiveType",
    "RecordType",
    "Scheme",
    "Substitution",
    "Type",
    "UnificationError",
    "VarType",
    "describe",
    "unify",
    "unify_many",
]


#
# Public API
#


def unify(left: Type, right: Type) -> Substitution:
    if left == right:
        return Substitution()
    if isinstance(left, VarType) and not left.is_strong:
        if left in right.free_vars():
            raise UnificationError("infinite type (occurs check)")
        return Substitution(((left, right),))
    if isinstance(right, VarType) and not right.is_strong:
        return unify(right, left)
    if isinstance(left, VarType) or isinstance(right, VarType):
        raise UnificationError("cannot specialize a strong type variable")
    if (
        isinstance(left, PrimitiveType)
        and isinstance(right, PrimitiveType)
        and left.name == right.name
    ):
        return Substitution()
    if (
        isinstance(left, ClassType)
        and isinstance(right, ClassType)
        and left.name == right.name
    ):
        return unify_many(left.arguments, right.arguments)
    if isinstance(left, ArrayType) and isinstance(right, ArrayType):
        return unify(left.element, right.element)
    if isinstance(left, RecordType) and isinstance(right, RecordType):
        a = tuple(sorted(left.fields, key=lambda f: f.name))
        b = tuple(sorted(right.fields, key=lambda f: f.name))
        if tuple(f.name for f in a) == tuple(f.name for f in b):
            return unify_many(tuple(f.type for f in a), tuple(f.type for f in b))
    if isinstance(left, MethodType) and isinstance(right, MethodType):
        return unify_many(
            (*left.arguments, left.result), (*right.arguments, right.result)
        )
    raise UnificationError(f"cannot unify {describe(left)} with {describe(right)}")


def describe(type_: Type) -> str:
    match type_:
        case VarType(loc=loc, uid=uid):
            return f"{loc.as_link()}#{uid}"
        case PrimitiveType(name=name):
            return name
        case ClassType(name=name, arguments=args):
            return name + ("<" + ", ".join(map(describe, args)) + ">" if args else "")
        case ArrayType(element=element):
            return f"Array({describe(element)})"
        case RecordType(fields=fields):
            return (
                "{" + ", ".join(f"{f.name}: {describe(f.type)}" for f in fields) + "}"
            )
        case MethodType(arguments=args, result=result):
            return "(" + ", ".join(map(describe, args)) + ") -> " + describe(result)
        case _:
            raise NotImplementedError()


#
# Definitions and lexical contexts
#


type DefinitionKind = Literal["value", "typevar", "class", "interface"]


@dataclass(frozen=True)
class Context:
    definitions: tuple[Definition, ...] = ()
    parent: Context | None = None

    def lookup(self, name: str, loc: Loc) -> Definition:
        found = next((d for d in self.definitions if d.name == name), None)
        if found is not None:
            return found
        if self.parent is not None:
            return self.parent.lookup(name, loc)
        raise TypeCheckError(loc, f"unknown name {name!r}")

    def define(self, definition: Definition) -> Context:
        if any(d.name == definition.name for d in self.definitions):
            raise TypeCheckError(
                definition.loc, f"duplicate definition {definition.name!r}"
            )
        return replace(self, definitions=(*self.definitions, definition))

    def rewrite(self, sub: Substitution) -> Context:
        return Context(
            tuple(
                replace(d, scheme=sub.rewrite_scheme(d.scheme))
                for d in self.definitions
            ),
            self.parent.rewrite(sub) if self.parent else None,
        )

    def free_vars(self) -> frozenset[VarType]:
        own = frozenset[VarType]().union(
            *(d.scheme.free_vars() for d in self.definitions)
        )
        return own | (self.parent.free_vars() if self.parent else frozenset[VarType]())


@dataclass(frozen=True)
class Definition:
    loc: Loc
    name: str
    scheme: Scheme
    kind: DefinitionKind = "value"
    type_parameters: tuple[str, ...] = ()


#
# Polymorphic schemes
#


@dataclass(frozen=True)
class Scheme:
    formals: tuple[VarType, ...]
    body: Type

    def __post_init__(self) -> None:
        if len(frozenset(self.formals)) != len(self.formals):
            raise ValueError("duplicate formal type variable")
        if any(not v.is_strong for v in self.formals):
            raise ValueError("scheme formals must be strong")
        if not frozenset(self.formals) <= self.body.free_vars():
            raise ValueError("every formal type variable must occur in the scheme body")

    @staticmethod
    def create(formals: tuple[VarType, ...], body: Type, loc: Loc) -> Scheme:
        try:
            return Scheme(formals, body)
        except ValueError as error:
            raise TypeCheckError(loc, str(error)) from error

    def free_vars(self) -> frozenset[VarType]:
        return self.body.free_vars() - frozenset(self.formals)

    def instantiate(
        self,
        arguments: tuple[Type, ...] | None = None,
        *,
        loc: Loc,
    ) -> Type:
        values = (
            tuple(VarType(loc=v.loc) for v in self.formals)
            if arguments is None
            else arguments
        )
        if len(values) != len(self.formals):
            raise TypeCheckError(
                loc, f"expected {len(self.formals)} type arguments, got {len(values)}"
            )
        return Substitution(tuple(zip(self.formals, values, strict=True))).rewrite(
            self.body
        )


#
# Types and member signatures
#


@dataclass(frozen=True, kw_only=True)
class Type(ABC):
    methods: tuple[Method, ...] = ()

    @abstractmethod
    def free_vars(self) -> frozenset[VarType]:
        raise NotImplementedError

    def member_vars(self) -> frozenset[VarType]:
        return frozenset[VarType]().union(*(m.scheme.free_vars() for m in self.methods))


@dataclass(frozen=True, kw_only=True)
class ClassType(Type):
    """References carry name/arguments; declarations also carry member signatures.

    Keeping references nominal makes recursive class types finite and immutable.
    The declaration context supplies members when a reference is used.
    """

    name: str
    arguments: tuple[Type, ...] = ()
    fields: tuple[Field, ...] = ()
    parents: tuple[Type, ...] = ()
    is_interface: bool = False

    def free_vars(self) -> frozenset[VarType]:
        children = self.arguments + tuple(f.type for f in self.fields) + self.parents
        return self.member_vars().union(*(t.free_vars() for t in children))


@dataclass(frozen=True, kw_only=True)
class MethodType(Type):
    arguments: tuple[Type, ...]
    result: Type

    def free_vars(self) -> frozenset[VarType]:
        return self.member_vars().union(
            *(t.free_vars() for t in (*self.arguments, self.result))
        )


@dataclass(frozen=True, kw_only=True)
class RecordType(Type):
    fields: tuple[Field, ...]

    def free_vars(self) -> frozenset[VarType]:
        return self.member_vars().union(*(f.type.free_vars() for f in self.fields))


@dataclass(frozen=True, kw_only=True)
class ArrayType(Type):
    element: Type

    def free_vars(self) -> frozenset[VarType]:
        return self.member_vars() | self.element.free_vars()


@dataclass(frozen=True, kw_only=True)
class PrimitiveType(Type):
    name: vocab.PrimitiveType

    def free_vars(self) -> frozenset[VarType]:
        return self.member_vars()


@dataclass(frozen=True, kw_only=True)
class VarType(Type):
    """A source origin and UUID identify each inference variable."""

    loc: Loc
    uid: UUID = field(default_factory=uuid4)
    is_strong: bool = False

    def free_vars(self) -> frozenset[VarType]:
        return frozenset((self,)) | self.member_vars()


@dataclass(frozen=True)
class Method:
    loc: Loc
    name: str
    scheme: Scheme
    has_self: bool = False


@dataclass(frozen=True)
class Field:
    loc: Loc
    name: str
    type: Type


#
# Substitutions
#


@dataclass(frozen=True)
class Substitution(Mapping[VarType, Type]):
    bindings: tuple[tuple[VarType, Type], ...] = ()

    def __post_init__(self) -> None:
        if len({v for v, _ in self.bindings}) != len(self.bindings):
            raise ValueError("duplicate substitution key")

    def __getitem__(self, key: VarType) -> Type:
        for variable, value in self.bindings:
            if variable == key:
                return value
        raise KeyError(key)

    def __iter__(self) -> Iterator[VarType]:
        return (v for v, _ in self.bindings)

    def __len__(self) -> int:
        return len(self.bindings)

    def rewrite(self, type_: Type) -> Type:
        if isinstance(type_, VarType):
            # Entries are simultaneous replacements. compose normalizes their values.
            return self.get(type_, type_)
        methods = tuple(
            replace(m, scheme=self.rewrite_scheme(m.scheme)) for m in type_.methods
        )
        match type_:
            case ClassType(arguments=args, fields=fields, parents=parents):
                return replace(
                    type_,
                    methods=methods,
                    arguments=tuple(map(self.rewrite, args)),
                    fields=tuple(replace(f, type=self.rewrite(f.type)) for f in fields),
                    parents=tuple(map(self.rewrite, parents)),
                )
            case ArrayType(element=element):
                return replace(type_, methods=methods, element=self.rewrite(element))
            case RecordType(fields=fields):
                return replace(
                    type_,
                    methods=methods,
                    fields=tuple(replace(f, type=self.rewrite(f.type)) for f in fields),
                )
            case MethodType(arguments=args, result=result):
                return replace(
                    type_,
                    methods=methods,
                    arguments=tuple(map(self.rewrite, args)),
                    result=self.rewrite(result),
                )
            case PrimitiveType():
                return replace(type_, methods=methods)
            case _:
                raise NotImplementedError()

    def rewrite_scheme(self, scheme: Scheme) -> Scheme:
        scoped = Substitution(
            tuple((v, t) for v, t in self.bindings if v not in scheme.formals)
        )
        return Scheme(scheme.formals, scoped.rewrite(scheme.body))

    def rewrite_context(self, context: Context) -> Context:
        return context.rewrite(self)

    @staticmethod
    def compose(sub1: Substitution, sub2: Substitution) -> Substitution:
        """Apply sub2 first, then sub1."""
        return Substitution(
            tuple((v, sub1.rewrite(t)) for v, t in sub2.bindings)
            + tuple((v, t) for v, t in sub1.bindings if v not in sub2)
        )


#
# Unification helpers
#


class UnificationError(ValueError):
    pass


def unify_many(left: tuple[Type, ...], right: tuple[Type, ...]) -> Substitution:
    if len(left) != len(right):
        raise UnificationError(
            f"arity mismatch: expected {len(left)}, got {len(right)}"
        )

    def step(index: int, sub: Substitution) -> Substitution:
        if index == len(left):
            return sub
        more = unify(sub.rewrite(left[index]), sub.rewrite(right[index]))
        return step(index + 1, Substitution.compose(more, sub))

    return step(0, Substitution())
