"""What names mean in a program: its declarations, the types written in it,
and what is known of each type.
"""

from collections.abc import Mapping
from dataclasses import dataclass, field, replace
from functools import reduce

from . import ast, builtins, lir, modules
from . import types as t
from .excepts import TypeCheckError, UserError
from .source import Loc

__all__ = [
    "BUILTIN_TYPE_NAMES",
    "TAG_BYTES",
    "Builtin",
    "Cast",
    "Context",
    "Declarations",
    "Layout",
    "Method",
    "Scope",
    "bind_type_parameters",
    "declare",
    "lookup_type",
    "require_unique_names",
    "resolve_result_type",
    "resolve_type",
    "round_up",
    "trait_named",
    "type_names_mentioned",
]


#
# Public API
#


type Scope = Mapping[str, t.Type | t.Declaration]

type Named = t.Declaration | t.ConstDecl


@dataclass(frozen=True)
class Declarations:
    """Every module, and every impl in the program.

    A call looks for methods among the impls in scope where it is written, but a
    bound is proved against every impl: the orphan rule keeps them coherent.
    """

    modules: Mapping[str, t.Module]
    impls: tuple[t.ImplDecl, ...]
    definitions: tuple[
        tuple[t.Module, ast.Struct | ast.Enum | ast.Trait | ast.Impl], ...
    ]


def declare(sources: tuple[modules.Source, ...]) -> Declarations:
    sources = (*modules.library(), *outside_library(sources))
    declared = {s.name: t.Module(s.name) for s in sources}
    own = {s.name: declare_names(s.file, declared[s.name]) for s in sources}
    declare_visible_names(sources, declared, own)
    written = {s.name: definitions_with_derived(s.file) for s in sources}
    impls = tuple(
        declare_impl(node, declared[s.name])
        for s in sources
        for node in written[s.name]
        if isinstance(node, ast.Impl)
    )
    bring_impls_into_scope(tuple(declared.values()), impls, own)
    definitions = tuple((declared[s.name], n) for s in sources for n in written[s.name])
    return Declarations(declared, impls, definitions)


