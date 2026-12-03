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
    "bind_formals",
    "declare",
    "lookup_type",
    "mentioned_names",
    "resolve",
    "round_up",
    "trait_named",
    "unique",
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
    """Name what each module declares, exports and imports, and check its impls."""
    library = modules.library()
    for s in sources:
        if modules.in_library(s.name):
            raise UserError(
                s.file.loc,
                "duplicate-name",
                f"a module cannot be named {s.name}: `common` and the names"
                " under it are the common library's",
            )
    sources = (*library, *sources)
    declared = {s.name: t.Module(s.name) for s in sources}
    own = {s.name: declare_names(s.file, declared[s.name]) for s in sources}
    named: dict[str, Mapping[str, Named]] = {
        s.name: {**own[s.name], **declare_constants(s.file, declared[s.name])}
        for s in sources
    }
    exported = {s.name: exports(s.file, named[s.name]) for s in sources}
    for s in sources:
        for name, seen in visible(s, named, exported).items():
            if isinstance(seen, t.ConstDecl):
                declared[s.name].constants[name] = seen
            else:
                declared[s.name].visible[name] = seen
    written = {s.name: with_derived(s.file) for s in sources}
    impls = {
        s.name: tuple(
            declare_impl(n, declared[s.name])
            for n in written[s.name]
            if isinstance(n, ast.Impl)
        )
        for s in sources
    }
    every = tuple(i for group in impls.values() for i in group)
    bundles = bundle(every, own)
    for s in sources:
        scope = declared[s.name]
        for declaration in dict.fromkeys(scope.visible.values()):
            scope.impls.extend(bundles[declaration].impls)
        # A builtin type is in scope everywhere, and so are its own methods.
        scope.impls.extend(i for i in every if is_builtin_impl(i.node))
    definitions = tuple((declared[s.name], n) for s in sources for n in written[s.name])
    return Declarations(declared, every, definitions)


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

    def parameter(
        self, formal: ast.Formal, actual: t.Type | None, module: t.Module
    ) -> t.ParamType:
        check_type_name(formal.name, formal.loc)
        if formal.type is not None:
            return const_parameter(formal, actual)
        if not formal.bounds:
            raise TypeCheckError(
                formal.loc,
                "unbounded-type-parameter",
                f"{formal.name} needs a bound; write {formal.name}: Any",
            )
        bounds = tuple(trait_named(b, module.visible) for b in formal.bounds)
        closure = dict.fromkeys(b for bound in bounds for b in self.required(bound))
        return t.ParamType(formal.name, tuple(closure), actual)

    def parameters(
        self, types: Scope, module: t.Module, formals: tuple[ast.Formal, ...]
    ) -> dict[str, t.ParamType]:
        """Each type parameter as a type of its own that stands for nothing."""
        for formal in formals:
            if formal.name in types:
                raise TypeCheckError(
                    formal.loc,
                    "duplicate-name",
                    f"{formal.name} already names a type here; a type parameter"
                    " cannot take its name",
                )
        return {f.name: self.parameter(f, None, module) for f in formals}

    def required(self, trait: t.TraitDecl) -> tuple[t.TraitDecl, ...]:
        """A trait and every trait it requires: what a bound of it promises."""
        return (trait, *self.supertraits(trait))

    def supertraits(self, trait: t.TraitDecl) -> tuple[t.TraitDecl, ...]:
        """Every trait a trait requires, directly or through another."""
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

    def view(self, method: Method) -> ast.Def:
        """The declaration a caller checks against: a trait's, when it has one."""
        trait = method.impl.trait
        if trait is None:
            return method.node
        return next(m for m in trait.node.body if m.name == method.node.name)

    def caller_signature(
        self, method: Method, arguments: tuple[t.Type, ...]
    ) -> tuple[tuple[t.Type, ...], t.Type]:
        """Parameter and result types in the caller's terms, not erased."""
        view = self.view(method)
        own = zip((f.name for f in view.formals), arguments, strict=True)
        scope = {
            **self.home(method, view).visible,
            **dict(method.bindings),
            "Self": method.receiver,
            **dict(own),
        }
        parameters = tuple(resolve(p.type, scope) for p in view.params)
        result = (
            t.UNIT if view.return_type is None else resolve(view.return_type, scope)
        )
        return parameters, result

    def home(self, method: Method, node: ast.Def) -> t.Module:
        """Where a method's declaration is written: its impl, or its trait's body."""
        if node in method.impl.node.def_list or method.impl.trait is None:
            return method.impl.module
        return method.impl.trait.module

    def lookup(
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
            found = self.candidates(receiver, name, module, only, traits)
            if len(found) > 1:
                raise ambiguous(receiver, name, found, loc)
            if found:
                return found[0]
        return None

    def candidates(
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
            for m in self.offer(impl, receiver, name)
        )
        if not traits:
            return self.supplied(receiver, name, only) + found
        if isinstance(receiver, t.ParamType):
            return self.with_bounds(receiver, name, only, found)
        return found

    def supplied(
        self, receiver: t.Type, name: str, only: t.TraitDecl | None
    ) -> tuple[Builtin | Cast, ...]:
        found = next((m for m in builtin_methods(receiver) if m.name == name), None)
        pod = self.prelude_trait("Pod")
        if found is None and name == "cast" and self.implements(receiver, pod):
            return (Cast(receiver, pod),) if only in (None, pod) else ()
        return (found,) if found is not None and only is None else ()

    def with_bounds(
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
            for m in self.through_bounds(receiver, name)
            if only is None or m.impl.trait is only
        )
        traits = {m.impl.trait for m in promised}
        return tuple(m for m in found if m.impl.trait not in traits) + promised

    def packed(self, type_: t.StructType | t.RecordType) -> bool:
        """Whether a struct's or record's fields fill it: no byte of padding
        is between two of them or after the last."""
        sizes = (
            0 if self.zero_size(f.type) else self.layout(f.type).size
            for f in self.fields(type_)
        )
        return sum(sizes) == (0 if self.zero_size(type_) else self.layout(type_).size)

    def require_pod(self, impl: t.ImplDecl, type_: t.Type) -> None:
        """A struct that says it is Pod: every field is, and no byte of the
        struct is padding, which would be read as data."""
        pod, loc = self.prelude_trait("Pod"), impl.node.loc
        if impl.node.formals or not isinstance(type_, t.StructType):
            raise TypeCheckError(
                loc, "not-pod", "only a struct with no type parameters can be Pod"
            )
        for f in self.fields(type_):
            if not self.implements(f.type, pod):
                raise TypeCheckError(
                    loc,
                    "not-pod",
                    f"{t.describe(type_)}.{f.name} is a {t.describe(f.type)},"
                    " which is not Pod",
                )
        if not self.packed(type_):
            raise TypeCheckError(
                loc,
                "not-pod",
                f"{t.describe(type_)} has padding between or after its fields;"
                " order them so that none is needed",
            )

    def prelude_trait(self, name: str) -> t.TraitDecl:
        """A trait of the prelude's that the compiler knows by name."""
        trait = self.declarations.modules[modules.prelude().name].visible[name]
        assert isinstance(trait, t.TraitDecl)
        return trait

    def through_bounds(self, receiver: t.ParamType, name: str) -> tuple[Method, ...]:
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
                Method(receiver, d, self.requirement(trait), ())
                for trait, d in declaring
            )
        return tuple(
            replace(m, receiver=receiver)
            for trait, _ in declaring
            for impl in self.declarations.impls
            if impl.trait is trait
            for m in self.offer(impl, actual, name)
        )

    def requirement(self, trait: t.TraitDecl) -> t.ImplDecl:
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

    def offer(
        self, impl: t.ImplDecl, receiver: t.Type, name: str
    ) -> tuple[Method, ...]:
        """The impl's method of that name, if the impl applies to the receiver."""
        defs = impl.node.def_list + (impl.trait.node.body if impl.trait else ())
        node = next((d for d in defs if d.name == name and d.body is not None), None)
        node = node or next((d for d in defs if d.name == name), None)
        if node is None:
            return ()
        bindings = self.match(impl, receiver)
        return () if bindings is None else (Method(receiver, node, impl, bindings),)

    def match(
        self, impl: t.ImplDecl, receiver: t.Type
    ) -> tuple[tuple[str, t.Type], ...] | None:
        """Bind the impl's type parameters to the receiver, or fail without error.

        A bound the bindings do not satisfy makes the impl not apply.
        """
        formals = impl.node.formals
        names = frozenset(f.name for f in formals)
        bound = bind_formals(impl.node.type, receiver, names, {})
        if any(f.name not in bound for f in formals):
            return None
        try:
            header = resolve(impl.node.type, {**impl.module.visible, **bound})
        except TypeCheckError:
            return None
        if header != receiver:
            return None
        for formal in formals:
            for node in formal.bounds:
                trait = trait_named(node, impl.module.visible)
                if not self.implements(bound[formal.name], trait):
                    return None
        pod = self.prelude_trait("Pod")
        if impl.trait is pod and impl.module is not pod.module:
            self.require_pod(impl, receiver)
        trait = impl.trait
        for super_ in self.supertraits(trait) if trait else ():
            if not self.implements(receiver, super_):
                assert trait is not None
                raise TypeCheckError(
                    impl.node.loc,
                    "unsatisfied-bound",
                    f"{t.describe(receiver)} implements {trait.name}"
                    f" but not {super_.name}, which it requires",
                )
        return tuple((f.name, bound[f.name]) for f in formals)

    def resolve(self, node: ast.Type, scope: Scope) -> t.Type:
        """Resolve a written type, checking each struct's and enum's bounds."""
        type_ = resolve(node, scope)
        self.check_type_bounds(type_, node.loc)
        return type_

    def check_type_bounds(self, type_: t.Type, loc: Loc) -> None:
        match type_:
            case (
                t.StructType(declaration=declaration, arguments=arguments)
                | t.EnumType(declaration=declaration, arguments=arguments)
            ):
                self.check_bounds(
                    declaration.node.formals, arguments, loc, declaration.module
                )
                for argument in arguments:
                    self.check_type_bounds(argument, loc)
            case (
                t.ArrayType(element=element)
                | t.SpanType(element=element)
                | t.BoxType(element=element)
            ):
                self.check_type_bounds(element, loc)
            case t.RecordType(fields=fields):
                for f in fields:
                    self.check_type_bounds(f.type, loc)
            case t.FnType(params=params, result=result):
                for part in (*params, result):
                    self.check_type_bounds(part, loc)
            case t.PrimitiveType() | t.ParamType() | t.LengthType():
                pass

    def rigid(
        self, types: Scope, module: t.Module, formals: tuple[ast.Formal, ...]
    ) -> Scope:
        return {**types, **self.parameters(types, module, formals)}

    def header(self, impl: t.ImplDecl) -> t.Type:
        """The type an impl is for, its own type parameters rigid."""
        scope = self.rigid(impl.module.visible, impl.module, impl.node.formals)
        return resolve(impl.node.type, scope)

    def implements(self, type_: t.Type, trait: t.TraitDecl) -> bool:
        """Whether an impl applies; asking this again while asking it is an error."""
        if trait.name == "Any" or (
            isinstance(type_, t.ParamType) and trait in type_.bounds
        ):
            return True
        pod = self.prelude_trait("Pod")
        if isinstance(type_, t.RecordType) and trait is pod:
            # No impl can be written for every record.
            return self.packed(type_) and all(
                self.implements(f.type, pod) for f in type_.fields
            )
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
                self.match(impl, type_) is not None
                for impl in self.declarations.impls
                if impl.trait is trait
            )
        finally:
            self.matching.discard(key)

    def check_bounds(
        self,
        formals: tuple[ast.Formal, ...],
        arguments: tuple[t.Type, ...],
        loc: Loc,
        module: t.Module,
    ) -> None:
        check_kinds(formals, arguments, loc)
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
        """The size of an address, in bytes."""
        return 8 if self.pointer.valtype == "i64" else 4

    def zero_size(self, type_: t.Type) -> bool:
        """Unit, an array of none or of zero-size values, or a struct of them.

        A struct that holds itself is not, though it is never built: it is
        taken to be sized while its own fields are asked.
        """
        type_ = t.erase(type_)
        match type_:
            case t.PrimitiveType(name=name):
                return name == "Unit"
            case t.ArrayType(element=element):
                return type_.count == 0 or self.zero_size(element)
            case t.StructType() | t.RecordType():
                name = t.describe(type_, qualified=True)
                if name not in self.sizes:
                    self.sizes[name] = False
                    fields = self.fields(type_)
                    self.sizes[name] = all(self.zero_size(f.type) for f in fields)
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
        word = self.word
        match type_:
            case t.PrimitiveType(name="Text") | t.SpanType():
                # The boxed array, an offset into it, and a count.
                layout = Layout(3 * word, word)
            case t.PrimitiveType(name="USize") | t.BoxType():
                layout = Layout(word, word)
            case t.PrimitiveType(name=primitive):
                bytes_ = builtins.BITS[primitive] // 8
                layout = Layout(bytes_, max(bytes_, 1))
            case t.ArrayType(element=element):
                inner = self.layout(element)
                layout = Layout(type_.count * inner.stride, inner.align)
            case t.StructType() | t.RecordType():
                _, layout = self.arrange(tuple(f.type for f in self.fields(type_)))
            case t.EnumType():
                # A tag, then room for the largest case.
                cases = tuple(
                    self.arrange(tuple(f.type for f in fields))[1]
                    for _, fields in self.cases(type_)
                )
                align = max(TAG_BYTES, *(c.align for c in cases))
                size = round_up(TAG_BYTES, align) + max(c.size for c in cases)
                layout = Layout(round_up(size, align), align)
            case t.FnType():
                # The table index of the code, then the environment.
                layout = Layout(2 * word, word)
            case t.ParamType() | t.LengthType():
                raise AssertionError("erased above, and no value's type")
        self.laying_out.discard(name)
        self.layouts[name] = layout
        return layout

    def size(self, type_: t.Type) -> int:
        return 0 if self.zero_size(type_) else self.layout(type_).size

    def arrange(self, types: tuple[t.Type, ...]) -> tuple[tuple[int, ...], Layout]:
        """Where each of some values sits when they are stored one after
        another, each at its own alignment, and the layout of the whole."""
        offsets: list[int] = []
        size, align = 0, 1
        for type_ in types:
            inner = Layout(0, 1) if self.zero_size(type_) else self.layout(type_)
            size = round_up(size, inner.align)
            offsets.append(size)
            size += inner.size
            align = max(align, inner.align)
        return tuple(offsets), Layout(round_up(size, align), align)

    def payload(self, type_: t.EnumType) -> int:
        """Where an enum's fields start, after its tag."""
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
            t.Field(f.declaration.name, self.resolve(f.declaration.type, scope))
            for f in fields
        )

    def declared_type(
        self, module: t.Module, node: ast.Struct | ast.Enum
    ) -> t.StructType | t.EnumType:
        declaration = module.visible[node.name]
        formals = self.parameters(module.visible, module, node.formals)
        arguments = tuple(formals.values())
        if isinstance(declaration, t.StructDecl):
            return t.StructType(declaration, arguments)
        assert isinstance(declaration, t.EnumDecl)
        return t.EnumType(declaration, arguments)

    def impl_of(self, node: ast.Impl) -> t.ImplDecl:
        return next(i for i in self.declarations.impls if i.node is node)

    def method_scope(self, method: Method, arguments: tuple[t.Type, ...]) -> Scope:
        """What type names mean in a method's body at its type arguments. Each
        type parameter is a type of its own there, and so is `Self` in a
        trait's own method."""
        home = self.home(method, method.node)
        types = home.visible
        impl_formals = {
            f.name: self.parameter(f, actual, method.impl.module)
            for f, (_, actual) in zip(
                method.impl.node.formals, method.bindings, strict=True
            )
        }
        own = {
            f.name: self.parameter(f, actual, home)
            for f, actual in zip(method.node.formals, arguments, strict=True)
        }
        if method.node in method.impl.node.def_list:
            self_type = resolve(method.impl.node.type, {**types, **impl_formals})
        else:
            trait = method.impl.trait
            assert trait is not None
            self_type = t.ParamType("Self", self.required(trait), method.receiver)
        return {**types, **impl_formals, "Self": self_type, **own}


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
            return (Builtin("span", receiver, t.SpanType(element)),)
        case t.SpanType(element=element):
            each = t.FnType((t.USIZE,), element)
            return (
                Builtin("make", receiver, receiver, (t.USIZE, each), static=True),
                Builtin("len", receiver, t.USIZE),
                Builtin("subspan", receiver, receiver, (t.USIZE, t.USIZE)),
            )
        case _:
            return ()