@dataclass
class Context:
    """What is known of the program's types. Its caches are keyed by name."""

    declarations: Declarations
    pointer: lir.Scalar
    layouts: dict[str, Layout] = field(default_factory=dict)
    laying_out: set[str] = field(default_factory=set)
    sizes: dict[str, bool] = field(default_factory=dict)
    requirements: dict[t.TraitDecl, t.ImplDecl] = field(default_factory=dict)
    matching: set[tuple[str, str]] = field(default_factory=set)
    struct_fields: dict[t.StructType, tuple[t.Field, ...]] = field(default_factory=dict)
    enum_cases: dict[t.EnumType, tuple[tuple[str, tuple[t.Field, ...]], ...]] = field(
        default_factory=dict
    )

    def type_parameter(
        self, formal: ast.Formal, actual: t.Type | None, module: t.Module
    ) -> t.ParamType:
        require_free_type_name(formal.name, formal.loc)
        if formal.type is not None:
            return const_parameter(formal, actual)
        if not formal.bounds:
            message = f"{formal.name} needs a bound; write {formal.name}: Any"
            raise TypeCheckError(formal.loc, "unbounded-type-parameter", message)
        bounds = tuple(trait_named(b, module.visible) for b in formal.bounds)
        closure = dict.fromkeys(
            b for bound in bounds for b in self.with_supertraits(bound)
        )
        return t.ParamType(formal.name, tuple(closure), actual)

    def rigid_parameters(
        self, types: Scope, module: t.Module, formals: tuple[ast.Formal, ...]
    ) -> dict[str, t.ParamType]:
        for formal in formals:
            if formal.name in types:
                raise TypeCheckError(
                    formal.loc,
                    "duplicate-name",
                    f"{formal.name} already names a type here; a type parameter"
                    " cannot take its name",
                )
        return {f.name: self.type_parameter(f, None, module) for f in formals}

    def with_supertraits(self, trait: t.TraitDecl) -> tuple[t.TraitDecl, ...]:
        return (trait, *self.supertraits(trait))

    def supertraits(self, trait: t.TraitDecl) -> tuple[t.TraitDecl, ...]:
        found: dict[t.TraitDecl, None] = {}
        pending = [trait_named(n, trait.module.visible) for n in trait.node.supers]
        while pending:
            super_ = pending.pop()
            if super_ is not trait and super_ not in found:
                found[super_] = None
                pending.extend(
                    trait_named(n, super_.module.visible) for n in super_.node.supers
                )
        return tuple(found)

    def caller_declaration(self, method: Method) -> ast.Def:
        """The declaration a caller checks against: a trait's, when it has one."""
        trait = method.impl.trait
        if trait is None:
            return method.node
        return next(m for m in trait.node.body if m.name == method.node.name)

    def declaring_module(self, method: Method, node: ast.Def) -> t.Module:
        if node in method.impl.node.def_list or method.impl.trait is None:
            return method.impl.module
        return method.impl.trait.module

    def lookup_method(
        self,
        receiver: t.Type,
        name: str,
        loc: Loc,
        module: t.Module,
        only: t.TraitDecl | None = None,
    ) -> Method | Builtin | Cast | None:
        """The type's own methods first, then its traits'. Only the impls in
        scope in the calling module are candidates, and every one of a tier is
        tried, so that two that both apply are reported. `only` names the one
        trait to look in, as `Trait.method(value)` asks."""
        for traits in (False, True):
            found = self.method_candidates(receiver, name, module, only, traits)
            if len(found) > 1:
                raise ambiguous_method_error(receiver, name, found, loc)
            if found:
                return found[0]
        return None

    def method_candidates(
        self,
        receiver: t.Type,
        name: str,
        module: t.Module,
        only: t.TraitDecl | None,
        traits: bool,
    ) -> tuple[Method | Builtin | Cast, ...]:
        found = tuple(
            m
            for impl in module.impls
            if (impl.trait is not None) == traits
            and (only is None or impl.trait is only)
            for m in self.impl_method(impl, receiver, name)
        )
        if not traits:
            return self.builtin_candidates(receiver, name, only) + found
        if isinstance(receiver, t.ParamType):
            return self.with_bound_methods(receiver, name, only, found)
        return found

    def builtin_candidates(
        self, receiver: t.Type, name: str, only: t.TraitDecl | None
    ) -> tuple[Builtin | Cast, ...]:
        found = next((m for m in builtin_methods(receiver) if m.name == name), None)
        pod = self.prelude_trait("Pod")
        if found is None and name == "cast" and self.implements(receiver, pod):
            return (Cast(receiver, pod),) if only in (None, pod) else ()
        return (found,) if found is not None and only is None else ()

    def with_bound_methods(
        self,
        receiver: t.ParamType,
        name: str,
        only: t.TraitDecl | None,
        found: tuple[Method, ...],
    ) -> tuple[Method, ...]:
        """A bound's method is its trait's impl for the parameter: an impl of
        that trait in scope is the same method, not another."""
        promised = tuple(
            m
            for m in self.bound_methods(receiver, name)
            if only is None or m.impl.trait is only
        )
        traits = {m.impl.trait for m in promised}
        return tuple(m for m in found if m.impl.trait not in traits) + promised

    def has_no_padding(self, type_: t.StructType | t.RecordType) -> bool:
        sizes = (
            0 if self.is_zero_size(f.type) else self.layout(f.type).size
            for f in self.fields(type_)
        )
        return sum(sizes) == (
            0 if self.is_zero_size(type_) else self.layout(type_).size
        )

    def require_pod(self, impl: t.ImplDecl, type_: t.Type) -> None:
        """A struct that says it is Pod: every field is, and no byte of the
        struct is padding, which would be read as data."""
        pod, loc, named = self.prelude_trait("Pod"), impl.node.loc, t.describe(type_)
        if impl.node.formals or not isinstance(type_, t.StructType):
            raise not_pod(loc, "only a struct with no type parameters can be Pod")
        for f in self.fields(type_):
            if not self.implements(f.type, pod):
                is_a = f"{named}.{f.name} is a {t.describe(f.type)}"
                raise not_pod(loc, f"{is_a}, which is not Pod")
        if not self.has_no_padding(type_):
            padded = f"{named} has padding between or after its fields"
            raise not_pod(loc, f"{padded}; order them so that none is needed")

    def prelude_trait(self, name: str) -> t.TraitDecl:
        trait = self.declarations.modules[modules.prelude().name].visible[name]
        assert isinstance(trait, t.TraitDecl)
        return trait

    def bound_methods(self, receiver: t.ParamType, name: str) -> tuple[Method, ...]:
        """A bound's method: from the impl of that trait for the type the
        parameter stands for, or from the trait itself while it stands for none."""
        actual = receiver.actual
        declaring = tuple(
            (trait, d)
            for trait in receiver.bounds
            for d in trait.node.body
            if d.name == name
        )
        if actual is None:
            return tuple(
                Method(receiver, d, self.bound_impl(trait), ())
                for trait, d in declaring
            )
        return tuple(
            replace(m, receiver=receiver)
            for trait, _ in declaring
            for impl in self.declarations.impls
            if impl.trait is trait
            for m in self.impl_method(impl, actual, name)
        )

    def bound_impl(self, trait: t.TraitDecl) -> t.ImplDecl:
        """What a bound promises before any type is known: an impl of the trait
        with no methods of its own, so a call sees the trait's declarations."""
        if trait not in self.requirements:
            loc = trait.node.loc
            node = ast.Impl(
                loc=loc,
                type=ast.IdType(loc=loc, name="Self"),
                trait=ast.IdType(loc=loc, name=trait.name),
            )
            self.requirements[trait] = t.ImplDecl(node, trait, trait.module)
        return self.requirements[trait]

    def impl_method(
        self, impl: t.ImplDecl, receiver: t.Type, name: str
    ) -> tuple[Method, ...]:
        defs = impl.node.def_list + (impl.trait.node.body if impl.trait else ())
        node = next((d for d in defs if d.name == name and d.body is not None), None)
        node = node or next((d for d in defs if d.name == name), None)
        if node is None:
            return ()
        bindings = self.match_impl(impl, receiver)
        return () if bindings is None else (Method(receiver, node, impl, bindings),)

    def match_impl(
        self, impl: t.ImplDecl, receiver: t.Type
    ) -> tuple[tuple[str, t.Type], ...] | None:
        """Bind the impl's type parameters to the receiver, or answer None
        where the impl does not apply: a bound the bindings do not satisfy
        makes it so."""
        bound = self.impl_bindings(impl, receiver)
        if bound is None or not self.bounds_hold(impl, bound):
            return None
        self.require_impl_holds(impl, receiver)
        return tuple((f.name, bound[f.name]) for f in impl.node.formals)

    def impl_bindings(
        self, impl: t.ImplDecl, receiver: t.Type
    ) -> Mapping[str, t.Type] | None:
        formals = impl.node.formals
        names = frozenset(f.name for f in formals)
        bound = bind_type_parameters(impl.node.type, receiver, names, {})
        if any(f.name not in bound for f in formals):
            return None
        try:
            header = resolve_type(impl.node.type, {**impl.module.visible, **bound})
        except TypeCheckError:
            return None
        return bound if header == receiver else None

    def bounds_hold(self, impl: t.ImplDecl, bound: Mapping[str, t.Type]) -> bool:
        return all(
            self.implements(bound[formal.name], trait_named(node, impl.module.visible))
            for formal in impl.node.formals
            for node in formal.bounds
        )

    def require_impl_holds(self, impl: t.ImplDecl, receiver: t.Type) -> None:
        """An impl that applies is held to what it claims: that a struct is
        Pod, and that the type has each trait the impl's trait requires."""
        pod, trait = self.prelude_trait("Pod"), impl.trait
        if trait is pod and impl.module is not pod.module:
            self.require_pod(impl, receiver)
        for super_ in self.supertraits(trait) if trait else ():
            if not self.implements(receiver, super_):
                assert trait is not None
                raise TypeCheckError(
                    impl.node.loc,
                    "unsatisfied-bound",
                    f"{t.describe(receiver)} implements {trait.name}"
                    f" but not {super_.name}, which it requires",
                )

    def resolve_bounded_type(self, node: ast.Type, scope: Scope) -> t.Type:
        type_ = resolve_type(node, scope)
        self.require_type_bounds(type_, node.loc)
        return type_

    def require_type_bounds(self, type_: t.Type, loc: Loc) -> None:
        match type_:
            case (
                t.StructType(declaration=declaration, arguments=arguments)
                | t.EnumType(declaration=declaration, arguments=arguments)
            ):
                self.require_bounds(
                    declaration.node.formals, arguments, loc, declaration.module
                )
                for argument in arguments:
                    self.require_type_bounds(argument, loc)
            case (
                t.ArrayType(element=element)
                | t.SpanType(element=element)
                | t.BoxType(element=element)
                | t.VecType(element=element)
            ):
                self.require_type_bounds(element, loc)
            case t.RecordType(fields=fields):
                for f in fields:
                    self.require_type_bounds(f.type, loc)
            case t.FnType(params=params, result=result):
                for part in (*params, result):
                    self.require_type_bounds(part, loc)
            case t.PrimitiveType() | t.ParamType() | t.LengthType():
                pass

    def with_rigid_parameters(
        self, types: Scope, module: t.Module, formals: tuple[ast.Formal, ...]
    ) -> Scope:
        return {**types, **self.rigid_parameters(types, module, formals)}

    def rigid_impl_type(self, impl: t.ImplDecl) -> t.Type:
        scope = self.with_rigid_parameters(
            impl.module.visible, impl.module, impl.node.formals
        )
        return resolve_type(impl.node.type, scope)

    def implements(self, type_: t.Type, trait: t.TraitDecl) -> bool:
        if trait.name == "Any":
            return True
        if isinstance(type_, t.ParamType) and trait in type_.bounds:
            return True
        if isinstance(type_, t.RecordType) and trait is self.prelude_trait("Pod"):
            return self.record_is_pod(type_)
        return self.some_impl_applies(type_, trait)

    def record_is_pod(self, type_: t.RecordType) -> bool:
        """No impl can be written for every record, so this rule is theirs."""
        pod = self.prelude_trait("Pod")
        return self.has_no_padding(type_) and all(
            self.implements(f.type, pod) for f in type_.fields
        )

    def some_impl_applies(self, type_: t.Type, trait: t.TraitDecl) -> bool:
        """Asking this again while asking it is an error."""
        key = (t.describe(type_, qualified=True), trait.qualified)
        if key in self.matching:
            raise TypeCheckError(
                trait.node.loc,
                "bound-cycle",
                f"whether {t.describe(type_)} implements {trait.name} depends on itself",
            )
        self.matching.add(key)
        try:
            return any(
                self.match_impl(impl, type_) is not None
                for impl in self.declarations.impls
                if impl.trait is trait
            )
        finally:
            self.matching.discard(key)

    def require_bounds(
        self,
        formals: tuple[ast.Formal, ...],
        arguments: tuple[t.Type, ...],
        loc: Loc,
        module: t.Module,
    ) -> None:
        require_kinds(formals, arguments, loc)
        for formal, argument in zip(formals, arguments, strict=True):
            for node in formal.bounds:
                trait = trait_named(node, module.visible)
                if not self.implements(argument, trait):
                    raise TypeCheckError(
                        loc,
                        "unsatisfied-bound",
                        f"{t.describe(argument)} does not implement {trait.name},"
                        f" which {formal.name} requires",
                    )

    @property
    def word(self) -> int:
        return 8 if self.pointer.valtype == "i64" else 4

    def is_zero_size(self, type_: t.Type) -> bool:
        """Unit, an array of none or of zero-size values, or a struct of them.

        A struct that holds itself is not, though it is never built: it is
        taken to be sized while its own fields are asked.
        """
        type_ = t.erase(type_)
        match type_:
            case t.PrimitiveType(name=name):
                return name == "Unit"
            case t.ArrayType(element=element):
                return type_.count == 0 or self.is_zero_size(element)
            case t.StructType() | t.RecordType():
                name = t.describe(type_, qualified=True)
                if name not in self.sizes:
                    self.sizes[name] = False
                    fields = self.fields(type_)
                    self.sizes[name] = all(self.is_zero_size(f.type) for f in fields)
                return self.sizes[name]
            case _:
                return False

    def layout(self, type_: t.Type) -> Layout:
        """The size and alignment of a value of the type in memory, as C would
        lay it out. A type that holds itself has no size."""
        type_ = t.erase(type_)
        name = t.describe(type_, qualified=True)
        if name in self.layouts:
            return self.layouts[name]
        if name in self.laying_out:
            assert isinstance(type_, t.StructType | t.EnumType)
            raise TypeCheckError(
                type_.declaration.node.loc,
                "infinite-size",
                f"{t.describe(type_)} holds itself, so it has no size;"
                " hold it behind `&`",
            )
        self.laying_out.add(name)
        self.layouts[name] = self.layout_by_kind(type_)
        self.laying_out.discard(name)
        return self.layouts[name]

    def layout_by_kind(self, type_: t.Type) -> Layout:
        word = self.word
        match type_:
            case t.PrimitiveType(name="Text") | t.SpanType():
                # The boxed array, an offset into it, and a count.
                return Layout(3 * word, word)
            case t.PrimitiveType(name="USize") | t.BoxType() | t.VecType():
                return Layout(word, word)

            case t.PrimitiveType(name=primitive):
                bytes_ = builtins.BITS[primitive] // 8
                return Layout(bytes_, max(bytes_, 1))
            case t.ArrayType(element=element):
                inner = self.layout(element)
                return Layout(type_.count * inner.stride, inner.align)
            case t.StructType() | t.RecordType():
                return self.layout_of_fields(self.fields(type_))
            case t.EnumType() if self.nullable_box(type_) is not None:
                return Layout(word, word)
            case t.EnumType():
                return self.enum_layout(type_)
            case t.FnType():
                # The table index of the code, then the environment.
                return Layout(2 * word, word)
            case t.ParamType() | t.LengthType():
                raise AssertionError("erased by the caller, and no value's type")

    def nullable_box(self, type_: t.Type) -> tuple[t.BoxType, int] | None:
        """An enum of two cases, one with nothing and one with a `Box` alone,
        is that box's pointer, or zero for the case with nothing, as Rust's
        `Option<Box<T>>` is. The box, and the tag of the case with nothing."""
        erased = t.erase(type_)
        if not isinstance(erased, t.EnumType):
            return None
        cases = self.cases(erased)
        if len(cases) != 2:
            return None
        for empty, full in ((0, 1), (1, 0)):
            fields = cases[full][1]
            if cases[empty][1] or len(fields) != 1:
                continue
            held = t.erase(fields[0].type)
            if isinstance(held, t.BoxType) and held.unique:
                return held, empty
        return None

    def is_linear(self, type_: t.Type) -> bool:
        """Whether a value of the type holds a `Box`, an `Arc` or a `Vec`,
        itself or in a part. Such a value is not copied: it is moved, taken
        apart, borrowed for a call, or cloned in writing, and it is dropped at
        its last use."""
        match t.erase(type_):
            case t.BoxType() | t.VecType():
                return True
            case t.ArrayType(element=element):
                return self.is_linear(element)
            case t.StructType() | t.RecordType() as whole:
                return any(self.is_linear(f.type) for f in self.fields(whole))
            case t.EnumType() as whole:
                cases = self.cases(whole)
                return any(
                    self.is_linear(f.type) for _, fields in cases for f in fields
                )
            case _:
                return False

    def enum_layout(self, type_: t.EnumType) -> Layout:
        """A tag, then room for the largest case."""
        cases = tuple(self.layout_of_fields(fields) for _, fields in self.cases(type_))
        align = max(TAG_BYTES, *(c.align for c in cases))
        size = round_up(TAG_BYTES, align) + max(c.size for c in cases)
        return Layout(round_up(size, align), align)

    def layout_of_fields(self, fields: tuple[t.Field, ...]) -> Layout:
        return self.layout_in_sequence(tuple(f.type for f in fields))[1]

    def size(self, type_: t.Type) -> int:
        return 0 if self.is_zero_size(type_) else self.layout(type_).size

    def stride(self, type_: t.Type) -> int:
        return 0 if self.is_zero_size(type_) else self.layout(type_).stride

    def layout_in_sequence(
        self, types: tuple[t.Type, ...]
    ) -> tuple[tuple[int, ...], Layout]:
        """Where each of some values sits when they are stored one after
        another, each at its own alignment, and the layout of the whole."""
        offsets: list[int] = []
        size, align = 0, 1
        for type_ in types:
            inner = Layout(0, 1) if self.is_zero_size(type_) else self.layout(type_)
            size = round_up(size, inner.align)
            offsets.append(size)
            size += inner.size
            align = max(align, inner.align)
        return tuple(offsets), Layout(round_up(size, align), align)

    def payload_offset(self, type_: t.EnumType) -> int:
        return round_up(TAG_BYTES, self.layout(type_).align)

    def cases(self, type_: t.EnumType) -> tuple[tuple[str, tuple[t.Field, ...]], ...]:
        if type_ not in self.enum_cases:
            self.enum_cases[type_] = tuple(
                (c.name, self.resolve_fields(type_, c.fields))
                for c in type_.declaration.node.cases
            )
        return self.enum_cases[type_]

    def fields(self, type_: t.Type) -> tuple[t.Field, ...]:
        match type_:
            case t.StructType():
                if type_ not in self.struct_fields:
                    self.struct_fields[type_] = self.resolve_fields(
                        type_, type_.declaration.node.field_list
                    )
                return self.struct_fields[type_]
            case t.RecordType(fields=fields):
                return fields
            case _:
                return ()

    def resolve_fields(
        self, type_: t.StructType | t.EnumType, fields: tuple[ast.Field, ...]
    ) -> tuple[t.Field, ...]:
        declaration = type_.declaration
        formals = (f.name for f in declaration.node.formals)
        arguments = dict(zip(formals, type_.arguments, strict=True))
        scope = {**declaration.module.visible, **arguments}
        return tuple(
            t.Field(
                f.declaration.name, self.resolve_bounded_type(f.declaration.type, scope)
            )
            for f in fields
        )

    def rigid_declared_type(
        self, module: t.Module, node: ast.Struct | ast.Enum
    ) -> t.StructType | t.EnumType:
        declaration = module.visible[node.name]
        formals = self.rigid_parameters(module.visible, module, node.formals)
        arguments = tuple(formals.values())
        if isinstance(declaration, t.StructDecl):
            return t.StructType(declaration, arguments)
        assert isinstance(declaration, t.EnumDecl)
        return t.EnumType(declaration, arguments)

    def impl_declared_by(self, node: ast.Impl) -> t.ImplDecl:
        return next(i for i in self.declarations.impls if i.node is node)

    def method_scope(self, method: Method, arguments: tuple[t.Type, ...]) -> Scope:
        """What type names mean in a method's body at its type arguments. Each
        type parameter is a type of its own there."""
        impl, home = method.impl, self.declaring_module(method, method.node)
        of_impl = {
            f.name: self.type_parameter(f, actual, impl.module)
            for f, (_, actual) in zip(impl.node.formals, method.bindings, strict=True)
        }
        own = {
            f.name: self.type_parameter(f, actual, home)
            for f, actual in zip(method.node.formals, arguments, strict=True)
        }
        outer = {**home.visible, **of_impl}
        return {**outer, "Self": self.self_type(method, outer), **own}

    def self_type(self, method: Method, scope: Scope) -> t.Type:
        """`Self` is the impl's type in an impl's method. In a trait's own
        method it is a type of its own, which stands for the receiver."""
        impl = method.impl
        if method.node in impl.node.def_list:
            return resolve_type(impl.node.type, scope)
        assert impl.trait is not None
        return t.ParamType("Self", self.with_supertraits(impl.trait), method.receiver)


@dataclass(frozen=True)
class Method:
    """A method found for a receiver, with the type arguments its impl matched."""

    receiver: t.Type
    node: ast.Def
    impl: t.ImplDecl
    bindings: tuple[tuple[str, t.Type], ...]

    @property
    def name(self) -> str:
        trait = self.impl.trait
        via = f" as {trait.qualified}" if trait is not None else ""
        return f"{t.describe(self.receiver, qualified=True)}{via}.{self.node.name}"


@dataclass(frozen=True)
class Builtin:
    """A method the compiler supplies, as `span.len()` is."""

    name: str
    receiver: t.Type
    result: t.Type
    params: tuple[t.Type, ...] = ()
    static: bool = False


@dataclass(frozen=True)
class Cast:
    """`value.cast::<To>()`, before `To` is known."""

    receiver: t.Type
    trait: t.TraitDecl


def builtin_methods(receiver: t.Type) -> tuple[Builtin, ...]:
    match receiver:
        case t.PrimitiveType(name="Text"):
            return (
                Builtin("utf8", receiver, builtins.BYTES),
                Builtin("concat", receiver, t.TEXT, (t.TEXT,)),
            )
        case t.ArrayType(element=element):
            return (
                Builtin("len", receiver, t.USIZE),
                Builtin("span", receiver, t.SpanType(element)),
            )
        case t.BoxType(element=t.ArrayType(element=element)):
            return (
                Builtin("span", receiver, t.SpanType(element)),
                Builtin("clone", receiver, receiver),
            )
        case t.VecType(element=element):
            return (
                Builtin("len", receiver, t.USIZE),
                Builtin("set", receiver, receiver, (t.USIZE, element)),
                Builtin("map", receiver, receiver, (t.FnType((element,), element),)),
                Builtin("filter", receiver, receiver, (t.FnType((element,), t.BOOL),)),
                Builtin("clone", receiver, receiver),
            )
        case t.BoxType(element=element, unique=True):
            return (
                Builtin("unbox", receiver, element),
                Builtin("map", receiver, receiver, (t.FnType((element,), element),)),
                Builtin("clone", receiver, receiver),
            )
        case t.BoxType():
            return (Builtin("clone", receiver, receiver),)
        case t.SpanType(element=element):
            each = t.FnType((t.USIZE,), element)
            return (
                Builtin("make", receiver, receiver, (t.USIZE, each), static=True),
                Builtin("len", receiver, t.USIZE),
                Builtin("subspan", receiver, receiver, (t.USIZE, t.USIZE)),
            )
        case _:
            return ()