def ambiguous(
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
        raise TypeCheckError(
            formal.type.loc,
            "type-mismatch",
            f"a const parameter is a USize for now: {formal.name}: USize",
        )
    return t.ParamType(formal.name, (), actual, const=True)


def lookup_type(scope: Scope, name: str, loc: Loc) -> t.Type | t.Declaration:
    if name not in scope:
        raise TypeCheckError(loc, "missing-symbol", f"unknown type {name!r}")
    return scope[name]


@dataclass(frozen=True)
class Layout:
    """A value's size and alignment in memory, in bytes."""

    size: int
    align: int

    @property
    def stride(self) -> int:
        """How far apart two of these are in an array."""
        return round_up(self.size, self.align)


#
# Declarations
#


def declare_names(file: ast.File, module: t.Module) -> dict[str, t.Declaration]:
    """The structs, enums and traits a module declares."""
    named = tuple(n for n in file.definitions if not isinstance(n, ast.Impl))
    unique(tuple((n.name, n.loc) for n in named), "definition")
    found: dict[str, t.Declaration] = {}
    for node in named:
        check_type_name(node.name, node.loc)
        if isinstance(node, ast.Struct):
            fields = tuple((f.declaration.name, f.loc) for f in node.field_list)
            unique(fields, "field")
            unique(tuple((f.name, f.loc) for f in node.formals), "type parameter")
            found[node.name] = t.StructDecl(node, module)
        elif isinstance(node, ast.Enum):
            unique(tuple((c.name, c.loc) for c in node.cases), "case")
            for c in node.cases:
                unique(tuple((f.declaration.name, f.loc) for f in c.fields), "field")
            unique(tuple((f.name, f.loc) for f in node.formals), "type parameter")
            found[node.name] = t.EnumDecl(node, module)
        else:
            check_members(node.body)
            found[node.name] = t.TraitDecl(node, module)
    return found


def declare_constants(file: ast.File, module: t.Module) -> dict[str, t.ConstDecl]:
    """The consts a module declares. Their names are lower case, so none is a
    type's."""
    unique(tuple((c.name, c.loc) for c in file.constants), "const")
    return {c.name: t.ConstDecl(c, module) for c in file.constants}


def exports(file: ast.File, own: Mapping[str, Named]) -> Mapping[str, Named]:
    names = tuple((n, e.loc) for e in file.exports for n in e.names)
    for name, loc in names:
        if name not in own:
            raise TypeCheckError(
                loc, "missing-symbol", f"{name} is not declared in this module"
            )
    return {name: own[name] for name, _ in names}


def imported(source: modules.Source) -> tuple[tuple[str, tuple[str, ...]], ...]:
    """Each module a module imports from, and the names it imports; the prelude
    is imported whole by every other module."""
    prelude = modules.prelude()
    implicit = (
        ()
        if source.name == prelude.name
        else ((prelude.name, tuple(n for e in prelude.file.exports for n in e.names)),)
    )
    return implicit + tuple((i.module, i.names) for i in source.file.imports)


def visible(
    source: modules.Source,
    own: Mapping[str, Mapping[str, Named]],
    exported: Mapping[str, Mapping[str, Named]],
) -> Mapping[str, Named]:
    """What a module declares, then what it imports; a name may be seen once."""
    seen: dict[str, Named] = dict(own[source.name])
    locs = {i.module: i.loc for i in source.file.imports}
    for module, names in imported(source):
        loc = locs.get(module, source.file.loc)
        if module not in exported:
            raise TypeCheckError(loc, "missing-module", f"no module {module}")
        for name in names:
            if name not in exported[module]:
                raise TypeCheckError(
                    loc, "missing-symbol", f"{module} does not export {name}"
                )
            if name in seen and module not in locs:
                # The prelude is imported without being written: point at
                # the declaration that takes one of its names.
                raise TypeCheckError(
                    seen[name].node.loc,
                    "duplicate-name",
                    f"{name} is already named by the prelude",
                )
            if name in seen:
                raise TypeCheckError(loc, "duplicate-name", f"{name} is already named")
            seen[name] = exported[module][name]
    return seen


def declare_impl(node: ast.Impl, module: t.Module) -> t.ImplDecl:
    """An impl of a trait defines exactly its abstract methods: it overrides nothing.

    An impl lives in the module that declares its type or its trait.
    """
    check_members(node.def_list)
    for d in node.def_list:
        # The host supplies one function for an import, not one per type.
        if d.link_name is not None and (d.formals or node.formals):
            raise TypeCheckError(
                d.loc,
                "extern-signature",
                "an extern def takes no type parameters, and neither does its impl",
            )
    unique(tuple((f.name, f.loc) for f in node.formals), "type parameter")
    mentioned = mentioned_names(node.type)
    for formal in node.formals:
        if formal.name not in mentioned:
            raise TypeCheckError(
                formal.loc,
                "unconstrained-type-parameter",
                f"{formal.name} does not appear in the impl's type",
            )
    trait = None if node.trait is None else trait_named(node.trait, module.visible)
    head = (
        module.visible.get(node.type.name)
        if isinstance(node.type, ast.IdType)
        else None
    )
    if not (
        (isinstance(head, t.StructDecl | t.EnumDecl) and head.module is module)
        or (trait is not None and trait.module is module)
        or (is_builtin_impl(node) and module.name == modules.prelude().name)
    ):
        raise TypeCheckError(
            node.loc,
            "orphan-impl",
            "an impl belongs in the module of its type or of its trait",
        )
    if trait is None:
        return t.ImplDecl(node, None, module)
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
    return t.ImplDecl(node, trait, module)


def bundle(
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


def check_type_name(name: str, loc: Loc) -> None:
    """No declaration or type parameter takes a builtin type's name, which
    would go on meaning the builtin wherever a type is written."""
    if name in BUILTIN_TYPE_NAMES:
        raise TypeCheckError(
            loc, "duplicate-name", f"{name} is a type already; choose another name"
        )


def check_members(defs: tuple[ast.Def, ...]) -> None:
    unique(tuple((d.name, d.loc) for d in defs), "method")
    for d in defs:
        unique(tuple((p.name, p.loc) for p in d.params), "parameter")
        unique(tuple((f.name, f.loc) for f in d.formals), "type parameter")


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


def mentioned_names(node: ast.Type) -> frozenset[str]:
    match node:
        case ast.IdType(name=name, arguments=arguments):
            return frozenset((name,)).union(*map(mentioned_names, arguments))
        case ast.Const(value=str() as name):
            return frozenset((name,))
        case ast.ArrayType(element=element, length=length):
            named = mentioned_names(length) if length else frozenset[str]()
            return mentioned_names(element) | named
        case ast.BoxType(element=element):
            return mentioned_names(element)
        case ast.RecordType(fields=fields):
            return frozenset[str]().union(*(mentioned_names(p.type) for p in fields))
        case ast.FnType(params=params, result=result):
            return frozenset[str]().union(*map(mentioned_names, (*params, result)))
        case _:
            return frozenset()


#
# Derived impls
#


def with_derived(
    file: ast.File,
) -> tuple[ast.Struct | ast.Enum | ast.Trait | ast.Impl, ...]:
    """A file's definitions, each struct or enum followed by the impls its
    `derive(...)` asks for, written out as source would write them."""
    return tuple(
        definition for node in file.definitions for definition in (node, *derived(node))
    )


def derived(node: ast.Struct | ast.Enum | ast.Trait | ast.Impl) -> tuple[ast.Impl, ...]:
    if not isinstance(node, ast.Struct | ast.Enum):
        return ()
    return tuple(derive(node, trait) for trait in node.derives)


def derive(node: ast.Struct | ast.Enum, trait: ast.IdType) -> ast.Impl:
    """`impl T: Trait` for the type, each type parameter bounded by the trait too."""
    loc = trait.loc
    match trait.name:
        case "PartialEq":
            defs = (equality_method(node, loc),)
        case "Eq" | "Pod":
            defs = ()
        case _:
            raise TypeCheckError(
                loc, "not-derivable", f"{trait.name} cannot be derived"
            )
    # A const parameter has no bounds, and is named as a length is.
    formals = tuple(
        f if f.type else replace(f, bounds=(*f.bounds, trait)) for f in node.formals
    )
    arguments = tuple(
        ast.Const(loc=loc, value=f.name) if f.type else ast.IdType(loc=loc, name=f.name)
        for f in node.formals
    )
    head = ast.IdType(loc=loc, name=node.name, arguments=arguments)
    return ast.Impl(loc=loc, formals=formals, trait=trait, type=head, def_list=defs)


def equality_method(node: ast.Struct | ast.Enum, loc: Loc) -> ast.Def:
    """`eq` compares field by field, or case then its fields."""
    other = ast.Param(loc=loc, name="other", type=ast.IdType(loc=loc, name="Self"))
    if isinstance(node, ast.Struct):
        body = all_equal(
            tuple(
                (
                    field_of("self", f.declaration.name, loc),
                    field_of("other", f.declaration.name, loc),
                )
                for f in node.field_list
            ),
            loc,
        )
    else:
        body = ast.MatchExpr(
            loc=loc,
            value=ast.LidExpr(loc=loc, name="self"),
            arms=tuple(
                case_equality(node.name, c, len(node.cases) == 1, loc)
                for c in node.cases
            ),
        )
    return ast.Def(
        loc=loc,
        name="eq",
        has_self=True,
        params=(other,),
        return_type=ast.PrimitiveType(loc=loc, name="Bool"),
        body=body,
    )


def case_equality(enum: str, case: ast.EnumCase, alone: bool, loc: Loc) -> ast.MatchArm:
    """`| E.C { f = l } -> match other with | E.C { f = r } -> l == r | _ -> false`

    An enum's only case needs no `| _ -> false`, which nothing would reach.

    Derived code all stands at the attribute, and a local is named where it is
    bound, so each case's bindings carry the case's name to stay apart.
    """
    names = tuple(f.declaration.name for f in case.fields)

    def pattern(side: str) -> ast.CasePattern:
        fields = tuple(
            ast.FieldPattern(
                loc=loc,
                name=name,
                pattern=ast.BindPattern(loc=loc, name=f"{side}_{case.name}_{name}"),
            )
            for name in names
        )
        return ast.CasePattern(loc=loc, type=enum, case=case.name, fields=fields)

    pairs = tuple(
        (
            ast.LidExpr(loc=loc, name=f"left_{case.name}_{name}"),
            ast.LidExpr(loc=loc, name=f"right_{case.name}_{name}"),
        )
        for name in names
    )
    same = ast.MatchArm(loc=loc, pattern=pattern("right"), body=all_equal(pairs, loc))
    other = ast.MatchArm(
        loc=loc,
        pattern=ast.WildcardPattern(loc=loc),
        body=ast.BoolExpr(loc=loc, value=False),
    )
    inner = ast.MatchExpr(
        loc=loc,
        value=ast.LidExpr(loc=loc, name="other"),
        arms=(same,) if alone else (same, other),
    )
    return ast.MatchArm(loc=loc, pattern=pattern("left"), body=inner)


def field_of(name: str, field_name: str, loc: Loc) -> ast.Expr:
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


def resolve(node: ast.Type, scope: Scope) -> t.Type:
    match node:
        case ast.Const():
            return resolve_length(node, scope)
        case ast.PrimitiveType(name=name):
            return t.PrimitiveType(name)
        case ast.BoxType(element=element):
            return t.BoxType(resolve(element, scope))
        case ast.ArrayType(element=element, length=None):
            return t.SpanType(resolve(element, scope))
        case ast.ArrayType(element=element, length=ast.Const() as written):
            return t.ArrayType(resolve(element, scope), resolve_length(written, scope))
        case ast.RecordType(fields=fields):
            unique(tuple((p.name, p.loc) for p in fields), "field")
            resolved = (t.Field(p.name, resolve(p.type, scope)) for p in fields)
            return t.RecordType(tuple(sorted(resolved, key=lambda f: f.name)))
        case ast.FnType(params=params, result=result):
            return t.FnType(
                tuple(resolve(p, scope) for p in params), resolve(result, scope)
            )
        case ast.IdType(name=name, arguments=arguments):
            found = lookup_type(scope, name, node.loc)
            resolved = tuple(resolve(a, scope) for a in arguments)
            match found:
                case t.StructDecl(node=declaration) if len(resolved) == len(
                    declaration.formals
                ):
                    check_kinds(declaration.formals, resolved, node.loc)
                    return t.StructType(found, resolved)
                case t.StructDecl(node=declaration):
                    raise TypeCheckError(
                        node.loc,
                        "type-argument-count",
                        f"{name} expects {len(declaration.formals)} type arguments",
                    )
                case t.EnumDecl(node=declaration) if len(resolved) == len(
                    declaration.formals
                ):
                    check_kinds(declaration.formals, resolved, node.loc)
                    return t.EnumType(found, resolved)
                case t.EnumDecl(node=declaration):
                    raise TypeCheckError(
                        node.loc,
                        "type-argument-count",
                        f"{name} expects {len(declaration.formals)} type arguments",
                    )
                case t.TraitDecl():
                    raise TypeCheckError(
                        node.loc, "trait-as-type", f"{name} is a trait, not a type"
                    )
                case _ if resolved:
                    raise TypeCheckError(
                        node.loc,
                        "type-argument-count",
                        f"{name} takes no type arguments",
                    )
                case _:
                    return found
        case _:
            raise NotImplementedError()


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
    raise TypeCheckError(
        node.loc,
        "missing-symbol",
        f"unknown length {value!r}: a length is a number or a const parameter",
    )


def is_length(type_: t.Type) -> bool:
    """Whether a type argument is a length and not a type."""
    return isinstance(type_, t.LengthType) or (
        isinstance(type_, t.ParamType) and type_.const
    )


def check_kinds(
    formals: tuple[ast.Formal, ...], arguments: tuple[t.Type, ...], loc: Loc
) -> None:
    """A const parameter takes a length, and a type parameter takes a type."""
    for formal, argument in zip(formals, arguments, strict=True):
        if (formal.type is not None) != is_length(argument):
            wants = "a length" if formal.type is not None else "a type"
            raise TypeCheckError(
                loc,
                "type-mismatch",
                f"{formal.name} takes {wants}, not {t.describe(argument)}",
            )


def bind_formals(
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
                lambda acc, pair: bind_formals(pair[0], pair[1], formals, acc),
                zip(patterns, actuals, strict=True),
                bound,
            )
        case ast.BoxType(element=element), t.BoxType():
            return bind_formals(element, actual.element, formals, bound)
        case ast.ArrayType(element=element, length=None), t.SpanType():
            return bind_formals(element, actual.element, formals, bound)
        case ast.ArrayType(element=element, length=ast.Const() as written), (
            t.ArrayType()
        ):
            bound = bind_formals(element, actual.element, formals, bound)
            return bind_formals(written, actual.length, formals, bound)
        case ast.FnType(params=params, result=result), t.FnType() if len(params) == len(
            actual.params
        ):
            return reduce(
                lambda acc, pair: bind_formals(pair[0], pair[1], formals, acc),
                zip((*params, result), (*actual.params, actual.result), strict=True),
                bound,
            )
        case ast.RecordType(fields=fields), t.RecordType():
            types = {f.name: f.type for f in actual.fields}
            return reduce(
                lambda acc, p: (
                    bind_formals(p.type, types[p.name], formals, acc)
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


def unique(names: tuple[tuple[str, Loc], ...], what: str) -> None:
    seen: set[str] = set()
    for name, loc in names:
        if name in seen:
            raise TypeCheckError(loc, "duplicate-name", f"duplicate {what} {name!r}")
        seen.add(name)


BUILTIN_TYPE_NAMES = frozenset(
    (*builtins.VALTYPES, "USize", "Text", "Fn", "Self", "Arr", "Span")
)