def not_pod(loc: Loc, message: str) -> TypeCheckError:
    return TypeCheckError(loc, "not-pod", message)


def ambiguous_method_error(
    receiver: t.Type,
    name: str,
    found: tuple[Method | Builtin | Cast, ...],
    loc: Loc,
) -> TypeCheckError:
    places = ", ".join(
        m.impl.node.loc.as_link() if isinstance(m, Method) else "builtin" for m in found
    )
    return TypeCheckError(
        loc, "ambiguous-method", f"{t.describe(receiver)}.{name} is ambiguous: {places}"
    )


def const_parameter(formal: ast.Formal, actual: t.Type | None) -> t.ParamType:
    assert formal.type is not None
    if formal.type != ast.PrimitiveType(loc=formal.type.loc, name="USize"):
        message = f"a const parameter is a USize for now: {formal.name}: USize"
        raise TypeCheckError(formal.type.loc, "type-mismatch", message)
    return t.ParamType(formal.name, (), actual, const=True)


def lookup_type(scope: Scope, name: str, loc: Loc) -> t.Type | t.Declaration:
    if name not in scope:
        raise TypeCheckError(loc, "missing-symbol", f"unknown type {name!r}")
    return scope[name]


@dataclass(frozen=True)
class Layout:
    size: int
    align: int

    @property
    def stride(self) -> int:
        """How far apart two of these are in an array."""
        return round_up(self.size, self.align)


#
# Declarations
#


def outside_library(sources: tuple[modules.Source, ...]) -> tuple[modules.Source, ...]:
    for s in sources:
        if modules.in_library(s.name):
            raise UserError(
                s.file.loc,
                "duplicate-name",
                f"a module cannot be named {s.name}: `common` and the names"
                " under it are the common library's",
            )
    return sources


def declare_visible_names(
    sources: tuple[modules.Source, ...],
    declared: Mapping[str, t.Module],
    own: Mapping[str, Mapping[str, t.Declaration]],
) -> None:
    named: dict[str, Mapping[str, Named]] = {
        s.name: {**own[s.name], **declare_constants(s.file, declared[s.name])}
        for s in sources
    }
    exported = {s.name: exported_names(s.file, named[s.name]) for s in sources}
    for s in sources:
        for name, seen in visible_names(s, named, exported).items():
            if isinstance(seen, t.ConstDecl):
                declared[s.name].constants[name] = seen
            else:
                declared[s.name].visible[name] = seen


def bring_impls_into_scope(
    declared: tuple[t.Module, ...],
    impls: tuple[t.ImplDecl, ...],
    own: Mapping[str, Mapping[str, t.Declaration]],
) -> None:
    """A module sees the impls under every name visible in it. A builtin type
    is in scope everywhere, and so are its own methods."""
    bundles = bundle_impls(impls, own)
    for module in declared:
        for declaration in dict.fromkeys(module.visible.values()):
            module.impls.extend(bundles[declaration].impls)
        module.impls.extend(i for i in impls if is_builtin_impl(i.node))


def declare_names(file: ast.File, module: t.Module) -> dict[str, t.Declaration]:
    named = tuple(n for n in file.definitions if not isinstance(n, ast.Impl))
    require_unique_names(tuple((n.name, n.loc) for n in named), "definition")
    return {node.name: declare_name(node, module) for node in named}


def declare_name(
    node: ast.Struct | ast.Enum | ast.Trait, module: t.Module
) -> t.Declaration:
    require_free_type_name(node.name, node.loc)
    if isinstance(node, ast.Trait):
        require_unique_members(node.body)
        return t.TraitDecl(node, module)
    require_unique_names(tuple((f.name, f.loc) for f in node.formals), "type parameter")
    if isinstance(node, ast.Struct):
        require_unique_fields(node.field_list)
        return t.StructDecl(node, module)
    require_unique_names(tuple((c.name, c.loc) for c in node.cases), "case")
    for case in node.cases:
        require_unique_fields(case.fields)
    return t.EnumDecl(node, module)


def require_unique_fields(fields: tuple[ast.Field, ...]) -> None:
    require_unique_names(tuple((f.declaration.name, f.loc) for f in fields), "field")


def declare_constants(file: ast.File, module: t.Module) -> dict[str, t.ConstDecl]:
    """The consts a module declares. Their names are lower case, so none is a
    type's."""
    require_unique_names(tuple((c.name, c.loc) for c in file.constants), "const")
    return {c.name: t.ConstDecl(c, module) for c in file.constants}


def exported_names(file: ast.File, own: Mapping[str, Named]) -> Mapping[str, Named]:
    names = tuple((n, e.loc) for e in file.exports for n in e.names)
    for name, loc in names:
        if name not in own:
            raise TypeCheckError(
                loc, "missing-symbol", f"{name} is not declared in this module"
            )
    return {name: own[name] for name, _ in names}


def imported_names(source: modules.Source) -> tuple[tuple[str, tuple[str, ...]], ...]:
    """Each module a module imports from, and the names it imports; the prelude
    is imported whole by every other module."""
    prelude = modules.prelude()
    implicit = (
        ()
        if source.name == prelude.name
        else ((prelude.name, tuple(n for e in prelude.file.exports for n in e.names)),)
    )
    return implicit + tuple((i.module, i.names) for i in source.file.imports)


def visible_names(
    source: modules.Source,
    own: Mapping[str, Mapping[str, Named]],
    exported: Mapping[str, Mapping[str, Named]],
) -> Mapping[str, Named]:
    """What a module declares, then what it imports; a name may be seen once."""
    seen: dict[str, Named] = dict(own[source.name])
    locs = {i.module: i.loc for i in source.file.imports}
    for module, names in imported_names(source):
        loc = locs.get(module, source.file.loc)
        if module not in exported:
            raise TypeCheckError(loc, "missing-module", f"no module {module}")
        for name in names:
            if name not in exported[module]:
                message = f"{module} does not export {name}"
                raise TypeCheckError(loc, "missing-symbol", message)
            if name in seen:
                raise already_named(name, seen[name], locs.get(module))
            seen[name] = exported[module][name]
    return seen


def already_named(name: str, first: Named, written: Loc | None) -> TypeCheckError:
    """The prelude is imported without being written: its error points at
    the declaration that takes one of its names."""
    if written is not None:
        return TypeCheckError(written, "duplicate-name", f"{name} is already named")
    message = f"{name} is already named by the prelude"
    return TypeCheckError(first.node.loc, "duplicate-name", message)


def declare_impl(node: ast.Impl, module: t.Module) -> t.ImplDecl:
    require_unique_members(node.def_list)
    require_one_import_per_extern(node)
    require_parameters_in_type(node)
    trait = None if node.trait is None else trait_named(node.trait, module.visible)
    require_impl_at_home(node, trait, module)
    if trait is not None:
        require_exactly_abstract_methods(node, trait)
    return t.ImplDecl(node, trait, module)


def require_one_import_per_extern(node: ast.Impl) -> None:
    """The host supplies one function for an import, not one per type."""
    for d in node.def_list:
        if d.link_name is not None and (d.formals or node.formals):
            raise TypeCheckError(
                d.loc,
                "extern-signature",
                "an extern def takes no type parameters, and neither does its impl",
            )


def require_parameters_in_type(node: ast.Impl) -> None:
    require_unique_names(tuple((f.name, f.loc) for f in node.formals), "type parameter")
    mentioned = type_names_mentioned(node.type)
    for formal in node.formals:
        if formal.name not in mentioned:
            message = f"{formal.name} does not appear in the impl's type"
            raise TypeCheckError(formal.loc, "unconstrained-type-parameter", message)


def require_impl_at_home(
    node: ast.Impl, trait: t.TraitDecl | None, module: t.Module
) -> None:
    """An impl lives in the module that declares its type or its trait."""
    written = node.type
    head = module.visible.get(written.name) if isinstance(written, ast.IdType) else None
    of_type = isinstance(head, t.StructDecl | t.EnumDecl) and head.module is module
    of_trait = trait is not None and trait.module is module
    of_builtin = is_builtin_impl(node) and module.name == modules.prelude().name
    if not (of_type or of_trait or of_builtin):
        message = "an impl belongs in the module of its type or of its trait"
        raise TypeCheckError(node.loc, "orphan-impl", message)


def require_exactly_abstract_methods(node: ast.Impl, trait: t.TraitDecl) -> None:
    """An impl of a trait defines its abstract methods and overrides nothing."""
    members = {m.name: m for m in trait.node.body}
    for d in node.def_list:
        if d.name not in members:
            raise TypeCheckError(
                d.loc, "not-a-trait-method", f"{d.name} is not a method of {trait.name}"
            )
        if members[d.name].body is not None:
            raise TypeCheckError(
                d.loc, "override", f"{d.name} would override {trait.name}.{d.name}"
            )
    defined = {d.name for d in node.def_list}
    for name, member in members.items():
        if member.body is None and name not in defined:
            raise TypeCheckError(
                node.loc, "missing-implementation", f"this impl does not define {name}"
            )


def bundle_impls(
    impls: tuple[t.ImplDecl, ...],
    own: Mapping[str, Mapping[str, t.Declaration]],
) -> Mapping[t.Declaration, t.Bundle]:
    """Group each impl under its trait, wherever it is written; a type's own
    impl, the anonymous trait of the type, goes with the type."""
    groups: dict[t.Declaration, list[t.ImplDecl]] = {
        d: [] for declarations in own.values() for d in declarations.values()
    }
    for impl in impls:
        if impl.trait is not None:
            groups[impl.trait].append(impl)
        elif isinstance(impl.node.type, ast.IdType):
            head = impl.module.visible[impl.node.type.name]
            groups[head].append(impl)
    return {d: t.Bundle(d.name, d, tuple(group)) for d, group in groups.items()}


def is_builtin_impl(node: ast.Impl) -> bool:
    """Whether an impl gives a builtin type methods of its own, as
    `impl Text =` does. No module declares such a type, so only the prelude
    may, and the methods are in scope wherever the type is: everywhere."""
    return node.trait is None and not isinstance(node.type, ast.IdType)


def require_free_type_name(name: str, loc: Loc) -> None:
    """No declaration or type parameter takes a builtin type's name, which
    would go on meaning the builtin wherever a type is written."""
    if name in BUILTIN_TYPE_NAMES:
        raise TypeCheckError(
            loc, "duplicate-name", f"{name} is a type already; choose another name"
        )


def require_unique_members(defs: tuple[ast.Def, ...]) -> None:
    require_unique_names(tuple((d.name, d.loc) for d in defs), "method")
    for d in defs:
        require_unique_names(tuple((p.name, p.loc) for p in d.params), "parameter")
        require_unique_names(
            tuple((f.name, f.loc) for f in d.formals), "type parameter"
        )


def trait_named(
    node: ast.Type,
    types: Mapping[str, t.Declaration],
) -> t.TraitDecl:
    if isinstance(node, ast.IdType) and node.name not in types:
        raise TypeCheckError(node.loc, "missing-symbol", f"unknown trait {node.name!r}")
    found = types.get(node.name) if isinstance(node, ast.IdType) else None
    if not isinstance(found, t.TraitDecl) or (
        isinstance(node, ast.IdType) and node.arguments
    ):
        raise TypeCheckError(node.loc, "not-a-trait", "expected a trait")
    return found


def type_names_mentioned(node: ast.Type) -> frozenset[str]:
    match node:
        case ast.IdType(name=name, arguments=arguments):
            return frozenset((name,)).union(*map(type_names_mentioned, arguments))
        case ast.Const(value=str() as name):
            return frozenset((name,))
        case ast.ArrayType(element=element, length=length):
            named = type_names_mentioned(length) if length else frozenset[str]()
            return type_names_mentioned(element) | named
        case ast.BoxType(element=element):
            return type_names_mentioned(element)
        case ast.RecordType(fields=fields):
            return frozenset[str]().union(
                *(type_names_mentioned(p.type) for p in fields)
            )
        case ast.FnType(params=params, result=result):
            return frozenset[str]().union(*map(type_names_mentioned, (*params, result)))
        case _:
            return frozenset()


#
# Derived impls
#


def definitions_with_derived(
    file: ast.File,
) -> tuple[ast.Struct | ast.Enum | ast.Trait | ast.Impl, ...]:
    """A file's definitions, each struct or enum followed by the impls its
    `derive(...)` asks for, written out as source would write them."""
    return tuple(
        definition
        for node in file.definitions
        for definition in (node, *derived_impls(node))
    )


def derived_impls(
    node: ast.Struct | ast.Enum | ast.Trait | ast.Impl,
) -> tuple[ast.Impl, ...]:
    if not isinstance(node, ast.Struct | ast.Enum):
        return ()
    return tuple(derive_impl(node, trait) for trait in node.derives)


def derive_impl(node: ast.Struct | ast.Enum, trait: ast.IdType) -> ast.Impl:
    """`impl T: Trait` for the type, each type parameter bounded by the trait
    too. A const parameter has no bounds, and is named as a length is."""
    loc = trait.loc
    formals = tuple(
        f if f.type else replace(f, bounds=(*f.bounds, trait)) for f in node.formals
    )
    arguments = tuple(
        ast.Const(loc=loc, value=f.name) if f.type else ast.IdType(loc=loc, name=f.name)
        for f in node.formals
    )
    head = ast.IdType(loc=loc, name=node.name, arguments=arguments)
    defs = derived_methods(node, trait)
    return ast.Impl(loc=loc, formals=formals, trait=trait, type=head, def_list=defs)


def derived_methods(
    node: ast.Struct | ast.Enum, trait: ast.IdType
) -> tuple[ast.Def, ...]:
    match trait.name:
        case "PartialEq":
            return (equality_method(node, trait.loc),)
        case "Eq" | "Pod":
            return ()
        case _:
            message = f"{trait.name} cannot be derived"
            raise TypeCheckError(trait.loc, "not-derivable", message)


def equality_method(node: ast.Struct | ast.Enum, loc: Loc) -> ast.Def:
    """`eq` compares field by field, or case then its fields."""
    other = ast.Param(loc=loc, name="other", type=ast.IdType(loc=loc, name="Self"))
    if isinstance(node, ast.Struct):
        body = struct_equality(node, loc)
    else:
        body = enum_equality(node, loc)
    return ast.Def(
        loc=loc,
        name="eq",
        has_self=True,
        params=(other,),
        return_type=ast.PrimitiveType(loc=loc, name="Bool"),
        body=body,
    )


def struct_equality(node: ast.Struct, loc: Loc) -> ast.Expr:
    names = tuple(f.declaration.name for f in node.field_list)
    pairs = tuple(
        (field_read("self", name, loc), field_read("other", name, loc))
        for name in names
    )
    return all_equal(pairs, loc)


def enum_equality(node: ast.Enum, loc: Loc) -> ast.Expr:
    alone = len(node.cases) == 1
    arms = tuple(case_equality(node.name, case, alone, loc) for case in node.cases)
    return ast.MatchExpr(loc=loc, value=ast.LidExpr(loc=loc, name="self"), arms=arms)


def case_equality(enum: str, case: ast.EnumCase, alone: bool, loc: Loc) -> ast.MatchArm:
    """`| E.C { f = l } -> match other with | E.C { f = r } -> l == r | _ -> false`

    An enum's only case needs no `| _ -> false`, which nothing would reach.
    """
    pairs = tuple(
        (bound_field("left", case, f, loc), bound_field("right", case, f, loc))
        for f in case.fields
    )
    right = case_pattern(enum, case, "right", loc)
    same = ast.MatchArm(loc=loc, pattern=right, body=all_equal(pairs, loc))
    never = ast.MatchArm(
        loc=loc,
        pattern=ast.WildcardPattern(loc=loc),
        body=ast.BoolExpr(loc=loc, value=False),
    )
    arms = (same,) if alone else (same, never)
    inner = ast.MatchExpr(loc=loc, value=ast.LidExpr(loc=loc, name="other"), arms=arms)
    return ast.MatchArm(
        loc=loc, pattern=case_pattern(enum, case, "left", loc), body=inner
    )


def case_pattern(enum: str, case: ast.EnumCase, side: str, loc: Loc) -> ast.CasePattern:
    """A case's pattern that binds each field to a name of its side's."""
    fields = tuple(
        ast.FieldPattern(
            loc=loc,
            name=f.declaration.name,
            pattern=ast.BindPattern(loc=loc, name=side_name(side, case, f)),
        )
        for f in case.fields
    )
    return ast.CasePattern(loc=loc, type=enum, case=case.name, fields=fields)


def bound_field(side: str, case: ast.EnumCase, f: ast.Field, loc: Loc) -> ast.Expr:
    return ast.LidExpr(loc=loc, name=side_name(side, case, f))


def side_name(side: str, case: ast.EnumCase, f: ast.Field) -> str:
    """Derived code all stands at the attribute, and a local is named where
    it is bound, so each case's bindings carry the case's name to stay apart."""
    return f"{side}_{case.name}_{f.declaration.name}"


def field_read(name: str, field_name: str, loc: Loc) -> ast.Expr:
    return ast.DotExpr(
        loc=loc, receiver=ast.LidExpr(loc=loc, name=name), member=field_name
    )


def all_equal(pairs: tuple[tuple[ast.Expr, ast.Expr], ...], loc: Loc) -> ast.Expr:
    """`a0 == b0 and a1 == b1 and ..`, or `true` when there is nothing to compare."""
    tests = tuple(
        ast.BinaryExpr(loc=loc, left=a, operator="==", right=b) for a, b in pairs
    )
    if not tests:
        return ast.BoolExpr(loc=loc, value=True)
    return reduce(
        lambda acc, test: ast.BinaryExpr(loc=loc, left=acc, operator="and", right=test),
        tests[1:],
        tests[0],
    )


#
# Types from syntax
#


def resolve_type(node: ast.Type, scope: Scope) -> t.Type:
    match node:
        case ast.Const():
            return resolve_length(node, scope)
        case ast.PrimitiveType(name=name):
            return t.PrimitiveType(name)

        case ast.BoxType(element=element, kind="vec"):
            return t.VecType(resolve_type(element, scope))
        case ast.BoxType(element=element):
            return t.BoxType(resolve_type(element, scope), node.kind == "unique")
        case ast.ArrayType(element=element, length=None):
            return t.SpanType(resolve_type(element, scope))
        case ast.ArrayType(element=element, length=ast.Const() as length):
            return t.ArrayType(
                resolve_type(element, scope), resolve_length(length, scope)
            )
        case ast.RecordType():
            return resolve_record_type(node, scope)
        case ast.FnType(params=params, result=result):
            return t.FnType(
                tuple(resolve_type(p, scope) for p in params),
                resolve_type(result, scope),
            )
        case ast.IdType():
            return resolve_named_type(node, scope)
        case _:
            raise NotImplementedError()


def resolve_result_type(node: ast.Def, scope: Scope) -> t.Type:
    """A def that writes no result type answers Unit."""
    if node.return_type is None:
        return t.UNIT
    return resolve_type(node.return_type, scope)


def resolve_record_type(node: ast.RecordType, scope: Scope) -> t.RecordType:
    require_unique_names(tuple((p.name, p.loc) for p in node.fields), "field")
    fields = (t.Field(p.name, resolve_type(p.type, scope)) for p in node.fields)
    return t.RecordType(tuple(sorted(fields, key=lambda f: f.name)))


def resolve_named_type(node: ast.IdType, scope: Scope) -> t.Type:
    found = lookup_type(scope, node.name, node.loc)
    arguments = tuple(resolve_type(a, scope) for a in node.arguments)
    match found:
        case t.StructDecl() | t.EnumDecl():
            return declared_type(found, arguments, node)
        case t.TraitDecl():
            raise TypeCheckError(
                node.loc, "trait-as-type", f"{node.name} is a trait, not a type"
            )
        case _ if arguments:
            raise TypeCheckError(
                node.loc, "type-argument-count", f"{node.name} takes no type arguments"
            )
        case _:
            return found


def declared_type(
    declaration: t.StructDecl | t.EnumDecl,
    arguments: tuple[t.Type, ...],
    node: ast.IdType,
) -> t.StructType | t.EnumType:
    formals = declaration.node.formals
    if len(arguments) != len(formals):
        message = f"{node.name} expects {len(formals)} type arguments"
        raise TypeCheckError(node.loc, "type-argument-count", message)
    require_kinds(formals, arguments, node.loc)
    if isinstance(declaration, t.StructDecl):
        return t.StructType(declaration, arguments)
    return t.EnumType(declaration, arguments)


def resolve_length(node: ast.Const, scope: Scope) -> t.LengthType | t.ParamType:
    """A length where a type argument stands: a number, or a const parameter
    by its name, which inside its own body is the parameter itself."""
    value = node.value
    if isinstance(value, int):
        if not 0 <= value < 2**31:
            raise TypeCheckError(
                node.loc, "array-too-long", f"an array cannot hold {value} values"
            )
        return t.LengthType(value)
    found = scope.get(value)
    if isinstance(found, t.LengthType) or (
        isinstance(found, t.ParamType) and found.const
    ):
        return found
    message = f"unknown length {value!r}: a length is a number or a const parameter"
    raise TypeCheckError(node.loc, "missing-symbol", message)


def is_length(type_: t.Type) -> bool:
    return isinstance(type_, t.LengthType) or (
        isinstance(type_, t.ParamType) and type_.const
    )


def require_kinds(
    formals: tuple[ast.Formal, ...], arguments: tuple[t.Type, ...], loc: Loc
) -> None:
    """A const parameter takes a length, and a type parameter takes a type."""
    for formal, argument in zip(formals, arguments, strict=True):
        if (formal.type is not None) != is_length(argument):
            wants = "a length" if formal.type is not None else "a type"
            message = f"{formal.name} takes {wants}, not {t.describe(argument)}"
            raise TypeCheckError(loc, "type-mismatch", message)


def bind_type_parameters(
    pattern: ast.Type,
    actual: t.Type,
    formals: frozenset[str],
    bound: Mapping[str, t.Type],
) -> Mapping[str, t.Type]:
    match pattern, actual:
        case ((ast.IdType(name=name) | ast.Const(value=str() as name)), _) if (
            name in formals
        ):
            return bound if name in bound else {**bound, name: actual}
        case ast.IdType(arguments=patterns), t.StructType(
            arguments=actuals
        ) | t.EnumType(arguments=actuals) if len(patterns) == len(actuals):
            return reduce(
                lambda acc, pair: bind_type_parameters(pair[0], pair[1], formals, acc),
                zip(patterns, actuals, strict=True),
                bound,
            )
        case ast.BoxType(element=element), t.BoxType():
            return bind_type_parameters(element, actual.element, formals, bound)
        case ast.ArrayType(element=element, length=None), t.SpanType():
            return bind_type_parameters(element, actual.element, formals, bound)
        case ast.ArrayType(element=element, length=ast.Const() as written), (
            t.ArrayType()
        ):
            bound = bind_type_parameters(element, actual.element, formals, bound)
            return bind_type_parameters(written, actual.length, formals, bound)
        case ast.FnType(params=params, result=result), t.FnType() if len(params) == len(
            actual.params
        ):
            return reduce(
                lambda acc, pair: bind_type_parameters(pair[0], pair[1], formals, acc),
                zip((*params, result), (*actual.params, actual.result), strict=True),
                bound,
            )
        case ast.RecordType(fields=fields), t.RecordType():
            types = {f.name: f.type for f in actual.fields}
            return reduce(
                lambda acc, p: (
                    bind_type_parameters(p.type, types[p.name], formals, acc)
                    if p.name in types
                    else acc
                ),
                fields,
                bound,
            )
        case _:
            return bound


#
# Shared helpers
#


TAG_BYTES = 4


def round_up(value: int, to: int) -> int:
    return (value + to - 1) // to * to


def require_unique_names(names: tuple[tuple[str, Loc], ...], what: str) -> None:
    seen: set[str] = set()
    for name, loc in names:
        if name in seen:
            raise TypeCheckError(loc, "duplicate-name", f"duplicate {what} {name!r}")
        seen.add(name)


BUILTIN_TYPE_NAMES = frozenset(
    (
        *builtins.VALTYPES,
        *("USize", "Text", "Fn", "Self", "Arr", "Span", "Arc", "Box", "Vec"),
    )
)
