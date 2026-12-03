"""Check every method, and lower each one that `main` reaches.

Checking and lowering are one walk of a body: `Body` gives each expression its
type and its lowered form together. That walk runs twice. Every method is
walked once where it is declared, with each type parameter rigid and standing
for nothing, so an error is reported whether or not anything calls the method,
and once for every type; what that walk lowers is thrown away. Then each
method `main` reaches is walked once per set of type arguments, and kept.

Where the rules leave a choice, checking takes the expected type when there is one
(an annotation, a parameter, a field) and synthesizes one when there is not. An
operator takes two values of one type; the builtins table says whether that type
has it. A method is found in the impls in scope, the type's own before traits',
and two candidates in one tier are a conflict.
"""

import dataclasses
import struct
from collections.abc import Callable, Mapping
from dataclasses import dataclass, field, replace
from functools import reduce
from pathlib import Path
from typing import cast

from . import ast, builtins, lir, modules, source, vocab
from . import types as t
from .excepts import TypeCheckError, UserError
from .source import Loc

__all__ = ["lower"]


#
# Public API
#


def lower(
    sources: tuple[modules.Source, ...], entry: str, arch: vocab.Arch = "wasm32"
) -> lir.Module:
    """Lower everything reachable from `main` of the entry struct, in the
    first module, for addresses of the width the architecture has."""
    program = Program(declare(sources), pointer=pointer_type(arch))
    program.check_written_types()
    program.check_supertraits()
    program.check_implementations()
    program.check_overlaps()
    program.check_pod()
    program.check_declared()
    module = program.declarations.modules[sources[0].name]
    declaration = module.visible.get(entry)
    if (
        not isinstance(declaration, t.StructDecl)
        or declaration.module is not module
        or declaration.node.formals
    ):
        raise UserError(
            sources[0].file.loc,
            "invalid-entry",
            "entry point must be a non-generic struct",
        )
    main = program.lookup(
        t.StructType(declaration), "main", declaration.node.loc, module
    )
    if (
        not isinstance(main, Method)
        or main.node.has_self
        or main.node.formals
        or main.node.params
    ):
        raise UserError(
            declaration.node.loc,
            "invalid-entry",
            "entry main must be static, non-generic, and take no arguments",
        )
    root = Specialization(main, ())
    program.request(root)
    program.drain()
    returned = main.node.return_type
    result = UNIT if returned is None else resolve(returned, program.type_scope(root))
    program.export_main(root.name, result)
    return lir.Module(
        tuple(program.functions.values()),
        tuple(program.statics),
        tuple(program.table),
        program.pointer.valtype,
        program.data_end,
    )


def pointer_type(arch: vocab.Arch) -> lir.Scalar:
    match arch:
        case "wasm32":
            return lir.Scalar("i32")
        case "wasm64":
            return lir.Scalar("i64")


#
# Declarations
#


type Declaration = t.StructDecl | t.EnumDecl | t.TraitDecl

# What a module can declare, export and import by name.
type Named = Declaration | t.ConstDecl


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
    impls = {
        s.name: tuple(
            declare_impl(n, declared[s.name])
            for n in (*s.file.definitions, *derived(s.file))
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
        check_formals(s.file, scope)
    definitions = tuple(
        (declared[s.name], n)
        for s in sources
        for n in (*s.file.definitions, *derived(s.file))
    )
    return Declarations(declared, every, definitions)


def declare_names(file: ast.File, module: t.Module) -> dict[str, Declaration]:
    """The structs, enums and traits a module declares."""
    named = tuple(n for n in file.definitions if not isinstance(n, ast.Impl))
    unique(tuple((n.name, n.loc) for n in named), "definition")
    found: dict[str, Declaration] = {}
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


#
# Derived impls
#


def derived(file: ast.File) -> tuple[ast.Impl, ...]:
    """The impls `derive(...)` asks for, written out as source would write them."""
    return tuple(
        derive(node, trait)
        for node in file.definitions
        if isinstance(node, ast.Struct | ast.Enum)
        for trait in node.derives
    )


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


def check_formals(file: ast.File, module: t.Module) -> None:
    """Every type parameter is bounded and has a name of its own, and bounds
    and supertraits are traits."""
    for node in file.definitions:
        outer = {f.name for f in node_formals(node)}
        for formal in formals_of(node):
            check_type_name(formal.name, formal.loc)
            inner = formal not in node_formals(node)
            if formal.name in module.visible or (inner and formal.name in outer):
                raise TypeCheckError(
                    formal.loc,
                    "duplicate-name",
                    f"{formal.name} already names a type here; a type parameter"
                    " cannot take its name",
                )
            if formal.type is not None:
                if formal.type != ast.PrimitiveType(loc=formal.type.loc, name="USize"):
                    raise TypeCheckError(
                        formal.type.loc,
                        "type-mismatch",
                        f"a const parameter is a USize for now: {formal.name}: USize",
                    )
                continue
            if not formal.bounds:
                raise TypeCheckError(
                    formal.loc,
                    "unbounded-type-parameter",
                    f"{formal.name} needs a bound; write {formal.name}: Any",
                )
            for bound in formal.bounds:
                trait_named(bound, module.visible)
    for trait in (n for n in file.definitions if isinstance(n, ast.Trait)):
        for node in trait.supers:
            trait_named(node, module.visible)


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
    own: Mapping[str, Mapping[str, Declaration]],
) -> Mapping[Declaration, t.Bundle]:
    """Group each impl under its trait, wherever it is written; a type's own
    impl, the anonymous trait of the type, goes with the type."""
    groups: dict[Declaration, list[t.ImplDecl]] = {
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
    types: Mapping[str, Declaration],
) -> t.TraitDecl:
    if isinstance(node, ast.IdType) and node.name not in types:
        raise TypeCheckError(node.loc, "missing-symbol", f"unknown trait {node.name!r}")
    found = types.get(node.name) if isinstance(node, ast.IdType) else None
    if not isinstance(found, t.TraitDecl) or (
        isinstance(node, ast.IdType) and node.arguments
    ):
        raise TypeCheckError(node.loc, "not-a-trait", "expected a trait")
    return found


def node_formals(
    node: ast.Struct | ast.Enum | ast.Trait | ast.Impl,
) -> tuple[ast.Formal, ...]:
    """A declaration's own type parameters; a trait has none."""
    return () if isinstance(node, ast.Trait) else node.formals


def formals_of(
    node: ast.Struct | ast.Enum | ast.Trait | ast.Impl,
) -> tuple[ast.Formal, ...]:
    defs = node.body if isinstance(node, ast.Trait) else ()
    if isinstance(node, ast.Impl):
        defs = node.def_list
    own = () if isinstance(node, ast.Trait) else node.formals
    return own + tuple(f for d in defs for f in d.formals)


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
# Methods and their lookup
#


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
class View:
    """A builtin method, lowered in place from its receiver and arguments.

    `apply` gets the slots of the call it is lowered in, for the memory values
    it makes, and a binding site to name the locals it binds.
    """

    result: t.Type
    apply: Callable[[Slots, lir.Expr, tuple[lir.Expr, ...], str], lir.Expr]
    params: tuple[t.Type, ...] = ()
    # Called on the type and not on a value of it, as `Span<Int32>.make` is.
    static: bool = False


@dataclass(frozen=True)
class Family:
    """A builtin method that takes a type argument, as `value.cast::<To>()`
    does: `at` is the view it is at a type, or an error there."""

    at: Callable[[t.Type, Loc], View]
    trait: t.TraitDecl | None = None


@dataclass(frozen=True)
class Specialization:
    """A method at its own type arguments, all with type parameters erased."""

    method: Method
    arguments: tuple[t.Type, ...]

    @staticmethod
    def at(method: Method, arguments: tuple[t.Type, ...]) -> Specialization:
        erased = Method(
            t.erase(method.receiver),
            method.node,
            method.impl,
            tuple((name, t.erase(type_)) for name, type_ in method.bindings),
        )
        return Specialization(erased, tuple(map(t.erase, arguments)))

    @property
    def name(self) -> str:
        spelled = ", ".join(t.describe(a, qualified=True) for a in self.arguments)
        return self.method.name + (f"<{spelled}>" if self.arguments else "")


#
# Specializations
#


@dataclass
class Program:
    """Everything lowered so far, and the specializations still to lower.

    This is the pass's one mutable object. Its caches are keyed by name, and a
    call requests a specialization that the loop in `drain` lowers later.
    """

    declarations: Declarations
    functions: dict[str, lir.Function] = field(default_factory=dict)
    layouts: dict[str, Layout] = field(default_factory=dict)
    started: set[str] = field(default_factory=set)
    laying_out: set[str] = field(default_factory=set)
    sizes: dict[str, bool] = field(default_factory=dict)
    counts: dict[str, bool] = field(default_factory=dict)
    # The module's data: each text literal's address, and the bytes so far.
    texts: dict[bytes, int] = field(default_factory=dict)
    statics: list[lir.Data] = field(default_factory=list)
    data_end: int = field(default_factory=lambda: NULL_BYTES)
    # The functions closures name by index, in index order.
    table: dict[str, int] = field(default_factory=dict)
    pointer: lir.Scalar = field(default_factory=lambda: lir.Scalar("i32"))
    requirements: dict[t.TraitDecl, t.ImplDecl] = field(default_factory=dict)
    matching: set[tuple[str, str]] = field(default_factory=set)
    pending: list[Specialization] = field(default_factory=list)
    constants: dict[t.ConstDecl, Typed] = field(default_factory=dict)
    uses: Uses = field(default_factory=lambda: Uses())

    def request(self, specialization: Specialization) -> None:
        self.pending.append(specialization)

    def drain(self) -> None:
        while self.pending:
            specialization = self.pending.pop()
            if specialization.name not in self.started:
                self.specialize(specialization)

    def specialize(self, specialization: Specialization) -> None:
        """Lower one method at its type arguments, or declare an extern's import."""
        if len(self.started) == SPECIALIZATION_LIMIT:
            raise TypeCheckError(
                specialization.method.node.loc,
                "specialization-limit",
                f"more than {SPECIALIZATION_LIMIT} specializations;"
                " does a generic method call itself at a growing type?",
            )
        self.started.add(specialization.name)
        method = specialization.method
        self.functions[specialization.name] = self.lower_method(
            method.node,
            self.type_scope(specialization),
            specialization.name,
            self.home(method, method.node),
        )

    def lower_method(
        self, node: ast.Def, types: Scope, name: str, module: t.Module
    ) -> lir.Function:
        """Check and lower a method's body in a scope of types.

        The scope says what `Self` and each type parameter are: what a
        specialization makes them, or parameters that stand for nothing when
        the method is checked where it is declared.
        """
        self_type = types.types["Self"]
        assert not isinstance(self_type, t.StructDecl | t.EnumDecl | t.TraitDecl)
        receiver = (("self", self_type),) if node.has_self else ()
        parameters = receiver + tuple(
            (p.name, resolve(p.type, types)) for p in node.params
        )
        result = UNIT if node.return_type is None else resolve(node.return_type, types)
        slots = Slots(self.pointer)
        taken, values = self.take_parameters(parameters, slots, node.body is None)
        returned = self.ir_type(result)
        if self.in_memory(result):
            taken, returned = (*taken, lir.Local(OUT, self.pointer)), lir.Empty()
        if node.body is None:
            return lir.Function(name, taken, returned, None, node.link_name)
        scope = self.body_scope(types, node, self_type, values)
        names = tuple(name for name, _ in parameters)
        self.trace(node.body, names, frozenset(scope.values) - frozenset(names))
        made = Body(self, scope, name, module, slots).returned(node.body, result)
        body = self.finish(made.ir, result, slots)
        return lir.Function(name, taken, returned, body, frame=slots.frame)

    def trace(
        self,
        body: ast.Expr,
        parameters: tuple[str, ...],
        aliases: frozenset[str] = frozenset(),
    ) -> None:
        """Find where each variable of a body is used last, once for the body.
        `aliases` are the fields of `self` that a method reads by their names:
        a mention of one is a use of `self`."""
        if id(body) in self.uses.dead:
            return
        scope = {
            **dict.fromkeys(aliases, Var("self")),
            **{n: Var(n) for n in parameters},
        }
        before = trace(body, scope, frozenset(), self.uses)
        unused = frozenset(scope[n] for n in parameters) - before
        self.uses.dead[id(body)] = tuple(sorted(v.name for v in unused))

    def take_parameters(
        self,
        parameters: tuple[tuple[str, t.Type], ...],
        slots: Slots,
        extern: bool,
    ) -> tuple[tuple[lir.Local, ...], tuple[tuple[str, Typed], ...]]:
        """A function's Wasm parameters, and what each parameter's name reads.

        A scalar is a Wasm parameter, and so is the address of a memory value,
        which is read where the caller has it. The frame starts with room for
        each memory parameter all the same: a tail call moves a value there
        that would not outlive the caller's frame.
        """
        taken: list[lir.Local] = []
        values: list[tuple[str, Typed]] = []
        for name, type_ in parameters:
            scalar = self.scalar(type_)
            if self.zero_size(type_):
                value: lir.Expr = lir.Local(name, lir.Empty())
            else:
                value = lir.Local(name, scalar or self.pointer)
                taken.append(value)
                if scalar is None and not extern:
                    room = slots.take(self.layout(type_))
                    slots.given[name] = (room.offset, t.erase(type_))
            values.append((name, Typed(value, type_)))
        slots.parameters = slots.size
        return tuple(taken), tuple(values)

    def finish(self, expr: lir.Expr, result: t.Type, slots: Slots) -> lir.Expr:
        """End a function: hand over its result, which the body gave up for
        its caller to own.

        A memory result is copied to where the caller asked. A call in tail
        position is handed this function's `out`, so it stays a tail call. A
        closure's code releases its environment last, or before such a call,
        whose arguments are computed first.
        """
        cleanup = tuple(slots.cleanup)
        memory = self.in_memory(result)
        out = lir.Local(OUT, self.pointer)

        def tail(call: lir.Call | lir.CallIndirect) -> lir.Expr:
            if memory:
                arguments = (*call.arguments, out)
                call = replace(call, arguments=arguments, type=lir.Empty(), into=None)
            if not cleanup:
                return call
            bound: list[tuple[lir.Local, lir.Expr]] = []

            def held(value: lir.Expr) -> lir.Expr:
                if isinstance(value, lir.Local | lir.Const) or isinstance(
                    value.type, lir.Empty
                ):
                    return value
                local = slots.local(value.type)
                bound.append((local, value))
                return local

            arguments = tuple(map(held, call.arguments))
            if isinstance(call, lir.CallIndirect):
                call = replace(call, index=held(call.index))
            made = run_then(cleanup, replace(call, arguments=arguments))
            for local, value in reversed(bound):
                made = lir.Let(local.name, value, made)
            return made

        def end(value: lir.Expr) -> lir.Expr:
            match value:
                case lir.Let(name=name, value=bound, body=lir.Local(name=answer)) if (
                    answer == name and name.startswith(OWN)
                ):
                    # A value the call owns, bound only to be the result, is
                    # the result: the call that makes it can be the last thing
                    # done.
                    return end(bound)
                case lir.Let(name=name, value=bound, body=body):
                    return lir.Let(name, bound, end(body))
                case lir.Seq(first=first, then=then):
                    return lir.Seq(first, end(then))
                case lir.If(condition=condition, then=then, otherwise=otherwise):
                    return lir.If(condition, end(then), end(otherwise))
                case lir.Call() | lir.CallIndirect() if (
                    value.into is not None
                ) == memory:
                    return tail(value)
                case lir.Unreachable():
                    return lir.Unreachable(lir.Empty() if memory else value.type)
                case _ if memory:
                    handed = lir.Copy(out, value, self.layout(result).size)
                    return run_then((handed, *cleanup), lir.Nothing())
                case _ if isinstance(value.type, lir.Empty):
                    return run_then((value, *cleanup), lir.Nothing())
                case _ if not cleanup:
                    return value
                case _:
                    answer = slots.local(value.type)
                    return lir.Let(answer.name, value, run_then(cleanup, answer))

        return end(expr)

    def own(self, slots: Slots, type_: t.Type, place: lir.Expr) -> Owned | None:
        """Note that a call owns a value it made, or a variable at its last
        use: whoever takes the value next owns it without counting, and if
        nobody does it is released. `place` is a slot's address for a memory
        value, or the local that holds a box. A value with no block to count
        is noted when it is in memory, where owning it means that its bytes
        are its own."""
        if not self.counted(type_) and not self.in_memory(type_):
            return None
        owned = Owned(place, type_)
        slots.pending.append(owned)
        return owned

    def release(self, owned: Owned) -> lir.Expr:
        """Give up a value a call owns: one owner fewer of each block in it."""
        if not self.counted(owned.type):
            return lir.Nothing()
        erased = t.erase(owned.type)
        if isinstance(erased, t.BoxType):
            release = self.release_box(erased.element)
            return lir.Call(release, (owned.place,), lir.Empty())
        return self.drop(owned.type, owned.place)

    def retain(self, type_: t.Type, value: lir.Expr) -> lir.Expr:
        """Count one more owner of each block a value holds: of the box it is,
        or of what is at its address."""
        if isinstance(t.erase(type_), t.BoxType):
            return lir.Call("@retain", (value,), lir.Empty())
        return self.keep(type_, value)

    def counted(self, type_: t.Type) -> bool:
        """Whether a value of the type holds a counted block somewhere: a box,
        the boxed array a span or a text refers to, or a closure's
        environment. A type that holds none needs no counting at all."""
        erased = t.erase(type_)
        name = t.describe(erased, qualified=True)
        if name not in self.counts:
            self.counts[name] = self.holds_block(erased)
        return self.counts[name]

    def holds_block(self, type_: t.Type) -> bool:
        match type_:
            case t.BoxType() | t.SpanType() | t.FnType():
                return True
            case t.PrimitiveType(name=name):
                return name == "Text"
            case t.ArrayType(element=element):
                return type_.count > 0 and self.counted(element)
            case t.StructType() | t.RecordType():
                return any(self.counted(f.type) for f in self.fields(type_))
            case t.EnumType():
                return any(
                    self.counted(f.type)
                    for _, fields in self.cases(type_)
                    for f in fields
                )
            case t.ParamType() | t.LengthType():
                raise AssertionError("erased by the caller, and no value's type")

    def block(self, type_: t.Type, address: lir.Expr) -> tuple[str, lir.Expr] | None:
        """For a value that is one block's owner (a box, a span, a text, a
        closure): the function that releases the block, and the block as read
        from the value at an address."""
        match t.erase(type_):
            case t.BoxType(element=element):
                return self.release_box(element), self.read(address, 0)
            case t.SpanType(element=element):
                return self.release_array(element), self.read(address, 0)
            case t.PrimitiveType(name="Text"):
                return self.release_array(UINT8), self.read(address, 0)
            case t.FnType():
                return RELEASE_ENV, self.read(address, 1)
            case _:
                return None

    def keep(self, type_: t.Type, address: lir.Expr) -> lir.Expr:
        """Count one more owner of each block the value at an address holds."""
        if not self.counted(type_):
            return lir.Nothing()
        found = self.block(type_, address)
        if found is not None:
            return lir.Call("@retain", (found[1],), lir.Empty())
        return lir.Call(self.glue("retain", t.erase(type_)), (address,), lir.Empty())

    def drop(self, type_: t.Type, address: lir.Expr) -> lir.Expr:
        """Count one owner fewer of each block the value at an address holds,
        freeing a block that is left with none."""
        if not self.counted(type_):
            return lir.Nothing()
        found = self.block(type_, address)
        if found is not None:
            return lir.Call(found[0], (found[1],), lir.Empty())
        return lir.Call(self.glue("drop", t.erase(type_)), (address,), lir.Empty())

    def glue(self, kind: str, type_: t.Type) -> str:
        """The function that keeps or drops every block inside a struct, a
        record, an enum or an array at an address. An enum's are found by its
        tag. The last drop is a tail call, so a chain unwinds in constant
        stack."""
        name = f"@{kind} {t.describe(type_, qualified=True)}"
        if name in self.functions:
            return name
        at = lir.Local("at", self.pointer)
        # A type may reach itself through an array or a box: name it first.
        self.functions[name] = lir.Function(name, (at,), lir.Empty(), lir.Nothing())
        act = self.keep if kind == "retain" else self.drop

        def over(fields: tuple[t.Field, ...], start: int) -> lir.Expr:
            offsets, _ = self.arrange(tuple(f.type for f in fields))
            return in_turn(
                tuple(
                    act(f.type, self.add(at, start + offset))
                    for f, offset in zip(fields, offsets, strict=True)
                    if self.counted(f.type)
                )
            )

        match type_:
            case t.ArrayType(element=element):
                count = lir.Const(self.pointer, type_.count)
                body = lir.Call(self.each(kind, element), (at, count), lir.Empty())
            case t.EnumType():
                body = lir.Nothing()
                cases = tuple(enumerate(self.cases(type_)))
                for tag, (_, fields) in reversed(cases):
                    if any(self.counted(f.type) for f in fields):
                        is_case = lir.Builtin(
                            f"(i32.eq {{0}} (i32.const {tag}))",
                            (lir.Load(I32, at, 0, 32),),
                            I32,
                        )
                        body = lir.If(is_case, over(fields, self.payload(type_)), body)
            case _:
                body = over(self.fields(type_), 0)
        self.functions[name] = lir.Function(name, (at,), lir.Empty(), body)
        return name

    def each(self, kind: str, element: t.Type) -> str:
        """The function that keeps or drops the blocks of `count` values in a
        row, starting at an address: a loop, written as a tail call."""
        erased = t.erase(element)
        name = f"@{kind} each {t.describe(erased, qualified=True)}"
        if name in self.functions:
            return name
        p = self.pointer.valtype
        at, count = lir.Local("at", self.pointer), lir.Local("count", self.pointer)
        self.functions[name] = lir.Function(
            name, (at, count), lir.Empty(), lir.Nothing()
        )
        act = self.keep if kind == "retain" else self.drop
        stride = self.layout(erased).stride
        rest = lir.Call(
            name,
            (
                lir.Builtin(
                    f"({p}.add {{0}} ({p}.const {stride}))", (at,), self.pointer
                ),
                lir.Builtin(f"({p}.sub {{0}} ({p}.const 1))", (count,), self.pointer),
            ),
            lir.Empty(),
        )
        done = lir.Builtin(f"({p}.eqz {{0}})", (count,), I32)
        body = lir.If(done, lir.Nothing(), lir.Seq(act(erased, at), rest))
        self.functions[name] = lir.Function(name, (at, count), lir.Empty(), body)
        return name

    def release_box(self, element: t.Type) -> str:
        """The function that gives up one owner of a box of a type. When none
        is left it frees the box and drops what the box held.

        The box is freed first. Freeing only links the block into a list
        through its first word, and dropping never allocates, so what the box
        held is still there to drop; and that order leaves the drop in tail
        position, so a long chain of boxes is freed in constant stack.
        """
        erased = t.erase(element)
        if isinstance(erased, t.ArrayType):
            return self.release_array(erased.element)
        name = f"@release &{t.describe(erased, qualified=True)}"
        if name in self.functions:
            return name
        box = lir.Local("box", self.pointer)
        self.functions[name] = lir.Function(name, (box,), lir.Empty(), lir.Nothing())
        header = self.before(erased)
        size = 0 if self.zero_size(erased) else self.layout(erased).size
        freed = lir.Call(
            "@free", (box, lir.Const(self.pointer, header + size)), lir.Empty()
        )
        ended = in_turn((freed, self.drop(erased, self.add(box, header))))
        body = lir.If(lir.Call("@last", (box,), I32), ended, lir.Nothing())
        self.functions[name] = lir.Function(name, (box,), lir.Empty(), body)
        return name

    def release_array(self, element: t.Type) -> str:
        """The function that gives up one owner of a boxed array, which a
        `&Arr<T, n>` and every span of it share. Its length is in the block."""
        erased = t.erase(element)
        name = f"@release Span<{t.describe(erased, qualified=True)}>"
        if name in self.functions:
            return name
        p = self.pointer.valtype
        box = lir.Local("box", self.pointer)
        self.functions[name] = lir.Function(name, (box,), lir.Empty(), lir.Nothing())
        stride = 0 if self.zero_size(erased) else self.layout(erased).stride
        header = self.before(t.ArrayType(erased, t.LengthType(1)))
        length = self.read(box, 1)
        size = lir.Builtin(
            f"({p}.add ({p}.const {header}) ({p}.mul {{0}} ({p}.const {stride})))",
            (length,),
            self.pointer,
        )
        freed = lir.Call("@free", (box, size), lir.Empty())
        each = (
            lir.Call(
                self.each("drop", erased), (self.add(box, header), length), lir.Empty()
            )
            if self.counted(erased)
            else lir.Nothing()
        )
        body = lir.If(
            lir.Call("@last", (box,), I32), in_turn((freed, each)), lir.Nothing()
        )
        self.functions[name] = lir.Function(name, (box,), lir.Empty(), body)
        return name

    def body_scope(
        self,
        types: Scope,
        node: ast.Def,
        self_type: t.Type,
        parameters: tuple[tuple[str, Typed], ...],
    ) -> Scope:
        """Parameters, and in an instance method the fields of `self`."""
        scope = types
        if node.has_self and isinstance(self_type, t.StructType):
            receiver = parameters[0][1].ir
            for index, f in enumerate(self.fields(self_type)):
                get = self.get_field(self_type, index, receiver)
                scope = scope.define_value(f.name, Typed(get, f.type))
        for name, value in parameters:
            scope = scope.define_value(name, value)
        return scope

    def type_scope(self, specialization: Specialization) -> Scope:
        """Declarations, `Self`, and the impl's and the method's type parameters.

        Inside the body, each type parameter is opaque: it has its bounds'
        methods and equals nothing else, as if the body were checked once for
        every type. `Self` is opaque too in a trait's own method.
        """
        method = specialization.method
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
            for f, actual in zip(
                method.node.formals, specialization.arguments, strict=True
            )
        }
        if method.node in method.impl.node.def_list:
            self_type = resolve(method.impl.node.type, Scope({**types, **impl_formals}))
        else:
            trait = method.impl.trait
            assert trait is not None
            self_type = t.ParamType("Self", self.required(trait), method.receiver)
        return Scope({**types, **impl_formals, "Self": self_type, **own})

    def home(self, method: Method, node: ast.Def) -> t.Module:
        """Where a method's declaration is written: its impl, or its trait's body."""
        if node in method.impl.node.def_list or method.impl.trait is None:
            return method.impl.module
        return method.impl.trait.module

    def parameter(
        self, formal: ast.Formal, actual: t.Type | None, module: t.Module
    ) -> t.ParamType:
        """A rigid type parameter, bounded by its traits and theirs; or a
        const parameter, which has none."""
        if formal.type is not None:
            return t.ParamType(formal.name, (), actual, const=True)
        bounds = tuple(trait_named(b, module.visible) for b in formal.bounds)
        closure = dict.fromkeys(b for bound in bounds for b in self.required(bound))
        return t.ParamType(formal.name, tuple(closure), actual)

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

    #
    # A method as its caller sees it
    #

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
        scope = Scope(
            {
                **self.home(method, view).visible,
                **dict(method.bindings),
                "Self": method.receiver,
                **dict(own),
            }
        )
        parameters = tuple(resolve(p.type, scope) for p in view.params)
        result = UNIT if view.return_type is None else resolve(view.return_type, scope)
        return parameters, result

    #
    # Lookup
    #

    def lookup(
        self,
        receiver: t.Type,
        name: str,
        loc: Loc,
        module: t.Module,
        only: t.TraitDecl | None = None,
    ) -> Method | View | Family | None:
        """The type's own methods first, then its traits'; a tier holds one match.

        Only the impls in scope in the calling module are candidates. Every impl
        in a tier is tried, even after one matches, so that two that would both
        apply, a blanket impl among them, are reported. `only` names the one
        trait to look in, as `Trait.method(value)` asks.
        """
        builtin = self.builtin(receiver, name)
        cast = isinstance(builtin, Family) and builtin.trait is only
        own = tuple(b for b in (builtin,) if b and (only is None or cast))
        for tier in (False, True):
            found = own + tuple(
                m
                for impl in module.impls
                if (impl.trait is not None) == tier
                and (only is None or impl.trait is only)
                for m in self.offer(impl, receiver, name)
            )
            if tier and isinstance(receiver, t.ParamType):
                # A bound's method is its trait's impl for the parameter: an
                # impl of that trait in scope is the same method, not another.
                promised = tuple(
                    m
                    for m in self.through_bounds(receiver, name)
                    if only is None or m.impl.trait is only
                )
                traits = {m.impl.trait for m in promised}
                found = (
                    tuple(
                        m
                        for m in found
                        if not (isinstance(m, Method) and m.impl.trait in traits)
                    )
                    + promised
                )
            if len(found) > 1:
                places = ", ".join(
                    m.impl.node.loc.as_link() if isinstance(m, Method) else "builtin"
                    for m in found
                )
                raise TypeCheckError(
                    loc,
                    "ambiguous-method",
                    f"{t.describe(receiver)}.{name} is ambiguous: {places}",
                )
            if found:
                return found[0]
            own = ()
        return None

    def builtin(self, receiver: t.Type, name: str) -> View | Family | None:
        """A builtin method of a type: one its shape gives it, or `cast`,
        which every Pod type has."""
        views = self.views(receiver)
        if name in views:
            return views[name]
        pod = self.prelude_trait("Pod")
        if name == "cast" and self.implements(receiver, pod):
            return Family(lambda to, loc: self.cast(receiver, to, loc), pod)
        return None

    def cast(self, source: t.Type, target: t.Type, loc: Loc) -> View:
        """`value.cast::<To>()`: the bytes of a value as a value of another
        type of the same size. Both types are Pod, so every byte is data and
        every pattern of bits is a value.

        Two numbers are cast by one instruction or none. A value in memory is
        cast where it is: nothing is mutated, so it and the cast can share
        their bytes.
        """
        if not self.implements(target, self.prelude_trait("Pod")):
            raise TypeCheckError(
                loc,
                "unsatisfied-bound",
                f"{t.describe(target)} does not implement Pod, which a cast requires",
            )
        if t.is_rigid(source) or t.is_rigid(target):
            # The sizes are known where the method is lowered at its types;
            # what is lowered here is thrown away.
            nothing = lir.Unreachable(self.ir_type(target))
            return View(target, lambda _, ir, __, ___: lir.Seq(ir, nothing))
        sizes = tuple(
            0 if self.zero_size(x) else self.layout(x).size for x in (source, target)
        )
        if sizes[0] != sizes[1]:
            raise TypeCheckError(
                loc,
                "size-mismatch",
                f"a {t.describe(source)} is {sizes[0]} bytes and a"
                f" {t.describe(target)} is {sizes[1]}: a cast keeps every byte",
            )
        source, to = t.erase(source), t.erase(target)

        def apply(
            slots: Slots, ir: lir.Expr, _: tuple[lir.Expr, ...], __: str
        ) -> lir.Expr:
            if sizes[0] == 0:
                return lir.Seq(ir, lir.Nothing())
            was, now = self.scalar(source), self.scalar(to)
            if was is None and now is None:
                return ir
            if was is None:
                return self.load(to, ir)
            if now is None:
                slot = slots.take(self.layout(to))
                return lir.Seq(self.store(source, slot, 0, ir), slot)
            assert isinstance(source, t.PrimitiveType)
            assert isinstance(to, t.PrimitiveType)
            template = builtins.reinterpret(source.name, to.name, self.pointer.valtype)
            return lir.Builtin(template, (ir,), now)

        return View(target, apply)

    def packed(self, type_: t.StructType | t.RecordType) -> bool:
        """Whether a struct's or record's fields fill it: no byte of padding
        is between two of them or after the last."""
        sizes = (
            0 if self.zero_size(f.type) else self.layout(f.type).size
            for f in self.fields(type_)
        )
        return sum(sizes) == (0 if self.zero_size(type_) else self.layout(type_).size)

    def check_pod(self) -> None:
        """Check each claim that a struct is Pod, `derive(Pod)` or an impl
        written out: every field is Pod, and no byte of the struct is padding,
        which would be read as data."""
        pod = self.prelude_trait("Pod")
        for impl in self.declarations.impls:
            if impl.trait is not pod or impl.module is pod.module:
                continue
            loc = impl.node.loc
            type_ = (
                None
                if impl.node.formals
                else resolve(impl.node.type, Scope(impl.module.visible))
            )
            if not isinstance(type_, t.StructType):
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

    def constant(self, declared: t.ConstDecl) -> Typed:
        """A const's value: a number is the number, and a value in memory is
        the address of its bytes in the module's data, put there once."""
        if declared not in self.constants:
            self.constants[declared] = self.evaluate(declared)
        return self.constants[declared]

    def evaluate(self, declared: t.ConstDecl) -> Typed:
        """Work out a const. For now its value is a literal, and its type is
        Pod, so the value is its bytes and nothing else."""
        node, module = declared.node, declared.module
        type_ = self.resolve(node.type, Scope(module.visible))
        if not self.implements(type_, self.prelude_trait("Pod")):
            raise TypeCheckError(
                node.type.loc,
                "not-pod",
                f"a const is Pod, and {t.describe(type_)} is not",
            )
        if not is_constant(node.value):
            raise TypeCheckError(
                node.value.loc,
                "not-constant",
                "a const is a literal: a number, or an array or a record of literals",
            )
        name = f"const {module.name}.{node.name}"
        body = Body(self, Scope(module.visible), name, module, Slots(self.pointer))
        checked = body.check(node.value, type_)
        if self.zero_size(type_):
            return Typed(lir.Nothing(), type_)
        if self.scalar(type_) is not None:
            return Typed(checked, type_)
        address = self.static(self.encode(node.value, type_), self.layout(type_).align)
        return Typed(lir.Const(self.pointer, address), type_)

    def encode(self, node: ast.Expr, type_: t.Type) -> bytes:
        """The bytes of a literal of a Pod type, which has been checked
        against the type. No byte of a Pod value is padding, so its parts'
        bytes in order are its own."""
        match type_, node:
            case t.PrimitiveType(name=name), _:
                value = literal_value(node)
                assert value is not None
                size = self.layout(type_).size
                if name in builtins.FLOATS:
                    return struct.pack("<f" if size == 4 else "<d", value)
                assert isinstance(value, int)
                return (value % (1 << 8 * size)).to_bytes(size, "little")
            case t.ArrayType(element=element), ast.ArrayExpr(elements=elements):
                return b"".join(self.encode(e, element) for e in elements)
            case t.RecordType(fields=fields), ast.RecordExpr(fields=written):
                values = {f.name: f.value for f in written}
                return b"".join(self.encode(values[f.name], f.type) for f in fields)
            case _:
                raise AssertionError(f"not a literal of {t.describe(type_)}")

    def views(self, receiver: t.Type) -> Mapping[str, View]:
        """Builtin methods: Text's bytes and joining, spans, lengths, subspans."""
        match receiver:
            case t.PrimitiveType(name="Text"):
                return {
                    # A text is laid out as the span of its bytes.
                    "utf8": View(builtins.BYTES, lambda _, ir, __, ___: ir),
                    "concat": View(
                        TEXT,
                        lambda slots, ir, arguments, site: self.concat(
                            slots, ir, arguments[0], site
                        ),
                        (TEXT,),
                    ),
                }
            case t.ArrayType(element=element):
                return {
                    "len": View(
                        USIZE,
                        lambda _, ir, __, ___: lir.Seq(
                            ir, lir.Const(self.pointer, receiver.count)
                        ),
                    ),
                    "span": View(
                        t.SpanType(element),
                        lambda slots, ir, _, site: self.span(slots, ir, receiver, site),
                    ),
                }
            case t.BoxType(element=t.ArrayType(element=element) as array):
                # A span of a boxed array refers to the box itself.
                return {
                    "span": View(
                        t.SpanType(element),
                        lambda slots, ir, _, __: self.share(slots, ir, array),
                    )
                }
            case t.SpanType(element=element):
                return {
                    "make": View(
                        receiver,
                        lambda slots, _, arguments, site: self.make(
                            slots, element, arguments[0], arguments[1], site
                        ),
                        (USIZE, t.FnType((USIZE,), element)),
                        static=True,
                    ),
                    "len": View(USIZE, lambda _, ir, __, ___: self.read(ir, 2)),
                    "subspan": View(
                        receiver,
                        lambda slots, ir, arguments, site: self.subspan(
                            slots, receiver, ir, arguments, site
                        ),
                        (USIZE, USIZE),
                    ),
                }
            case _:
                return {}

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
            header = resolve(impl.node.type, Scope({**impl.module.visible, **bound}))
        except TypeCheckError:
            return None
        if header != receiver:
            return None
        for formal in formals:
            for node in formal.bounds:
                trait = trait_named(node, impl.module.visible)
                if not self.implements(bound[formal.name], trait):
                    return None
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

    def check_written_types(self) -> None:
        """Check every type a declaration writes against its bounds, once.

        Each type parameter is rigid here, as in a body, so a field, case,
        signature or impl header that would break a bound is an error whether
        or not anything uses it.
        """
        for module, node in self.declarations.definitions:
            scope = self.rigid(module.visible, module, node_formals(node))
            match node:
                case ast.Struct(field_list=fields):
                    written = tuple(f.declaration.type for f in fields)
                case ast.Enum(cases=cases):
                    written = tuple(f.declaration.type for c in cases for f in c.fields)
                case ast.Trait():
                    trait = module.visible[node.name]
                    assert isinstance(trait, t.TraitDecl)
                    self_type = t.ParamType("Self", self.required(trait), None)
                    for d in node.body:
                        self.check_signature(
                            d, {**scope.types, "Self": self_type}, module
                        )
                    continue
                case ast.Impl():
                    header = self.resolve(node.type, scope)
                    for d in node.def_list:
                        self.check_signature(d, {**scope.types, "Self": header}, module)
                    continue
            for written_type in written:
                self.resolve(written_type, scope)
            # A type that holds itself has no size, whoever uses it.
            declaration = module.visible[node.name]
            arguments = tuple(
                self.parameter(f, None, module) for f in node_formals(node)
            )
            if isinstance(declaration, t.StructDecl):
                self.layout(t.StructType(declaration, arguments))
            elif isinstance(declaration, t.EnumDecl):
                self.layout(t.EnumType(declaration, arguments))

    def check_signature(
        self,
        node: ast.Def,
        types: Mapping[str, t.Type | Declaration],
        module: t.Module,
    ) -> None:
        scope = self.rigid(types, module, node.formals)
        for p in node.params:
            self.resolve(p.type, scope)
        if node.return_type is not None:
            self.resolve(node.return_type, scope)

    def rigid(
        self,
        types: Mapping[str, t.Type | Declaration],
        module: t.Module,
        formals: tuple[ast.Formal, ...],
    ) -> Scope:
        """A scope where each type parameter is rigid and stands for nothing."""
        return Scope(
            {**types, **{f.name: self.parameter(f, None, module) for f in formals}}
        )

    def header(self, impl: t.ImplDecl) -> t.Type:
        """The type an impl is for, its own type parameters rigid."""
        scope = self.rigid(impl.module.visible, impl.module, impl.node.formals)
        return resolve(impl.node.type, scope)

    def check_supertraits(self) -> None:
        """A trait impl's type implements the trait's supertraits."""
        for impl in self.declarations.impls:
            if impl.trait is not None:
                self.match(impl, self.header(impl))

    def check_implementations(self) -> None:
        """A trait's method is implemented with the signature the trait gives it.

        The trait's `Self` is the impl's type. A method's own type parameters
        correspond by position, and each has the bounds its counterpart has.
        """
        for impl in self.declarations.impls:
            trait = impl.trait
            if trait is None:
                continue
            types = self.rigid(impl.module.visible, impl.module, impl.node.formals)
            self_type = resolve(impl.node.type, types)
            for d in impl.node.def_list:
                required = next(m for m in trait.node.body if m.name == d.name)
                visible = {**trait.module.visible, "Self": self_type}
                wanted = self.shape(required, visible, trait.module)
                written = {**types.types, "Self": self_type}
                if wanted == self.shape(d, written, impl.module):
                    continue
                scope = self.rigid(visible, trait.module, required.formals)
                spelled = ", ".join(
                    t.describe(resolve(p.type, scope)) for p in required.params
                )
                result = (
                    UNIT
                    if required.return_type is None
                    else resolve(required.return_type, scope)
                )
                raise TypeCheckError(
                    d.loc,
                    "signature-mismatch",
                    f"{d.name} must take ({spelled}) -> {t.describe(result)}"
                    f" to implement {trait.name}",
                )

    def shape(
        self,
        node: ast.Def,
        types: Mapping[str, t.Type | Declaration],
        module: t.Module,
    ) -> tuple[object, ...]:
        """A method's signature, to compare with another's: its own type
        parameters are named by position, so their names do not matter."""
        formals = {
            f.name: t.ParamType(
                f"#{index}",
                tuple(
                    sorted(
                        self.parameter(f, None, module).bounds,
                        key=lambda b: b.qualified,
                    )
                ),
                None,
            )
            for index, f in enumerate(node.formals)
        }
        scope = Scope({**types, **formals})
        return (
            node.has_self,
            tuple(formals.values()),
            tuple(resolve(p.type, scope) for p in node.params),
            UNIT if node.return_type is None else resolve(node.return_type, scope),
        )

    def check_overlaps(self) -> None:
        """Two impls that give one type the same method are an error where
        they are declared, when every type of one is a type of the other.

        Impls that share only some of their types, like two blanket impls with
        different bounds, are found when a call sees both.
        """
        impls = self.declarations.impls
        for index, later in enumerate(impls):
            for earlier in impls[:index]:
                if earlier.trait is not later.trait:
                    continue
                names = {d.name for d in earlier.node.def_list}
                shared = tuple(d for d in later.node.def_list if d.name in names)
                if later.trait is None and not shared:
                    continue
                if (
                    self.match(earlier, self.header(later)) is None
                    and self.match(later, self.header(earlier)) is None
                ):
                    continue
                place = earlier.node.loc.as_link()
                if later.trait is None:
                    raise TypeCheckError(
                        shared[0].loc,
                        "duplicate-name",
                        f"duplicate method {shared[0].name!r}: the impl at"
                        f" {place} defines it for the same type",
                    )
                raise TypeCheckError(
                    later.node.loc,
                    "overlapping-impls",
                    f"this impl of {later.trait.name} and the one at {place}"
                    " are for the same type",
                )

    def check_declared(self) -> None:
        """Check every method where it is declared, called or not.

        Each type parameter is rigid and stands for nothing, so one check of a
        body holds for every type the method is later lowered at. Checking
        lowers as it goes; here that goes to a program that is thrown away.
        """
        scratch = Program(self.declarations, pointer=self.pointer)
        for module in self.declarations.modules.values():
            for constant in module.constants.values():
                scratch.constant(constant)
        for module, node in self.declarations.definitions:
            match node:
                case ast.Impl(def_list=defs):
                    types = self.rigid(module.visible, module, node.formals)
                    self_type = resolve(node.type, types)
                case ast.Trait(body=defs):
                    trait = module.visible[node.name]
                    assert isinstance(trait, t.TraitDecl)
                    types = Scope(module.visible)
                    self_type = t.ParamType("Self", self.required(trait), None)
                case _:
                    continue
            for d in defs:
                if d.body is not None:
                    scope = self.rigid(
                        {**types.types, "Self": self_type}, module, d.formals
                    )
                    name = f"{t.describe(self_type, qualified=True)}.{d.name}"
                    scratch.lower_method(d, scope, name, module)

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

    #
    # Representations
    #

    def ir_type(self, type_: t.Type) -> lir.Type:
        """What stands for a value of the type in Wasm: nothing for a type of
        size zero, a scalar for itself, and for a memory value its address."""
        if self.zero_size(type_):
            return lir.Empty()
        return self.scalar(type_) or self.pointer

    def scalar(self, type_: t.Type) -> lir.Scalar | None:
        """The Wasm type of a value a local holds whole, or None for a value
        that lives in memory."""
        match t.erase(type_):
            case t.PrimitiveType(name="Text" | "Unit"):
                return None
            case t.PrimitiveType(name="USize") | t.BoxType():
                return self.pointer
            case t.PrimitiveType(name=name):
                return lir.Scalar(builtins.VALTYPES[name])
            case _:
                return None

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

    def add(self, address: lir.Expr, offset: int) -> lir.Expr:
        """An address a constant number of bytes past another."""
        if offset == 0:
            return address
        if isinstance(address, lir.Frame):
            return lir.Frame(address.offset + offset, address.type)
        p = self.pointer.valtype
        return lir.Builtin(
            f"({p}.add {{0}} ({p}.const {offset}))", (address,), self.pointer
        )

    def load(self, type_: t.Type, address: lir.Expr, offset: int = 0) -> lir.Expr:
        """The value of a type that is at an address: a scalar is read, a
        memory value is its address, and one of size zero is nothing."""
        if self.zero_size(type_):
            return lir.Seq(address, lir.Nothing())
        scalar = self.scalar(type_)
        if scalar is None:
            return self.add(address, offset)
        bits, signed = self.bits(type_)
        return lir.Load(scalar, address, offset, bits, signed)

    def store(
        self, type_: t.Type, address: lir.Expr, offset: int, value: lir.Expr
    ) -> lir.Expr:
        """Put a value of a type at an address: a scalar is written, a memory
        value is copied, and one of size zero is only evaluated."""
        if self.zero_size(type_):
            return value
        if self.scalar(type_) is None:
            return lir.Copy(self.add(address, offset), value, self.layout(type_).size)
        return lir.Store(address, offset, value, self.bits(type_)[0])

    def bits(self, type_: t.Type) -> tuple[lir.Width, bool]:
        """How wide a scalar is in memory, and whether reading it extends its sign."""
        erased = t.erase(type_)
        if isinstance(erased, t.BoxType) or erased == USIZE:
            return (64 if self.word == 8 else 32), False
        assert isinstance(erased, t.PrimitiveType)
        bits = builtins.BITS[erased.name]
        assert bits != 0
        return bits, erased.name in builtins.SIGNED

    def before(self, type_: t.Type) -> int:
        """How many bytes of a box come before the value it holds: its count,
        and for an array its length, which a span of it will need."""
        erased = t.erase(type_)
        words = 2 if isinstance(erased, t.ArrayType) else 1
        align = 1 if self.zero_size(erased) else self.layout(erased).align
        return round_up(words * self.word, align)

    def get_field(self, type_: t.Type, index: int, receiver: lir.Expr) -> lir.Expr:
        """Read a struct's or a record's field from the struct's address."""
        fields = self.fields(type_)
        offsets, _ = self.arrange(tuple(f.type for f in fields))
        return self.load(fields[index].type, receiver, offsets[index])

    def static(self, content: bytes, align: int) -> int:
        """Put bytes in the module's data, and answer their address."""
        address = round_up(self.data_end, align)
        self.statics.append(lir.Data(address, content))
        self.data_end = address + len(content)
        return address

    def words(self, *values: int) -> bytes:
        return b"".join(v.to_bytes(self.word, "little", signed=v < 0) for v in values)

    def text(self, content: bytes) -> lir.Expr:
        """A text literal: in the module's data, a boxed array of its bytes,
        then a span over it. The array's count of -1 says it is never freed.
        Equal literals are one."""
        if content not in self.texts:
            word = self.word
            box = round_up(self.data_end, word)
            padding = bytes(-len(content) % word)
            array = self.words(-1, len(content)) + content + padding
            span = self.words(box, 0, len(content))
            self.static(array + span, word)
            self.texts[content] = box + len(array)
        return lir.Const(self.pointer, self.texts[content])

    def export_main(self, name: str, result: t.Type) -> None:
        """Export the entry as `main`. One that answers a memory value or a
        box is wrapped: the host does not say where to put a result, and
        nobody would release it."""
        main = self.functions[name]
        if not self.in_memory(result) and not self.counted(result):
            self.functions[name] = replace(main, export="main")
            return
        slots = Slots(self.pointer)
        if self.in_memory(result):
            into = slots.take(self.layout(result))
            body = in_turn(
                (lir.Call(name, (), self.pointer, into), self.drop(result, into))
            )
        else:
            erased = t.erase(result)
            assert isinstance(erased, t.BoxType)
            release = self.release_box(erased.element)
            body = lir.Call(release, (lir.Call(name, (), self.pointer),), lir.Empty())
        self.functions["@main"] = lir.Function(
            "@main", (), lir.Empty(), body, export="main", frame=slots.frame
        )

    def in_memory(self, type_: t.Type) -> bool:
        """Whether a value of the type is bytes in memory, handled by address."""
        return not self.zero_size(type_) and self.scalar(type_) is None

    def read(self, address: lir.Expr, index: int) -> lir.Expr:
        """One of the words at an address, such as a span's count."""
        bits: lir.Width = 64 if self.word == 8 else 32
        return lir.Load(self.pointer, address, index * self.word, bits)

    def write(self, address: lir.Expr, index: int, value: lir.Expr | int) -> lir.Expr:
        """Set one of the words at an address."""
        bits: lir.Width = 64 if self.word == 8 else 32
        if isinstance(value, int):
            value = lir.Const(self.pointer, value)
        return lir.Store(address, index * self.word, value, bits)

    def bytes_of(self, span: lir.Expr) -> lir.Expr:
        """Where a span of bytes starts: past its box's two words, at its offset."""
        p = self.pointer.valtype
        return lir.Builtin(
            f"({p}.add ({p}.add {{0}} ({p}.const {2 * self.word})) {{1}})",
            (self.read(span, 0), self.read(span, 1)),
            self.pointer,
        )

    def span_of(
        self, slots: Slots, box: lir.Expr, offset: lir.Expr | int, count: lir.Expr | int
    ) -> tuple[tuple[lir.Expr, ...], lir.Expr]:
        """A new span: what writes it, and its address."""
        slot = slots.take(self.layout(builtins.BYTES))
        return (
            self.write(slot, 0, box),
            self.write(slot, 1, offset),
            self.write(slot, 2, count),
        ), slot

    def span(
        self, slots: Slots, array: lir.Expr, type_: t.ArrayType, site: str
    ) -> lir.Expr:
        """A span over all of an array, which goes into a new box for it: a
        count of 1, the length, then the elements. The span owns the box."""
        size = 0 if self.zero_size(type_) else self.layout(type_).size
        header = self.before(type_)
        box = lir.Local(site + ".box", self.pointer)
        made = lir.Call(
            "@alloc", (lir.Const(self.pointer, header + size),), self.pointer
        )
        elements = self.add(box, header)
        count = lir.Const(self.pointer, type_.count)
        fill = (
            (
                lir.Copy(elements, array, size),
                lir.Call(
                    self.each("retain", type_.element), (elements, count), lir.Empty()
                )
                if self.counted(type_.element)
                else lir.Nothing(),
            )
            if size
            else (array,)
        )
        writes, slot = self.span_of(slots, box, 0, type_.count)
        self.own(slots, t.SpanType(type_.element), slot)
        counts = (self.write(box, 0, 1), self.write(box, 1, type_.count))
        return lir.Let(box.name, made, run_then((*counts, *fill, *writes), slot))

    def make(
        self,
        slots: Slots,
        element: t.Type,
        count: lir.Expr,
        each: lir.Expr,
        site: str,
    ) -> lir.Expr:
        """`Span<T>.make(count, each)`: a span over a new boxed array of
        `count` values, the one at each index what a closure answers for it.
        This is the one way to an array whose length is known only when the
        program runs; the span owns the box. A count whose bytes no memory
        could hold traps before any are asked for."""
        p = self.pointer.valtype
        header = self.before(t.ArrayType(element, t.LengthType(1)))
        stride = 0 if self.zero_size(element) else self.layout(element).stride
        most = ((1 << (8 * self.word - 1)) - header) // max(stride, 1)
        length = lir.Local(site + ".count", self.pointer)
        closure = lir.Local(site + ".each", self.pointer)
        box = lir.Local(site + ".box", self.pointer)
        size = lir.Builtin(
            f"({p}.add ({p}.const {header}) ({p}.mul {{0}} ({p}.const {stride})))",
            (length,),
            self.pointer,
        )
        fits = lir.Builtin(f"({p}.le_u {{0}} ({p}.const {most}))", (length,), I32)
        made = lir.If(
            fits,
            lir.Call("@alloc", (size,), self.pointer),
            lir.Unreachable(self.pointer),
        )
        filled = lir.Call(
            self.fill(element),
            (
                self.add(box, header),
                lir.Const(self.pointer, 0),
                length,
                lir.Load(I32, closure, 0, 32),
                self.read(closure, 1),
            ),
            lir.Empty(),
        )
        writes, slot = self.span_of(slots, box, 0, length)
        self.own(slots, t.SpanType(element), slot)
        counts = (self.write(box, 0, 1), self.write(box, 1, length))
        body = lir.Let(box.name, made, run_then((*counts, filled, *writes), slot))
        return lir.Let(length.name, count, lir.Let(closure.name, each, body))

    def fill(self, element: t.Type) -> str:
        """The function that fills the values of a new array from an index on,
        each with what a closure answers for its index: a loop, written as a
        tail call. The closure is given as its code and its environment."""
        name = f"@make each {t.describe(t.erase(element), qualified=True)}"
        if name in self.functions:
            return name
        p = self.pointer.valtype
        at, index = lir.Local("at", self.pointer), lir.Local("index", self.pointer)
        count, env = lir.Local("count", self.pointer), lir.Local("env", self.pointer)
        code = lir.Local("code", I32)
        prelude = self.declarations.modules[modules.prelude().name]
        slots = Slots(self.pointer)
        body = Body(self, Scope(prelude.visible), name, prelude, slots)
        # The code owns the environment it is called with, and this loop
        # only reads the closure: one more owner for each call.
        kept = lir.Call("@retain", (env,), lir.Empty())
        value = body.invoke(code, False, (Typed(index, USIZE),), element, "each", env)
        stored = self.store(element, at, 0, body.take(value))
        stride = 0 if self.zero_size(element) else self.layout(element).stride
        after = lir.Builtin(f"({p}.add {{0}} ({p}.const 1))", (index,), self.pointer)
        rest = lir.Call(
            name, (self.add(at, stride), after, count, code, env), lir.Empty()
        )
        done = lir.Builtin(f"({p}.eq {{0}} {{1}})", (index, count), I32)
        loop = lir.If(done, lir.Nothing(), run_then((kept, stored), rest))
        self.functions[name] = lir.Function(
            name,
            (at, index, count, code, env),
            lir.Empty(),
            self.finish(loop, UNIT, slots),
            frame=slots.frame,
        )
        return name

    def share(self, slots: Slots, box: lir.Expr, type_: t.ArrayType) -> lir.Expr:
        """A span over all of a boxed array: one more owner of the same box."""
        held = slots.local(self.pointer)
        writes, slot = self.span_of(slots, held, 0, type_.count)
        self.own(slots, t.SpanType(type_.element), slot)
        kept = lir.Call("@retain", (held,), lir.Empty())
        return lir.Let(held.name, box, run_then((kept, *writes), slot))

    def subspan(
        self,
        slots: Slots,
        type_: t.Type,
        span: lir.Expr,
        arguments: tuple[lir.Expr, ...],
        site: str,
    ) -> lir.Expr:
        """`s.subspan(start, count)`: count values from start, within s's
        count: one more owner of the same boxed array."""
        p = self.pointer.valtype
        held = lir.Local(site, self.pointer)
        start = lir.Local(site + ".start", self.pointer)
        count = lir.Local(site + ".count", self.pointer)
        outside = lir.Builtin(
            f"(i32.or ({p}.gt_u {{0}} {{1}}) ({p}.gt_u {{2}} ({p}.sub {{1}} {{0}})))",
            (start, self.read(held, 2), count),
            I32,
        )
        offset = lir.Builtin(
            f"({p}.add {{0}} {{1}})", (self.read(held, 1), start), self.pointer
        )
        writes, slot = self.span_of(slots, self.read(held, 0), offset, count)
        self.own(slots, type_, slot)
        kept = lir.Call("@retain", (self.read(held, 0),), lir.Empty())
        checked = lir.If(
            outside, lir.Unreachable(self.pointer), run_then((*writes, kept), slot)
        )
        first, second = arguments
        return lir.Let(
            held.name,
            span,
            lir.Let(start.name, first, lir.Let(count.name, second, checked)),
        )

    def concat(
        self, slots: Slots, left: lir.Expr, right: lir.Expr, site: str
    ) -> lir.Expr:
        """`a.concat(b)`: a's bytes then b's, copied into a new boxed array.

        When either is empty, the other is the answer and nothing is copied.
        """
        return self.join(slots, (b"", b"", b""), (left, right), site)

    def join(
        self,
        slots: Slots,
        literals: tuple[bytes, ...],
        values: tuple[lir.Expr, ...],
        site: str,
    ) -> lir.Expr:
        """One text: `literals[0]`, `values[0]`, `literals[1]`, and so on.

        Everything is copied once, into one new boxed array: each literal from
        the module's data, where they are stored end to end, and each value
        from its own bytes. With nothing to join, the one text there is
        answers.
        """
        if not values:
            return self.text(literals[0])
        if len(values) == 1 and not any(literals):
            return values[0]
        p = self.pointer.valtype
        data = self.static(b"".join(literals), 1) if any(literals) else 0
        box = lir.Local(site, self.pointer)
        total = lir.Local(site + ".length", self.pointer)
        held = tuple(lir.Local(f"{site}.{i}", self.pointer) for i in range(len(values)))
        # Where each value goes: after the literal before it.
        at = tuple(lir.Local(f"{site}.at{i}", self.pointer) for i in range(len(values)))
        bytes_ = self.add(box, 2 * self.word)

        def after(index: int) -> lir.Expr:
            """Where the literal after a value goes, plus that literal's length."""
            return lir.Builtin(
                f"({p}.add ({p}.add {{0}} {{1}}) ({p}.const {len(literals[index + 1])}))",
                (at[index], self.read(held[index], 2)),
                self.pointer,
            )

        def literal(index: int, to: lir.Expr) -> tuple[lir.Expr, ...]:
            start = data + sum(map(len, literals[:index]))
            length = len(literals[index])
            copy = lir.Builtin(
                f"(memory.copy ({p}.add {{0}} {{1}}) ({p}.const {start})"
                f" ({p}.const {length}))",
                (bytes_, to),
                lir.Empty(),
            )
            return (copy,) if length else ()

        copies = literal(0, lir.Const(self.pointer, 0))
        for index, value in enumerate(held):
            copy = lir.Builtin(
                f"(memory.copy ({p}.add {{0}} {{1}}) {{2}} {{3}})",
                (bytes_, at[index], self.bytes_of(value), self.read(value, 2)),
                lir.Empty(),
            )
            end = lir.Builtin(
                f"({p}.add {{0}} {{1}})", (at[index], self.read(value, 2)), self.pointer
            )
            copies += (copy, *literal(index + 1, end))
        made = lir.Call("@alloc_bytes", (total,), self.pointer)
        writes, slot = self.span_of(slots, box, 0, total)
        self.own(slots, TEXT, slot)
        body: lir.Expr = lir.Let(box.name, made, run_then((*copies, *writes), slot))
        body = lir.Let(total.name, after(len(values) - 1), body)
        for index in reversed(range(len(values))):
            start = (
                lir.Const(self.pointer, len(literals[0]))
                if index == 0
                else after(index - 1)
            )
            body = lir.Let(at[index].name, start, body)
        for local, value in reversed(tuple(zip(held, values, strict=True))):
            body = lir.Let(local.name, value, body)
        return body

    def index_in_table(self, function: str) -> lir.Expr:
        """A function's index in the table, entering it if it is new."""
        index = self.table.setdefault(function, len(self.table))
        return lir.FunctionIndex(function, index)

    def cases(self, type_: t.EnumType) -> tuple[tuple[str, tuple[t.Field, ...]], ...]:
        """Each case's name and fields, at the enum's type arguments."""
        formals = (f.name for f in type_.declaration.node.formals)
        scope = Scope(
            {
                **type_.declaration.module.visible,
                **dict(zip(formals, type_.arguments, strict=True)),
            }
        )
        return tuple(
            (
                c.name,
                tuple(
                    t.Field(f.declaration.name, resolve(f.declaration.type, scope))
                    for f in c.fields
                ),
            )
            for c in type_.declaration.node.cases
        )

    def exhaustive(
        self, rows: tuple[tuple[ast.Pattern, ...], ...], types: tuple[t.Type, ...]
    ) -> bool:
        """Whether some row matches every tuple of values of these types."""
        return not self.useful(rows, (WILDCARD,) * len(types), types)

    def useful(
        self,
        rows: tuple[tuple[ast.Pattern, ...], ...],
        row: tuple[ast.Pattern, ...],
        types: tuple[t.Type, ...],
    ) -> bool:
        """Whether `row` matches some tuple of values that no row of `rows` does.

        A match covers every value when a row of wildcards is of no use after
        its arms, and an arm can be reached when it is of use after the arms
        before it.

        The first column splits by what its type can be: each case of an enum,
        each Bool, the fields of a struct or record. A pattern that matches
        anything stays in every split; a type with no such split, like Int32,
        is told apart only by the literals written. A column where neither
        `row` nor any of `rows` tests anything is not split, which is also what
        ends the descent into a recursive enum.
        """
        if not types:
            return not rows
        first, rest = types[0], types[1:]
        head = row[0]
        splits = self.splits(first)
        if irrefutable(head):
            if not splits or all(irrefutable(r[0]) for r in rows):
                kept = tuple(r[1:] for r in rows if irrefutable(r[0]))
                return self.useful(kept, row[1:], rest)
        elif not splits:
            splits = (Split((), lambda p: () if same_literal(p, head) else None),)
        return any(
            self.useful(
                tuple(
                    opened + r[1:]
                    for r in rows
                    if (opened := split.open(r[0])) is not None
                ),
                mine + row[1:],
                split.types + rest,
            )
            for split in splits
            if (mine := split.open(head)) is not None
        )

    def splits(self, type_: t.Type) -> tuple[Split, ...]:
        """The ways a value of the type can be made, when they can be listed."""

        def anything(width: int) -> tuple[ast.Pattern, ...]:
            return (WILDCARD,) * width

        match type_:
            case t.BoxType(element=element):
                # A pattern meets what a box holds, not the box.
                return self.splits(element)
            case t.EnumType():

                def case(name: str, fields: tuple[t.Field, ...]) -> Split.Open:
                    return lambda p: (
                        tuple(field_pattern(p, f.name) for f in fields)
                        if isinstance(p, ast.CasePattern) and p.case == name
                        else anything(len(fields))
                        if irrefutable(p)
                        else None
                    )

                return tuple(
                    Split(tuple(f.type for f in payload), case(name, payload))
                    for name, payload in self.cases(type_)
                )
            case t.PrimitiveType(name="Bool"):

                def value(wanted: bool) -> Split.Open:
                    return lambda p: (
                        ()
                        if irrefutable(p)
                        or (
                            isinstance(p, ast.LiteralPattern)
                            and isinstance(p.value, ast.BoolExpr)
                            and p.value.value == wanted
                        )
                        else None
                    )

                return (Split((), value(True)), Split((), value(False)))
            case t.StructType() | t.RecordType():
                fields = self.fields(type_)
                return (
                    Split(
                        tuple(f.type for f in fields),
                        lambda p: (
                            tuple(field_pattern(p, f.name) for f in fields)
                            if isinstance(p, ast.StructPattern)
                            else anything(len(fields))
                            if irrefutable(p)
                            else None
                        ),
                    ),
                )
            case _:
                return ()

    def fields(self, type_: t.Type) -> tuple[t.Field, ...]:
        match type_:
            case t.StructType(declaration=declaration):
                formals = (f.name for f in declaration.node.formals)
                scope = Scope(
                    {
                        **declaration.module.visible,
                        **dict(zip(formals, type_.arguments, strict=True)),
                    }
                )
                return tuple(
                    t.Field(f.declaration.name, resolve(f.declaration.type, scope))
                    for f in declaration.node.field_list
                )
            case t.RecordType(fields=fields):
                return fields
            case _:
                return ()


#
# Scopes
#


@dataclass(frozen=True)
class Typed:
    """A lowered expression and the source type it has.

    For a memory value the expression is its address: where the bytes are.
    """

    ir: lir.Expr
    type: t.Type
    # Set while this call owns the value and has yet to hand it on or release
    # it: a value it just made, or a variable at its last use. Without it the
    # value is read out of something that outlives the reading.
    owned: Owned | None = None


@dataclass(eq=False)
class Owned:
    """A value a call owns: where it is, for its release, and its type. `place`
    is good anywhere in the function: an address in the frame, or a local of
    the function's own."""

    place: lir.Expr
    type: t.Type


@dataclass(eq=False)
class Var:
    """A variable of a body, while its uses are traced: two of one name are
    two variables."""

    name: str


@dataclass
class Uses:
    """Where the variables of the bodies traced so far are used last, by the
    identity of the syntax: what lowering asks so that a value is handed on
    at its last use and released where it is used no more."""

    # A mention of a variable, to the variable that is used last there: the
    # one named, or `self` when a field of it is.
    last: dict[int, str] = field(default_factory=dict[int, str])
    # An expression, to the variables released on entry to it, which neither
    # it nor what follows uses: a branch, or a body and its parameters.
    dead: dict[int, tuple[str, ...]] = field(default_factory=dict[int, tuple[str, ...]])
    # An `and` or an `or`, to the variables released when its right side is
    # not evaluated.
    skipped: dict[int, tuple[str, ...]] = field(
        default_factory=dict[int, tuple[str, ...]]
    )
    # A closure, to the variables it captures that are used last there.
    moved: dict[int, frozenset[str]] = field(default_factory=dict[int, frozenset[str]])
    # The body of a `let` or of an arm, to the names bound for it that it
    # never uses.
    unused: dict[int, frozenset[str]] = field(default_factory=dict[int, frozenset[str]])
    # The mentions that take a counted copy, since a later operand of an
    # expression around them hands the variable away.
    copied: set[int] = field(default_factory=set[int])


@dataclass(frozen=True)
class Layout:
    """A value's size and alignment in memory, in bytes."""

    size: int
    align: int

    @property
    def stride(self) -> int:
        """How far apart two of these are in an array."""
        return round_up(self.size, self.align)


@dataclass
class Slots:
    """The stack memory one call keeps: its memory parameters first, where the
    caller put them, then a slot for each memory value its body makes. A slot
    is never reused, so an address in the frame stays good for the call."""

    pointer: lir.Scalar
    size: int = 0
    # Where the memory parameters end and the call's own slots start.
    parameters: int = 0
    # What the call releases when it ends: a closure's code, its environment.
    cleanup: list[lir.Expr] = field(default_factory=lambda: list[lir.Expr]())
    made: int = 0
    # What the call owns and has yet to hand on or release, in the order it
    # came to own it; and where in that list the expression being lowered
    # began. An expression releases what it leaves here once its value no
    # longer reads from it.
    pending: list[Owned] = field(default_factory=lambda: list[Owned]())
    mark: int = 0
    # Each memory parameter, by its name: where the frame keeps room for it,
    # and its type.
    given: dict[str, tuple[int, t.Type]] = field(
        default_factory=lambda: dict[str, tuple[int, t.Type]]()
    )

    def take(self, layout: Layout) -> lir.Frame:
        offset = round_up(self.size, layout.align)
        self.size = offset + layout.size
        return lir.Frame(offset, self.pointer)

    def local(self, type_: lir.Type) -> lir.Local:
        """A local of the call's own, read again when the call ends: bound at
        most once, and zero until then."""
        self.made += 1
        return lir.Local(f"{OWN}{self.made}", type_)

    @property
    def frame(self) -> int:
        return round_up(self.size, FRAME_ALIGN)


def round_up(value: int, to: int) -> int:
    return (value + to - 1) // to * to


@dataclass(frozen=True)
class Scope:
    """What names mean in a body: types by Upper names, values by lower ones.

    A bound type parameter maps to its concrete type, and a value maps to the
    expression that reads it.
    """

    types: Mapping[str, t.Type | Declaration]
    values: Mapping[str, Typed] = field(default_factory=dict[str, Typed])

    def lookup_type(self, name: str, loc: Loc) -> t.Type | Declaration:
        if name not in self.types:
            raise TypeCheckError(loc, "missing-symbol", f"unknown type {name!r}")
        return self.types[name]

    def lookup_value(self, name: str, loc: Loc) -> Typed:
        if name not in self.values:
            raise TypeCheckError(loc, "missing-symbol", f"unknown name {name!r}")
        return self.values[name]

    def define_value(self, name: str, value: Typed) -> Scope:
        return replace(self, values={**self.values, name: value})


#
# Expressions
#


@dataclass(frozen=True)
class Body:
    """Check and lower the expressions of one specialized body.

    `function` names the function being lowered; its closures are named after it.
    `module` is where the body is written, which decides the impls in scope.
    """

    program: Program
    scope: Scope
    function: str
    module: t.Module
    slots: Slots

    def check(self, node: ast.Expr, expected: t.Type) -> lir.Expr:
        return self.checked(node, expected).ir

    def checked(self, node: ast.Expr, expected: t.Type) -> Typed:
        """Lower an expression that must have a type."""
        value = self.lower(node, expected)
        self.coerce(value, expected, node.loc)
        return value

    def lower(self, node: ast.Expr, expected: t.Type | None = None) -> Typed:
        """Lower an expression; `expected`, when given, is only a hint.

        Literals whose type depends on their context use it; callers that need
        the type exactly call `check`. What the expression came to own and
        handed to nobody is released after it, once its value does not read
        from that.
        """
        slots = self.slots
        outer, mark = slots.mark, len(slots.pending)
        slots.mark = mark
        value = self.form(node, expected)
        slots.mark = outer
        return self.settle(value, mark)

    def form(self, node: ast.Expr, expected: t.Type | None = None) -> Typed:
        """Lower an expression by what it is."""
        match node:
            case ast.BoolExpr(value=value):
                return Typed(lir.Const(I32, int(value)), BOOL)
            case ast.IntExpr() | ast.FloatExpr() | ast.UnaryExpr() if (
                value := literal_value(node)
            ) is not None:
                return self.literal(value, expected, node.loc)
            case ast.StringExpr(value=value):
                return Typed(self.program.text(value.encode("utf-8")), TEXT)
            case ast.LidExpr(name=name):
                constants = self.module.constants
                parameter = self.scope.types.get(name)
                if name in self.scope.values:
                    return self.used(node, self.scope.values[name])
                if isinstance(parameter, t.ParamType):
                    # A const parameter is the number it stands for.
                    count = lir.Const(self.program.pointer, t.number(parameter))
                    return Typed(count, USIZE)
                if name in constants:
                    return self.program.constant(constants[name])
                return self.scope.lookup_value(name, node.loc)
            case ast.ParenExpr(value=None):
                return Typed(lir.Nothing(), UNIT)
            case ast.ParenExpr(value=value) if value is not None:
                return self.lower(value, expected)
            case ast.LetExpr():
                return self.let(node, expected)
            case ast.SequenceExpr(left=left, right=right):
                first = self.lower(left, UNIT)
                if first.type != UNIT:
                    raise TypeCheckError(
                        left.loc,
                        "unused-value",
                        f"this {t.describe(first.type)} is dropped by the `;`"
                        " after it; write `let _ = ... in` to drop a value",
                    )
                then = self.lower(right, expected)
                return Typed(lir.Seq(first.ir, then.ir), then.type, then.owned)
            case ast.IfExpr():
                return self.if_expr(node, expected)
            case ast.UnaryExpr(operator="&"):
                return self.box(node, expected)
            case ast.UnaryExpr():
                return self.unary(node)
            case ast.DerefExpr():
                boxed = self.lower(node.receiver)
                if not isinstance(boxed.type, t.BoxType):
                    raise TypeCheckError(
                        node.loc,
                        "type-mismatch",
                        f"`.*` copies out of a box, and a {t.describe(boxed.type)}"
                        " is not one",
                    )
                return self.deref(boxed)
            case ast.BinaryExpr():
                return self.binary(node)
            case ast.ConversionExpr():
                return self.conversion(node)
            case ast.FmtExpr():
                return self.fmt(node)
            case ast.ArrayExpr():
                return self.array(node, expected)
            case ast.RecordExpr():
                return self.record(node, expected)
            case ast.CaseExpr():
                return self.case(node, expected)
            case ast.LambdaExpr():
                return self.closure(node, expected)
            case ast.CallExpr():
                return self.call_closure(node)
            case ast.MatchExpr():
                return self.match(node, expected)
            case ast.ConstructionExpr():
                return self.construct(node, expected)
            case ast.DotExpr():
                return self.dot(node)
            case ast.IndexExpr():
                return self.index(node)
            case ast.MethodCallExpr():
                # A method of the box itself, or else of what it holds.
                receiver = self.lower(node.receiver)
                while (
                    isinstance(receiver.type, t.BoxType)
                    and self.program.lookup(
                        receiver.type, node.method, node.loc, self.module
                    )
                    is None
                ):
                    receiver = self.deref(receiver)
                return self.call(receiver.type, receiver, node, expected)
            case ast.StaticMethodCallExpr():
                if isinstance(node.receiver, ast.IdType):
                    named = self.scope.types.get(node.receiver.name)
                    if isinstance(named, t.TraitDecl):
                        return self.call_through(named, node, expected)
                owner = resolve(node.receiver, self.scope)
                return self.call(owner, None, node, expected)
            case _:
                raise NotImplementedError()

    def literal(self, value: int | float, expected: t.Type | None, loc: Loc) -> Typed:
        """A number literal, with its sign.

        An integer literal is of the integer type expected, or else Int32; a
        float literal is a Float32 if that is expected, or else a Float64.
        """
        if isinstance(value, float):
            type_ = FLOAT32 if expected == FLOAT32 else FLOAT64
            if not builtins.float_fits(value, type_.name):
                raise TypeCheckError(
                    loc,
                    "literal-out-of-range",
                    f"this literal is too large for a {t.describe(type_)}",
                )
        else:
            type_ = (
                expected
                if isinstance(expected, t.PrimitiveType)
                and expected.name in builtins.INTEGERS
                else INT32
            )
            if not builtins.literal_fits(
                value, type_.name, self.program.pointer.valtype
            ):
                raise TypeCheckError(
                    loc, "literal-out-of-range", f"{value} is not a {t.describe(type_)}"
                )
        valtype = builtins.valtype(type_.name, self.program.pointer.valtype)
        return Typed(lir.Const(lir.Scalar(valtype), value), type_)

    def coerce(self, value: Typed, expected: t.Type, loc: Loc) -> lir.Expr:
        """Pass a value where a type is expected; the two must be equal."""
        if value.type == expected:
            return value.ir
        raise TypeCheckError(
            loc,
            "type-mismatch",
            f"expected {t.describe(expected)}, found {t.describe(value.type)}",
        )

    def type_of(self, node: ast.Type) -> t.Type:
        """Resolve a written type, checking each struct's bounds on its arguments."""
        return self.program.resolve(node, self.scope)

    def bind(self, name: str, value: Typed) -> Body:
        return replace(self, scope=self.scope.define_value(name, value))

    #
    # Ownership
    #
    # A variable owns its value, and so does the call for a value it just
    # made. The last use of a value hands it on: to a callee, into a new
    # value, to the caller. A use before the last counts one more owner of
    # each block the value holds, and reading counts nothing. What is handed
    # to nobody is released where it is used no more. This is the counting of
    # Perceus (Reinking, Xie, de Moura and Leijen, 2021), without its reuse.
    #

    def used(self, node: ast.LidExpr, value: Typed) -> Typed:
        """A variable's value where it is mentioned. At its last mention the
        call owns the value as it owns one it just made: the next to take it
        owns it, and otherwise it is released. A field of `self` read by its
        name is read out of `self`, which is what is used last there."""
        program = self.program
        if id(node) in program.uses.copied and program.counted(value.type):
            # A copy of the call's own, where the variable is: its bytes stay
            # as they are whoever the variable goes to.
            kept = program.retain(value.type, value.ir)
            owned = program.own(self.slots, value.type, value.ir)
            return Typed(lir.Seq(kept, value.ir), value.type, owned)
        dying = program.uses.last.get(id(node))
        if dying is None:
            return value
        if dying != node.name:
            owner = self.scope.values[dying]
            self.program.own(self.slots, owner.type, owner.ir)
            return value
        return replace(value, owned=self.program.own(self.slots, value.type, value.ir))

    def claim(self, value: Typed) -> bool:
        """Take over a value this call owns, if it does: it is pending no more."""
        pending = self.slots.pending
        if value.owned is None or all(o is not value.owned for o in pending):
            return False
        pending[:] = [o for o in pending if o is not value.owned]
        return True

    def take(self, value: Typed) -> lir.Expr:
        """A value for a new owner, which stores it or passes it on. One this
        call owns is handed over; of any other, each block it holds counts
        one more owner."""
        if self.claim(value) or not self.program.counted(value.type):
            return value.ir
        held = self.slots.local(self.program.ir_type(value.type))
        kept = self.program.retain(value.type, held)
        return lir.Let(held.name, value.ir, lir.Seq(kept, held))

    def hold(self, value: Typed) -> lir.Expr:
        """A value for a variable or a callee to own, and to read where it is.
        One this call owns is theirs as it is. A variable read where it stands
        counts one more owner and stays there: a frame's bytes outlive every
        use of them. Anything else is read out of something that may be freed
        first, so a memory value is copied into a slot."""
        program = self.program
        if self.claim(value):
            return value.ir
        if not program.in_memory(value.type) or is_variable(value.ir):
            return self.take(value)
        layout = program.layout(value.type)
        slot = self.slots.take(layout)
        copied = lir.Copy(slot, value.ir, layout.size)
        kept = (
            program.retain(value.type, slot)
            if program.counted(value.type)
            else lir.Nothing()
        )
        return run_then((copied, kept), slot)

    def subject(self, name: str, loc: Loc, value: Typed) -> tuple[lir.Local, Typed]:
        """The local a matched value is bound to, and the value read from it.
        A value that may be inside a block is read through the local without
        looking like a variable, so that a name bound to all of it copies it."""
        local = lir.Local(binding_site(name, loc), self.program.ir_type(value.type))
        fixed = value.owned is not None or is_variable(value.ir)
        if fixed or not self.program.in_memory(value.type):
            return local, Typed(local, value.type, value.owned)
        return local, Typed(lir.Builtin("{0}", (local,), local.type), value.type)

    def released(self, mark: int) -> tuple[lir.Expr, ...]:
        """The release of everything this call has come to own since a mark
        and handed to nobody."""
        pending = self.slots.pending
        rest = tuple(pending[mark:])
        del pending[mark:]
        releases = (self.program.release(owned) for owned in rest)
        return tuple(r for r in releases if not isinstance(r, lir.Nothing))

    def then(
        self, ir: lir.Expr, type_: t.Type, effects: tuple[lir.Expr, ...]
    ) -> lir.Expr:
        """A value, then some effects: the value is worked out first."""
        if not effects:
            return ir
        if self.program.zero_size(type_):
            return run_then((ir, *effects), lir.Nothing())
        held = self.slots.local(self.program.ir_type(type_))
        return lir.Let(held.name, ir, run_then(effects, held))

    def settle(self, value: Typed, mark: int) -> Typed:
        """Release what was owned since a mark and handed to nobody, after a
        value is worked out. A value this call does not own may be read out
        of one of those, unless it is a number: then they are left for
        whoever takes the value, or for an expression around this one."""
        pending, program = self.slots.pending, self.program
        if all(o is value.owned for o in pending[mark:]):
            return value
        reads = program.counted(value.type) or program.in_memory(value.type)
        if value.owned is None and reads:
            return value
        mine = self.claim(value)
        releases = self.released(mark)
        if mine and value.owned is not None:
            pending.append(value.owned)
        return replace(value, ir=self.then(value.ir, value.type, releases))

    def dead(self, names: tuple[str, ...]) -> tuple[lir.Expr, ...]:
        """The release of variables that are used no more."""
        values = (self.scope.values[name] for name in names)
        releases = (self.program.release(Owned(v.ir, v.type)) for v in values)
        return tuple(r for r in releases if not isinstance(r, lir.Nothing))

    def returned(self, node: ast.Expr, expected: t.Type | None) -> Typed:
        """A body's value for its caller to own. The parameters the body never
        uses are released first, and what the body left owned after."""
        entry = self.dead(self.program.uses.dead.get(id(node), ()))
        mark = len(self.slots.pending)
        value = self.lower(node) if expected is None else self.checked(node, expected)
        taken = self.take(value)
        ir = self.then(taken, value.type, self.released(mark))
        return Typed(run_then(entry, ir), value.type)

    def branch(
        self, node: ast.Expr, expected: t.Type | None, entry: tuple[lir.Expr, ...] = ()
    ) -> tuple[Typed, int, tuple[lir.Expr, ...]]:
        """One of several branches: its value, where what it owns begins, and
        what it does on entry. `joined` ends them alike."""
        mark = len(self.slots.pending)
        dead = self.dead(self.program.uses.dead.get(id(node), ()))
        value = self.lower(node) if expected is None else self.checked(node, expected)
        return value, mark, (*dead, *entry)

    def joined(
        self, branches: tuple[tuple[Typed, int, tuple[lir.Expr, ...]], ...]
    ) -> tuple[tuple[lir.Expr, ...], Owned | None]:
        """End branches alike, so that their one value is owned or not
        whichever ran. When any of them owns its value, or owns something
        else still, each hands its value over for the call to own, and
        releases the rest inside itself. The last is given as the local the
        value is then bound to; `answer` binds it."""
        pending, program = self.slots.pending, self.program
        type_ = branches[0][0].type
        first = branches[0][1]
        if len(pending) == first:
            return tuple(run_then(e, v.ir) for v, _, e in branches), None
        ended: list[lir.Expr] = []
        for value, mark, entry in reversed(branches):
            held = self.hold(value)
            ended.append(run_then(entry, self.then(held, type_, self.released(mark))))
        place = self.slots.local(program.ir_type(type_))
        return tuple(reversed(ended)), program.own(self.slots, type_, place)

    def answer(self, ir: lir.Expr, type_: t.Type, owned: Owned | None) -> Typed:
        """The value of joined branches: bound where `joined` said, when the
        call owns it."""
        if owned is None:
            return Typed(ir, type_)
        assert isinstance(owned.place, lir.Local)
        return Typed(lir.Let(owned.place.name, ir, owned.place), type_, owned)

    def variable(self, pattern: ast.BindPattern, type_: t.Type) -> lir.Local:
        """The local a name is bound to: one of the function's own when its
        value is ever released, which can come after the binding's scope."""
        program = self.program
        if program.counted(type_) or program.in_memory(type_):
            return self.slots.local(program.ir_type(type_))
        return lir.Local(
            binding_site(pattern.name, pattern.loc), program.ir_type(type_)
        )

    #
    # Bindings and conditionals
    #

    def let(self, node: ast.LetExpr, expected: t.Type | None) -> Typed:
        """Bind by a pattern, which must match every value of the init's type.
        Each name the body uses owns its value; whatever else the init leaves
        owned is released before the body."""
        mark = len(self.slots.pending)
        if node.type is None:
            value = self.lower(node.init)
        else:
            value = self.checked(node.init, self.type_of(node.type))
        pattern = node.pattern
        unused = self.program.uses.unused.get(id(node.body), frozenset())
        if isinstance(pattern, ast.BindPattern):
            local = self.variable(pattern, value.type)
            bound = value.ir if pattern.name in unused else self.hold(value)
            inner, held = self.bind(pattern.name, Typed(local, value.type)), ()
        else:
            (local, subject), bound = self.subject("let", pattern.loc, value), value.ir
            _, bindings = self.test(pattern, subject)
            if not self.program.exhaustive(((pattern,),), (value.type,)):
                raise TypeCheckError(
                    pattern.loc,
                    "refutable-pattern",
                    f"this pattern does not match every {t.describe(value.type)}",
                )
            inner, held = self.bind_all(bindings, unused)
        left = self.released(mark)
        body = inner.lower(node.body, expected)
        ir = self.with_bindings(held, run_then(left, body.ir))
        return Typed(lir.Let(local.name, bound, ir), body.type, body.owned)

    def if_expr(self, node: ast.IfExpr, expected: t.Type | None) -> Typed:
        condition = self.check(node.condition, BOOL)
        then = self.branch(node.consequence, expected)
        otherwise = self.branch(node.alternative, expected)
        if then[0].type != otherwise[0].type:
            raise TypeCheckError(
                node.loc,
                "type-mismatch",
                f"branches have types {t.describe(then[0].type)} and"
                f" {t.describe(otherwise[0].type)}",
            )
        (first, second), owned = self.joined((then, otherwise))
        return self.answer(lir.If(condition, first, second), then[0].type, owned)

    #
    # Operators
    #

    def box(self, node: ast.UnaryExpr, expected: t.Type | None) -> Typed:
        """`&e`: a new box that holds the value of `e`. The block is a count
        of 1, then the value; an array's length comes between the two."""
        inner = expected.element if isinstance(expected, t.BoxType) else None
        value = self.lower(node.operand, inner)
        program = self.program
        erased = t.erase(value.type)
        header = program.before(value.type)
        size = 0 if program.zero_size(erased) else program.layout(erased).size
        box = self.slots.local(program.pointer)
        length = (
            (program.write(box, 1, erased.count),)
            if isinstance(erased, t.ArrayType)
            else ()
        )
        fill = (
            program.write(box, 0, 1),
            *length,
            program.store(value.type, box, header, self.take(value)),
        )
        made = lir.Call(
            "@alloc", (lir.Const(program.pointer, header + size),), program.pointer
        )
        type_ = t.BoxType(value.type)
        owned = program.own(self.slots, type_, box)
        return Typed(lir.Let(box.name, made, run_then(fill, box)), type_, owned)

    def deref(self, boxed: Typed) -> Typed:
        """What a box holds: read from past the box's header."""
        assert isinstance(boxed.type, t.BoxType)
        element = boxed.type.element
        held = self.program.load(element, boxed.ir, self.program.before(element))
        return Typed(held, element)

    def through(self, value: Typed) -> Typed:
        """A value, or what it holds if it is a box, however many boxes deep."""
        while isinstance(value.type, t.BoxType):
            value = self.deref(value)
        return value

    def unary(self, node: ast.UnaryExpr) -> Typed:
        operand = self.lower(node.operand)
        template = (
            builtins.unary(
                node.operator, operand.type.name, self.program.pointer.valtype
            )
            if isinstance(operand.type, t.PrimitiveType)
            else None
        )
        if template is None:
            raise undefined(node.operator, operand.type, node.loc)
        return Typed(
            lir.Builtin(template, (operand.ir,), self.program.ir_type(operand.type)),
            operand.type,
        )

    def binary(self, node: ast.BinaryExpr) -> Typed:
        """Both operands share one type; the table says what it supports."""
        if node.operator in ("and", "or"):
            left, right = self.check(node.left, BOOL), self.check(node.right, BOOL)
            # What only the right side uses is released when it does not run.
            skipped = self.dead(self.program.uses.skipped.get(id(node), ()))
            answer = lir.Const(I32, int(node.operator == "or"))
            short = run_then(skipped, answer)
            if node.operator == "and":
                return Typed(lir.If(left, right, short), BOOL)
            return Typed(lir.If(left, short, right), BOOL)
        if is_literal(node.left) and not is_literal(node.right):
            # `0 == n`: a literal has no effects, so its type can come second.
            right_ = self.lower(node.right)
            left = Typed(self.check(node.left, right_.type), right_.type)
            right = right_.ir
        else:
            left = self.lower(node.left)
            if (
                instruction(node.operator, left.type, self.program.pointer.valtype)
                is None
            ):
                match node.operator:
                    case "==":
                        return self.operator_method(node, left, "eq", BOOL)
                    case "!=":
                        return self.operator_method(node, left, "ne", BOOL)
                    case _:
                        raise undefined(node.operator, left.type, node.loc)
            right = self.check(node.right, left.type)
        found = instruction(node.operator, left.type, self.program.pointer.valtype)
        if found is None:
            raise undefined(node.operator, left.type, node.loc)
        template, result = found
        type_ = t.PrimitiveType(result)
        value = lir.Builtin(template, (left.ir, right), self.program.ir_type(type_))
        overflowed = builtins.overflow(node.operator, result)
        if overflowed is not None:
            held = lir.Local(binding_site("result", node.loc), value.type)
            test = lir.Builtin(overflowed, (held,), I32)
            checked = lir.If(test, lir.Unreachable(value.type), held)
            return Typed(lir.Let(held.name, value, checked), type_)
        return Typed(value, type_)

    def operator_method(
        self,
        node: ast.BinaryExpr,
        left: Typed,
        name: str,
        expected: t.Type | None,
    ) -> Typed:
        """`a op b` without an instruction is a method call: `a == b` is
        `a.eq(b)` and `a != b` is `a.ne(b)`, from PartialEq."""
        if self.program.lookup(left.type, name, node.loc, self.module) is None:
            raise undefined(node.operator, left.type, node.loc)
        call = ast.MethodCallExpr(
            loc=node.loc, receiver=node.left, method=name, arguments=(node.right,)
        )
        return self.call(left.type, left, call, expected)

    def conversion(self, node: ast.ConversionExpr) -> Typed:
        value = self.lower(node.value)
        target = t.PrimitiveType(node.type.name)
        if (
            target == TEXT
            and value.type == builtins.BYTES
            and modules.in_library(self.module.name)
        ):
            # A text and the span of its bytes are laid out alike. Nothing
            # checks that the bytes are UTF-8, so only the library may write
            # this; a program calls `Text.try_from_utf8`, which checks.
            return Typed(value.ir, TEXT)
        template = (
            builtins.conversion(
                value.type.name, target.name, self.program.pointer.valtype
            )
            if isinstance(value.type, t.PrimitiveType)
            else None
        )
        if template is None:
            raise TypeCheckError(
                node.loc,
                "invalid-conversion",
                f"cannot convert {t.describe(value.type)} to {t.describe(target)}",
            )
        return Typed(
            lir.Builtin(template, (value.ir,), self.program.ir_type(target)), target
        )

    def fmt(self, node: ast.FmtExpr) -> Typed:
        """`fmt("a{}b", x)`: the format with each value's text in place of its
        `{}`, built in one new array however many values there are."""
        holes = len(node.pieces) - 1
        if len(node.arguments) != holes:
            raise TypeCheckError(
                node.loc,
                "argument-count",
                f"this format holds {holes} values, but {len(node.arguments)} follow",
            )
        literals = tuple(piece.encode("utf-8") for piece in node.pieces)
        values = tuple(self.display(argument) for argument in node.arguments)
        site = binding_site("fmt", node.loc)
        return Typed(self.program.join(self.slots, literals, values, site), TEXT)

    def display(self, node: ast.Expr) -> lir.Expr:
        """A value as text: what its type's `Display.display` answers."""
        value = self.lower(node)
        trait = self.program.prelude_trait("Display")
        method = self.program.lookup(
            value.type, "display", node.loc, self.module, trait
        )
        if not isinstance(method, Method):
            raise TypeCheckError(
                node.loc,
                "unsatisfied-bound",
                f"{t.describe(value.type)} does not implement Display, which a"
                " value in a format requires",
            )
        specialization = Specialization.at(method, ())
        self.program.request(specialization)
        site = binding_site("display", node.loc)
        given = (Typed(self.hold(value), value.type),)
        return self.invoke(specialization.name, False, given, TEXT, site).ir

    def invoke(
        self,
        callee: str | lir.Expr,
        extern: bool,
        arguments: tuple[Typed, ...],
        result: t.Type,
        site: str,
        env: lir.Expr | None = None,
        mark: int | None = None,
    ) -> Typed:
        """Call a function by name, or a closure's code by its table index,
        which takes the closure's environment first.

        A scalar is passed as it is, and a memory value by its address: the
        callee reads it where it is. A memory result is written into a slot
        of this frame, whose address is the call's value.

        The callee owns what it is passed: the arguments, and a closure's
        environment, are handed to it as `hold` gives them, which is also
        what makes an address good for as long as the callee runs. An extern
        only borrows. This call owns the result. With `mark`, what was owned
        since then and handed to nobody is released before the call, so that
        a call in tail position stays one.
        """
        program = self.program
        left = () if mark is None or extern else self.released(mark)
        into, owned = None, None
        if program.in_memory(result):
            into = self.slots.take(program.layout(result))
            owned = program.own(self.slots, result, into)
        type_ = program.ir_type(result)
        homes: list[lir.Home] = []
        room = 0
        for index, argument in enumerate(arguments):
            if program.in_memory(argument.type) and not extern:
                layout = program.layout(argument.type)
                offset = round_up(room, layout.align)
                room = offset + layout.size
                kept = self.in_place(argument, offset)
                at = index + (env is not None)
                homes.append(lir.Home(at, offset, layout.size, kept))

        def call(passed: tuple[lir.Expr, ...]) -> lir.Expr:
            nonlocal owned
            made: lir.Expr
            if isinstance(callee, str):
                made = lir.Call(callee, passed, type_, into, tuple(homes))
            else:
                made = lir.CallIndirect(callee, passed, type_, into, tuple(homes))
            if into is not None or not program.counted(result):
                return made
            # A box that is answered: the call owns it.
            answer = self.slots.local(type_)
            owned = program.own(self.slots, result, answer)
            return lir.Let(answer.name, made, answer)

        if env is None and not left:
            return Typed(call(tuple(a.ir for a in arguments)), result, owned)
        # The arguments first, in order; then the releases; then the call.
        bound: list[tuple[lir.Local, lir.Expr]] = []
        if env is not None:
            bound.append((lir.Local(f"{site}.env", program.pointer), env))
        for index, argument in enumerate(arguments):
            local = lir.Local(f"{site}.{index}", program.ir_type(argument.type))
            bound.append((local, argument.ir))
        body = run_then(left, call(tuple(local for local, _ in bound)))
        for local, value in reversed(bound):
            body = lir.Let(local.name, value, body)
        return Typed(body, result, owned)

    def in_place(self, argument: Typed, offset: int) -> bool:
        """Whether an argument is one of this function's own memory
        parameters, for the same room in the callee's frame as it has in this
        one: a tail call leaves it where it is."""
        at = argument.ir
        if not isinstance(at, lir.Local):
            return False
        return self.slots.given.get(at.name) == (offset, t.erase(argument.type))

    #
    # Aggregates
    #

    def array(self, node: ast.ArrayExpr, expected: t.Type | None) -> Typed:
        """An array of the elements; `.span()` makes a span of it."""
        count = len(node.elements)
        if isinstance(expected, t.ArrayType):
            element = expected.element
            values = tuple(self.checked(e, element) for e in node.elements)
            elements = tuple(map(self.take, values))
        elif node.elements:
            first = self.lower(node.elements[0])
            element = first.type
            rest = tuple(self.checked(e, first.type) for e in node.elements[1:])
            elements = tuple(map(self.take, (first, *rest)))
        else:
            raise TypeCheckError(
                node.loc, "missing-annotation", "annotate the type of an empty array"
            )
        type_ = t.ArrayType(element, t.LengthType(count))
        if self.program.zero_size(type_):
            return Typed(run_then(elements, lir.Nothing()), type_)
        stride = self.program.layout(element).stride
        slot = self.slots.take(self.program.layout(type_))
        stores = tuple(
            self.program.store(element, slot, i * stride, e)
            for i, e in enumerate(elements)
        )
        owned = self.program.own(self.slots, type_, slot)
        return Typed(run_then(stores, slot), type_, owned)

    def record(self, node: ast.RecordExpr, expected: t.Type | None) -> Typed:
        unique(tuple((f.name, f.loc) for f in node.fields), "field")
        wanted = (
            {f.name: f.type for f in expected.fields}
            if isinstance(expected, t.RecordType)
            else {}
        )
        if set(wanted) != {f.name for f in node.fields}:
            wanted = {}
        values = tuple(
            self.checked(f.value, wanted[f.name]) if wanted else self.lower(f.value)
            for f in node.fields
        )
        type_ = t.RecordType(
            tuple(
                sorted(
                    (
                        t.Field(f.name, v.type)
                        for f, v in zip(node.fields, values, strict=True)
                    ),
                    key=lambda f: f.name,
                )
            )
        )
        return self.build(type_, node.fields, tuple(map(self.take, values)))

    def construct(self, node: ast.ConstructionExpr, expected: t.Type | None) -> Typed:
        """Build a struct; type arguments are written, expected, or read off fields."""
        declaration = self.scope.lookup_type(node.type.name, node.type.loc)
        if not isinstance(declaration, t.StructDecl):
            raise TypeCheckError(
                node.loc, "not-a-struct", "only a struct can be constructed"
            )
        formals = tuple(f.name for f in declaration.node.formals)
        unique(tuple((f.name, f.loc) for f in node.fields), "field")
        declared = tuple(f.declaration for f in declaration.node.field_list)
        if {f.name for f in node.fields} != {p.name for p in declared}:
            raise TypeCheckError(
                node.loc,
                "field-mismatch",
                "construction must give exactly the declared fields",
            )
        synthesized: Mapping[str, Typed] = {}
        if node.type.arguments or not declaration.node.formals:
            type_ = self.type_of(node.type)
        elif isinstance(expected, t.StructType) and expected.declaration is declaration:
            type_ = expected
        else:
            synthesized = {f.name: self.lower(f.value) for f in node.fields}
            patterns = {p.name: p.type for p in declared}
            arguments = deduce(
                formals,
                tuple((patterns[n], v.type) for n, v in synthesized.items()),
                node.loc,
            )
            type_ = t.StructType(declaration, arguments)
            self.program.check_type_bounds(type_, node.loc)
        types = {f.name: f.type for f in self.program.fields(type_)}
        for f in node.fields:
            if synthesized:
                self.coerce(synthesized[f.name], types[f.name], f.loc)
        values = tuple(
            synthesized[f.name] if synthesized else self.checked(f.value, types[f.name])
            for f in node.fields
        )
        return self.build(type_, node.fields, tuple(map(self.take, values)))

    def case(self, node: ast.CaseExpr, expected: t.Type | None) -> Typed:
        """Build an enum's case; type arguments are written, expected, or read off."""
        declaration = self.scope.lookup_type(node.type.name, node.type.loc)
        unique(tuple((f.name, f.loc) for f in node.fields), "field")
        if isinstance(declaration, t.EnumDecl) and not node.type.arguments:
            formals = tuple(f.name for f in declaration.node.formals)
            if not formals:
                type_: t.Type = t.EnumType(declaration)
            elif (
                isinstance(expected, t.EnumType) and expected.declaration is declaration
            ):
                type_ = expected
            else:
                found = next(
                    (c for c in declaration.node.cases if c.name == node.case), None
                )
                if found is None:
                    raise TypeCheckError(
                        node.loc,
                        "missing-case",
                        f"{node.type.name} has no case {node.case}",
                    )
                declared = {
                    f.declaration.name: f.declaration.type for f in found.fields
                }
                self.check_fields(node, tuple(declared))
                values, arguments = self.deduce_arguments(
                    formals,
                    tuple(declared[f.name] for f in node.fields),
                    declaration.module.visible,
                    tuple(f.value for f in node.fields),
                    (),
                    node.loc,
                )
                type_ = t.EnumType(declaration, arguments)
                return self.build_case(type_, node, values)
        else:
            type_ = self.type_of(node.type)
        return self.build_case(type_, node, None)

    def check_fields(self, node: ast.CaseExpr, declared: tuple[str, ...]) -> None:
        if {f.name for f in node.fields} != set(declared):
            raise TypeCheckError(
                node.loc,
                "field-mismatch",
                f"{node.case} is built from exactly its fields:"
                f" {', '.join(declared) or 'none'}",
            )

    def build_case(
        self,
        type_: t.Type,
        node: ast.CaseExpr,
        synthesized: tuple[Typed, ...] | None,
    ) -> Typed:
        if not isinstance(type_, t.EnumType):
            raise TypeCheckError(
                node.loc, "not-an-enum", f"{t.describe(type_)} is not an enum"
            )
        self.program.check_type_bounds(type_, node.loc)
        tag, fields = self.find_case(type_, node.case, node.loc)
        self.check_fields(node, tuple(f.name for f in fields))
        types = {f.name: f.type for f in fields}
        if synthesized is None:
            given = tuple(self.checked(f.value, types[f.name]) for f in node.fields)
        else:
            given = synthesized
            for f, v in zip(node.fields, synthesized, strict=True):
                self.coerce(v, types[f.name], f.loc)
        values = tuple(map(self.take, given))
        # The tag, then each field where the case keeps it, in source order.
        offsets, _ = self.program.arrange(tuple(f.type for f in fields))
        payload = self.program.payload(type_)
        places = {f.name: payload + offsets[i] for i, f in enumerate(fields)}
        slot = self.slots.take(self.program.layout(type_))
        stores = (
            lir.Store(slot, 0, lir.Const(I32, tag), 32),
            *(
                self.program.store(types[f.name], slot, places[f.name], v)
                for f, v in zip(node.fields, values, strict=True)
            ),
        )
        owned = self.program.own(self.slots, type_, slot)
        return Typed(run_then(stores, slot), type_, owned)

    def deduce_arguments(
        self,
        formals: tuple[str, ...],
        patterns: tuple[ast.Type, ...],
        written: Mapping[str, t.Type | Declaration],
        arguments: tuple[ast.Expr, ...],
        seed: tuple[tuple[ast.Type, t.Type], ...],
        loc: Loc,
    ) -> tuple[tuple[Typed, ...], tuple[t.Type, ...]]:
        """Lower arguments left to right, reading type parameters off each.

        Each argument is lowered with its parameter's type as a hint once the
        parameters it mentions are known, so `Cons { head = x, tail = Nil }`
        learns `T` from `x` before it needs it for `Nil`. `written` is what names mean where
        the parameter types are written, which is not where the call is.
        """
        names = frozenset(formals)
        bound: Mapping[str, t.Type] = reduce(
            lambda acc, pair: bind_formals(pair[0], pair[1], names, acc), seed, {}
        )
        values: list[Typed] = []
        for pattern, argument in zip(patterns, arguments, strict=True):
            known = mentioned_names(pattern) & names <= bound.keys()
            hint = resolve(pattern, Scope({**written, **bound})) if known else None
            value = self.lower(argument, hint)
            bound = bind_formals(pattern, value.type, names, bound)
            values.append(value)
        missing = tuple(f for f in formals if f not in bound)
        if missing:
            raise TypeCheckError(
                loc,
                "cannot-infer",
                f"cannot infer {', '.join(missing)}; write the type arguments",
            )
        return tuple(values), tuple(bound[f] for f in formals)

    #
    # Closures
    #

    def closure(self, node: ast.LambdaExpr, expected: t.Type | None) -> Typed:
        """Lift the lambda into a function, and pair it with what it captures.

        The closure is a struct: a reference to that function, then a copy of
        each captured value. The function receives the closure first and
        reads its captures out of it.
        """
        unique(tuple((p.name, p.loc) for p in node.params), "parameter")
        hint = expected if isinstance(expected, t.FnType) else None
        if hint is not None and len(hint.params) != len(node.params):
            hint = None
        params = tuple(
            self.parameter_type(p, i, hint) for i, p in enumerate(node.params)
        )
        name = f"{self.function}.closure@{binding_site('', node.loc)[1:]}"
        program = self.program
        mentioned = free_names(node.body) - {p.name for p in node.params}
        captured = tuple(n for n in sorted(mentioned) if n in self.scope.values)
        # A variable used last here is the closure's to own from now on; a
        # field of `self` read by its name is read out of `self`, which then
        # is used last here and is released once its field is captured.
        moved = self.program.uses.moved.get(id(node), frozenset())
        captures = tuple(
            replace(v, owned=program_own(self, v)) if n in moved else v
            for n, v in ((n, self.scope.values[n]) for n in captured)
        )
        for name in sorted(moved - frozenset(captured)):
            program_own(self, self.scope.values[name])
        types = tuple(c.type for c in captures)
        # The environment is a block: a count, a word for its glue, then a
        # copy of each captured value.
        offsets, kept = program.arrange(types)
        header = 2 * program.word
        env = lir.Local(ENV, program.pointer)
        scope = Scope(self.scope.types)
        for i, n in enumerate(captured):
            read = program.load(types[i], env, header + offsets[i])
            scope = scope.define_value(n, Typed(read, types[i]))
        slots = Slots(program.pointer)
        taken, values = program.take_parameters(
            tuple((p.name, ty) for p, ty in zip(node.params, params, strict=True)),
            slots,
            False,
        )
        for parameter, value in values:
            scope = scope.define_value(parameter, value)
        inner = Body(program, scope, name, self.module, slots)
        lowered = inner.returned(node.body, hint.result if hint else None)
        result, body = lowered.type, lowered.ir
        returned = program.ir_type(result)
        taken = (env, *taken)
        if program.in_memory(result):
            taken, returned = (*taken, lir.Local(OUT, program.pointer)), lir.Empty()
        # The code owns the environment it is called with, as any parameter.
        slots.cleanup.append(lir.Call(RELEASE_ENV, (env,), lir.Empty()))
        body = program.finish(body, result, slots)
        program.functions[name] = lir.Function(
            name, taken, returned, body, frame=slots.frame
        )
        # The closure itself: its code's index in the table, then the block.
        type_ = t.FnType(params, result)
        slot = self.slots.take(program.layout(type_))
        code = lir.Store(slot, 0, program.index_in_table(name), 32)
        if not captures:
            made = (code, program.write(slot, 1, 0))
            return Typed(
                run_then(made, slot), type_, program.own(self.slots, type_, slot)
            )
        # What frees the block when its last owner goes: it drops each
        # capture. The block is freed first, as a box is.
        glue = name + ".env"
        freed = lir.Call(
            "@free", (env, lir.Const(program.pointer, header + kept.size)), lir.Empty()
        )
        drops = tuple(
            program.drop(types[i], program.add(env, header + offsets[i]))
            for i in range(len(captures))
        )
        program.functions[glue] = lir.Function(
            glue, (env,), lir.Empty(), in_turn((freed, *drops))
        )
        box = lir.Local(binding_site("env", node.loc), program.pointer)
        size = lir.Const(program.pointer, header + kept.size)
        fill = (
            program.write(box, 0, 1),
            lir.Store(box, program.word, program.index_in_table(glue), 32),
            *(
                program.store(types[i], box, header + offsets[i], self.take(c))
                for i, c in enumerate(captures)
            ),
        )
        filled = run_then((*fill, code, program.write(slot, 1, box)), slot)
        allocated = lir.Call("@alloc", (size,), program.pointer)
        owned = program.own(self.slots, type_, slot)
        return Typed(lir.Let(box.name, allocated, filled), type_, owned)

    def parameter_type(
        self, param: ast.LambdaParam, index: int, hint: t.FnType | None
    ) -> t.Type:
        if param.type is not None:
            return self.type_of(param.type)
        if hint is None:
            raise TypeCheckError(
                param.loc,
                "missing-annotation",
                f"annotate {param.name}: nothing here says its type",
            )
        return hint.params[index]

    def call_closure(self, node: ast.CallExpr) -> Typed:
        """Call the code a closure holds, handing it the closure itself."""
        callee = self.lower(node.callee)
        if not isinstance(callee.type, t.FnType):
            raise TypeCheckError(
                node.loc, "not-a-closure", f"{t.describe(callee.type)} is not a closure"
            )
        params, result = callee.type.params, callee.type.result
        if len(node.arguments) != len(params):
            raise TypeCheckError(
                node.loc,
                "argument-count",
                f"this closure takes {len(params)} arguments",
            )
        mark = self.slots.mark
        arguments = tuple(
            self.checked(a, ty) for a, ty in zip(node.arguments, params, strict=True)
        )
        site = binding_site("closure", node.loc)
        held = lir.Local(site, self.program.pointer)
        # The code takes the environment first, and owns it as it owns any
        # argument: taking the closure hands it over, or counts it.
        closure = self.take(callee)
        given = tuple(Typed(self.hold(a), a.type) for a in arguments)
        env = self.program.read(held, 1)
        code = lir.Load(I32, held, 0, 32)
        call = self.invoke(code, False, given, result, site, env, mark)
        return replace(call, ir=lir.Let(held.name, closure, call.ir))

    def find_case(
        self, type_: t.EnumType, name: str, loc: Loc
    ) -> tuple[int, tuple[t.Field, ...]]:
        """A case's tag, its position in the enum, and its fields."""
        for tag, (case, payload) in enumerate(self.program.cases(type_)):
            if case == name:
                return tag, payload
        raise TypeCheckError(
            loc, "missing-case", f"{t.describe(type_)} has no case {name}"
        )

    #
    # Matching
    #

    def match(self, node: ast.MatchExpr, expected: t.Type | None) -> Typed:
        """Test each arm's pattern in turn; checking proved one of them matches.

        Each name an arm uses owns its part of the value, and what the value
        left owned, itself perhaps, is released as the arm is entered."""
        mark = len(self.slots.pending)
        value = self.lower(node.value)
        local, subject = self.subject("match", node.loc, value)
        left = tuple(self.slots.pending[mark:])
        del self.slots.pending[mark:]
        arms = tuple(self.test(arm.pattern, subject) for arm in node.arms)
        rows = tuple((arm.pattern,) for arm in node.arms)
        for index, arm in enumerate(node.arms):
            if not self.program.useful(rows[:index], rows[index], (value.type,)):
                raise TypeCheckError(
                    arm.pattern.loc,
                    "unreachable-arm",
                    "this arm never matches: the arms before it take every"
                    " value it would",
                )
        if not self.program.exhaustive(rows, (value.type,)):
            raise TypeCheckError(
                node.loc,
                "non-exhaustive-match",
                f"this match does not cover every {t.describe(value.type)}",
            )
        result = expected
        uses = self.program.uses
        branches: list[tuple[Typed, int, tuple[lir.Expr, ...]]] = []
        binds: list[tuple[tuple[lir.Local, lir.Expr], ...]] = []
        for arm, (_, bindings) in zip(node.arms, arms, strict=True):
            # What the other arms use and this one does not is named as it
            # was before the pattern's names.
            dead = self.dead(uses.dead.get(id(arm.body), ()))
            self.slots.pending.extend(left)
            start = len(self.slots.pending) - len(left)
            body, held = self.bind_all(
                bindings, uses.unused.get(id(arm.body), frozenset())
            )
            entry = (*dead, *self.released(start))
            mark = len(self.slots.pending)
            lowered = (
                body.lower(arm.body)
                if result is None
                else body.checked(arm.body, result)
            )
            result = lowered.type
            branches.append((lowered, mark, entry))
            binds.append(held)
        assert result is not None
        ended, owned = self.joined(tuple(branches))
        bodies = tuple(
            self.with_bindings(held, ir) for held, ir in zip(binds, ended, strict=True)
        )
        chain: lir.Expr = lir.Unreachable(self.program.ir_type(result))
        for (condition, _), body in reversed(tuple(zip(arms, bodies, strict=True))):
            chain = body if condition is None else lir.If(condition, body, chain)
        return self.answer(lir.Let(local.name, value.ir, chain), result, owned)

    def test(
        self, pattern: ast.Pattern, subject: Typed
    ) -> tuple[lir.Expr | None, tuple[tuple[ast.BindPattern, Typed], ...]]:
        """The condition under which a pattern matches, if any, and what it binds.

        A pattern that tests something meets what a box holds, not the box.
        """
        if not irrefutable(pattern):
            subject = self.through(subject)
        match pattern:
            case ast.WildcardPattern():
                return None, ()
            case ast.BindPattern():
                return None, ((pattern, subject),)
            case ast.LiteralPattern(value=ast.ParenExpr()):
                self.coerce(Typed(lir.Nothing(), UNIT), subject.type, pattern.loc)
                return None, ()
            case ast.LiteralPattern(value=value):
                literal = self.lower(value, subject.type)
                self.coerce(literal, subject.type, pattern.loc)
                if subject.type == TEXT:
                    # No instruction compares texts: the prelude's `eq` does.
                    eq = self.program.lookup(TEXT, "eq", pattern.loc, self.module)
                    assert isinstance(eq, Method)
                    specialization = Specialization.at(eq, ())
                    self.program.request(specialization)
                    site = binding_site("eq", pattern.loc)
                    operands = tuple(
                        Typed(self.hold(replace(v, owned=None)), TEXT)
                        for v in (subject, literal)
                    )
                    equal = self.invoke(
                        specialization.name, False, operands, BOOL, site
                    )
                    return equal.ir, ()
                # A literal is a number, a Bool or a text: each but text has `==`.
                assert isinstance(subject.type, t.PrimitiveType)
                found = builtins.binary(
                    "==", subject.type.name, self.program.pointer.valtype
                )
                assert found is not None
                return lir.Builtin(found[0], (subject.ir, literal.ir), I32), ()
            case ast.CasePattern():
                return self.test_case(pattern, subject)
            case ast.StructPattern():
                return self.test_struct(pattern, subject)
            case _:
                raise NotImplementedError()

    def test_case(
        self, pattern: ast.CasePattern, subject: Typed
    ) -> tuple[lir.Expr | None, tuple[tuple[ast.BindPattern, Typed], ...]]:
        type_ = subject.type
        named = self.scope.lookup_type(pattern.type, pattern.loc)
        if not isinstance(type_, t.EnumType) or type_.declaration is not named:
            raise TypeCheckError(
                pattern.loc,
                "pattern-mismatch",
                f"a {t.describe(subject.type)} is never a {pattern.type}",
            )
        tag, fields = self.find_case(type_, pattern.case, pattern.loc)
        unique(tuple((f.name, f.loc) for f in pattern.fields), "field")
        is_case = lir.Builtin(
            f"(i32.eq {{0}} (i32.const {tag}))",
            (lir.Load(I32, subject.ir, 0, 32),),
            I32,
        )
        names = {f.name: i for i, f in enumerate(fields)}
        types = tuple(f.type for f in fields)
        offsets, _ = self.program.arrange(types)
        payload = self.program.payload(type_)
        parts: list[
            tuple[lir.Expr | None, tuple[tuple[ast.BindPattern, Typed], ...]]
        ] = []
        for f in pattern.fields:
            if f.name not in names:
                raise TypeCheckError(
                    f.loc,
                    "missing-field",
                    f"{pattern.type}.{pattern.case} has no field {f.name!r}",
                )
            index = names[f.name]
            get = self.program.load(types[index], subject.ir, payload + offsets[index])
            inner = f.pattern or ast.BindPattern(loc=f.loc, name=f.name)
            parts.append(self.test(inner, Typed(get, types[index])))
        return conjunction((is_case, *(c for c, _ in parts))), tuple(
            b for _, bindings in parts for b in bindings
        )

    def test_struct(
        self, pattern: ast.StructPattern, subject: Typed
    ) -> tuple[lir.Expr | None, tuple[tuple[ast.BindPattern, Typed], ...]]:
        type_ = subject.type
        if pattern.type is None:
            if not isinstance(type_, t.RecordType):
                raise TypeCheckError(
                    pattern.loc,
                    "pattern-mismatch",
                    f"a {t.describe(type_)} is not a record",
                )
        elif not isinstance(
            type_, t.StructType
        ) or type_.declaration is not self.scope.lookup_type(pattern.type, pattern.loc):
            raise TypeCheckError(
                pattern.loc,
                "pattern-mismatch",
                f"a {t.describe(type_)} is never a {pattern.type}",
            )
        fields = self.program.fields(type_)
        names = {f.name: i for i, f in enumerate(fields)}
        parts: list[
            tuple[lir.Expr | None, tuple[tuple[ast.BindPattern, Typed], ...]]
        ] = []
        for f in pattern.fields:
            if f.name not in names:
                raise TypeCheckError(
                    f.loc,
                    "missing-field",
                    f"{t.describe(type_)} has no field {f.name!r}",
                )
            ty = fields[names[f.name]].type
            get = self.program.get_field(type_, names[f.name], subject.ir)
            inner = f.pattern or ast.BindPattern(loc=f.loc, name=f.name)
            parts.append(self.test(inner, Typed(get, ty)))
        return conjunction(tuple(c for c, _ in parts)), tuple(
            b for _, bindings in parts for b in bindings
        )

    def bind_all(
        self,
        bindings: tuple[tuple[ast.BindPattern, Typed], ...],
        unused: frozenset[str],
    ) -> tuple[Body, tuple[tuple[lir.Local, lir.Expr], ...]]:
        """Bind each name of a pattern to its part of the subject: the body
        with the names, and what each is bound to. A name the body uses owns
        its part, so the subject can be released before the body."""
        unique(tuple((b.name, b.loc) for b, _ in bindings), "binding")
        body = self
        held: list[tuple[lir.Local, lir.Expr]] = []
        for b, value in bindings:
            local = self.variable(b, value.type)
            held.append((local, value.ir if b.name in unused else self.hold(value)))
            body = body.bind(b.name, Typed(local, value.type))
        return body, tuple(held)

    def with_bindings(
        self, held: tuple[tuple[lir.Local, lir.Expr], ...], body: lir.Expr
    ) -> lir.Expr:
        for local, value in reversed(held):
            body = lir.Let(local.name, value, body)
        return body

    def build(
        self,
        type_: t.Type,
        fields: tuple[ast.RecordField, ...],
        values: tuple[lir.Expr, ...],
    ) -> Typed:
        """Write the fields into a new slot, each where the layout keeps it, in
        the order the source gives them. The values are the new value's to
        own, as `take` gives them.

        A struct of size zero is not built: its fields are evaluated, in order.
        """
        if self.program.zero_size(type_):
            return Typed(run_then(values, lir.Nothing()), type_)
        declared = self.program.fields(type_)
        offsets, layout = self.program.arrange(tuple(f.type for f in declared))
        places = {f.name: (f.type, offsets[i]) for i, f in enumerate(declared)}
        slot = self.slots.take(layout)
        stores = tuple(
            self.program.store(places[f.name][0], slot, places[f.name][1], v)
            for f, v in zip(fields, values, strict=True)
        )
        owned = self.program.own(self.slots, type_, slot)
        return Typed(run_then(stores, slot), type_, owned)

    def dot(self, node: ast.DotExpr) -> Typed:
        receiver = self.through(self.lower(node.receiver))
        fields = self.program.fields(receiver.type)
        index = next((i for i, f in enumerate(fields) if f.name == node.member), None)
        if index is None:
            raise TypeCheckError(
                node.loc,
                "missing-field",
                f"{t.describe(receiver.type)} has no field {node.member!r}",
            )
        return Typed(
            self.program.get_field(receiver.type, index, receiver.ir),
            fields[index].type,
        )

    def index(self, node: ast.IndexExpr) -> Typed:
        """An array's element, or a span's, with the index checked against
        the length or the count."""
        receiver = self.through(self.lower(node.receiver))
        index = self.check(node.index, USIZE)
        if not isinstance(receiver.type, t.ArrayType | t.SpanType):
            raise TypeCheckError(
                node.loc, "not-an-array", f"{t.describe(receiver.type)} is not an array"
            )
        program = self.program
        element = receiver.type.element
        stored = program.ir_type(element)
        p = program.pointer.valtype
        site = binding_site("span", node.loc)
        at = lir.Local(site + ".index", program.pointer)
        if program.zero_size(receiver.type):
            # An array of no values, or of values of size zero, is not stored:
            # there is nothing to read, but the index is still checked.
            assert isinstance(receiver.type, t.ArrayType)
            outside = lir.Builtin(
                f"({p}.ge_u {{0}} ({p}.const {receiver.type.count}))", (at,), I32
            )
            inside = (
                lir.Nothing()
                if isinstance(stored, lir.Empty)
                else lir.Unreachable(stored)
            )
            checked = lir.If(outside, lir.Unreachable(stored), inside)
            return Typed(
                lir.Seq(receiver.ir, lir.Let(at.name, index, checked)), element
            )
        held = lir.Local(site, program.pointer)
        stride = 0 if program.zero_size(element) else program.layout(element).stride
        if isinstance(receiver.type, t.ArrayType):
            outside = lir.Builtin(
                f"({p}.ge_u {{0}} ({p}.const {receiver.type.count}))", (at,), I32
            )
            where = lir.Builtin(
                f"({p}.add {{0}} ({p}.mul {{1}} ({p}.const {stride})))",
                (held, at),
                program.pointer,
            )
        else:
            # A span's elements follow its box's two words, from its offset.
            outside = lir.Builtin(
                f"({p}.ge_u {{0}} {{1}})", (at, program.read(held, 2)), I32
            )
            where = lir.Builtin(
                f"({p}.add ({p}.add {{0}} ({p}.const {2 * program.word}))"
                f" ({p}.mul ({p}.add {{1}} {{2}}) ({p}.const {stride})))",
                (program.read(held, 0), program.read(held, 1), at),
                program.pointer,
            )
        checked = lir.If(outside, lir.Unreachable(stored), program.load(element, where))
        return Typed(
            lir.Let(held.name, receiver.ir, lir.Let(at.name, index, checked)), element
        )

    def call_through(
        self,
        trait: t.TraitDecl,
        node: ast.StaticMethodCallExpr,
        expected: t.Type | None,
    ) -> Typed:
        """`Trait.method(value, ...)`: the trait's method on the value, which
        `value.method(...)` cannot name when two of its traits have one."""
        written = node.receiver
        if (
            not isinstance(written, ast.IdType)
            or written.arguments
            or not node.arguments
        ):
            raise TypeCheckError(
                node.loc,
                "receiver-mismatch",
                f"write {trait.name}.{node.method}(value, ...) to call the"
                " trait's method on a value",
            )
        receiver = self.lower(node.arguments[0])
        call = ast.MethodCallExpr(
            loc=node.loc,
            receiver=node.arguments[0],
            method=node.method,
            arguments=node.arguments[1:],
            type_arguments=node.type_arguments,
        )
        return self.call(receiver.type, receiver, call, expected, trait)

    def call(
        self,
        owner: t.Type,
        receiver: Typed | None,
        node: ast.MethodCallExpr | ast.StaticMethodCallExpr,
        expected: t.Type | None,
        trait: t.TraitDecl | None = None,
    ) -> Typed:
        method = self.program.lookup(owner, node.method, node.loc, self.module, trait)
        if method is None:
            raise TypeCheckError(
                node.loc,
                "missing-method",
                f"{t.describe(owner)} has no method {node.method!r}",
            )
        type_arguments = node.type_arguments
        if isinstance(method, Family):
            if len(type_arguments) != 1:
                raise TypeCheckError(
                    node.loc,
                    "type-argument-count",
                    f"{node.method} takes one type argument, as in"
                    f" value.{node.method}::<T>()",
                )
            to = self.program.resolve(type_arguments[0], self.scope)
            method, type_arguments = method.at(to, node.loc), ()
        if isinstance(method, View):
            if (
                (receiver is None) != method.static
                or type_arguments
                or len(node.arguments) != len(method.params)
            ):
                on = "its type" if method.static else "a receiver"
                raise TypeCheckError(
                    node.loc,
                    "argument-count",
                    f"{node.method} takes {on} and {len(method.params)} arguments",
                )
            arguments = tuple(
                self.check(a, p)
                for a, p in zip(node.arguments, method.params, strict=True)
            )
            site = binding_site(node.method, node.loc)
            mark = len(self.slots.pending)
            on = receiver.ir if receiver is not None else lir.Nothing()
            made = method.apply(self.slots, on, arguments, site)
            # What the method made, if anything, is this call's to own.
            new = self.slots.pending[mark:]
            return Typed(made, method.result, new[-1] if new else None)
        if method.node.has_self != (receiver is not None):
            message = (
                "instance method requires a value receiver"
                if method.node.has_self
                else "static method requires a type receiver"
            )
            raise TypeCheckError(node.loc, "receiver-mismatch", message)
        mark = self.slots.mark
        specialization, arguments, result = self.arguments(method, node, expected)
        receivers = (receiver,) if receiver else ()
        self.program.request(specialization)
        extern = method.node.link_name is not None
        site = binding_site(node.method, node.loc)
        given = receivers + arguments
        if not extern:
            # The callee owns what it is passed.
            given = tuple(Typed(self.hold(a), a.type) for a in given)
        return self.invoke(specialization.name, extern, given, result, site, None, mark)

    def arguments(
        self,
        method: Method,
        node: ast.MethodCallExpr | ast.StaticMethodCallExpr,
        expected: t.Type | None,
    ) -> tuple[Specialization, tuple[Typed, ...], t.Type]:
        """Choose the type arguments, check the arguments, and give the result type.

        Both are checked against the method as the caller sees it, in the
        caller's own types; the specialization requested erases them.
        """
        view = self.program.view(method)
        formals = tuple(f.name for f in view.formals)
        if len(node.arguments) != len(view.params):
            raise TypeCheckError(
                node.loc,
                "argument-count",
                f"{node.method} expects {len(view.params)} arguments,"
                f" got {len(node.arguments)}",
            )
        if node.type_arguments or not formals:
            if len(node.type_arguments) != len(formals):
                raise TypeCheckError(
                    node.loc,
                    "type-argument-count",
                    f"{node.method} expects {len(formals)} type arguments",
                )
            type_arguments = tuple(map(self.type_of, node.type_arguments))
            self.program.check_bounds(
                view.formals, type_arguments, node.loc, self.program.home(method, view)
            )
            types, result = self.program.caller_signature(method, type_arguments)
            values = tuple(
                self.checked(a, ty) for a, ty in zip(node.arguments, types, strict=True)
            )
            return Specialization.at(method, type_arguments), values, result
        hint = ((view.return_type, expected),) if view.return_type and expected else ()
        written = {
            **self.program.home(method, view).visible,
            **dict(method.bindings),
            "Self": method.receiver,
        }
        synthesized, type_arguments = self.deduce_arguments(
            formals,
            tuple(p.type for p in view.params),
            written,
            node.arguments,
            hint,
            node.loc,
        )
        self.program.check_bounds(
            view.formals, type_arguments, node.loc, self.program.home(method, view)
        )
        types, result = self.program.caller_signature(method, type_arguments)
        for a, v, ty in zip(node.arguments, synthesized, types, strict=True):
            self.coerce(v, ty, a.loc)
        return Specialization.at(method, type_arguments), synthesized, result


#
# Free names
#


def free_names(node: ast.BaseNode) -> frozenset[str]:
    """The value names an expression reads that it does not bind itself."""
    match node:
        case ast.LidExpr(name=name):
            return frozenset((name,))
        case ast.LetExpr(pattern=pattern, init=init, body=body):
            return free_names(init) | (free_names(body) - bound_names(pattern))
        case ast.LambdaExpr(params=params, body=body):
            return free_names(body) - {p.name for p in params}
        case ast.MatchExpr(value=value, arms=arms):
            return free_names(value).union(
                *(free_names(a.body) - bound_names(a.pattern) for a in arms)
            )
        case _:
            return frozenset[str]().union(*map(free_names, subexpressions(node)))


def trace(
    node: ast.BaseNode,
    scope: Mapping[str, Var],
    live: frozenset[Var],
    uses: Uses,
    held: frozenset[Var] = frozenset(),
) -> frozenset[Var]:
    """The variables that are live before an expression, from those live
    after it, noting in `uses` where each is used last.

    It goes backward through the expression, against the order of
    evaluation: a mention of a variable that is not live after it is its
    last. A variable one branch uses and another does not is released on
    entry to the other.

    `held` are the variables that a later operand of some expression around
    this one uses last. What an earlier operand reads out of one of them may
    be held unread while the later operand hands the variable away, so such
    a mention takes a counted copy.
    """

    def names(variables: frozenset[Var]) -> tuple[str, ...]:
        return tuple(sorted(v.name for v in variables))

    def bound(pattern: ast.Pattern, body: ast.Expr) -> frozenset[Var]:
        """What is live before a body, outside the names bound for it."""
        own = {n: Var(n) for n in bound_names(pattern)}
        inside = trace(body, {**scope, **own}, live, uses, held)
        uses.unused[id(body)] = frozenset(n for n, v in own.items() if v not in inside)
        return inside - frozenset(own.values())

    match node:
        case ast.LidExpr(name=name) if name in scope:
            if scope[name] not in live:
                uses.last[id(node)] = scope[name].name
            elif scope[name] in held:
                uses.copied.add(id(node))
            return live | {scope[name]}
        case ast.LetExpr(pattern=pattern, init=init, body=body):
            return trace(init, scope, bound(pattern, body), uses, held)
        case ast.IfExpr(condition=condition, consequence=then, alternative=otherwise):
            first = trace(then, scope, live, uses, held)
            second = trace(otherwise, scope, live, uses, held)
            uses.dead[id(then)] = names(second - first)
            uses.dead[id(otherwise)] = names(first - second)
            return trace(condition, scope, first | second, uses, held)
        case ast.BinaryExpr(left=left, operator="and" | "or", right=right):
            inside = trace(right, scope, live, uses, held)
            uses.skipped[id(node)] = names(inside - live)
            return trace(left, scope, inside, uses, held)
        case ast.MatchExpr(value=value, arms=arms):
            befores = tuple(bound(arm.pattern, arm.body) for arm in arms)
            every = live.union(*befores)
            for arm, before in zip(arms, befores, strict=True):
                uses.dead[id(arm.body)] = names(every - before)
            return trace(value, scope, every, uses, held)
        case ast.LambdaExpr(params=params, body=body):
            captured = frozenset(scope[n] for n in free_names(node) if n in scope)
            uses.moved[id(node)] = frozenset(v.name for v in captured - live)
            own = {p.name: Var(p.name) for p in params}
            inside = trace(body, own, frozenset(), uses)
            uses.dead[id(body)] = names(frozenset(own.values()) - inside)
            return live | captured
        case _:
            # Operands, last first. Whatever a later one uses and nothing
            # after the whole does, it uses last; unless an earlier operand
            # is the variable itself. That one hands it on, and the later
            # ones only read it or count it: every operand is evaluated
            # before the expression takes any, so the reading comes first.
            operands = tuple(
                child.value if isinstance(child, ast.RecordField) else child
                for child in subexpressions(node)
            )
            after = live
            named: dict[Var, int] = {}
            for index, operand in enumerate(operands):
                if isinstance(operand, ast.LidExpr) and operand.name in scope:
                    named.setdefault(scope[operand.name], index)
            named = {v: at for v, at in named.items() if v not in after}
            for index, operand in reversed(tuple(enumerate(operands))):
                handed = frozenset(v for v, at in named.items() if at < index)
                mine = next((v for v, at in named.items() if at == index), None)
                if mine is not None and mine in live:
                    uses.last[id(operand)] = mine.name
                    continue
                later = (live - after) - handed
                live = trace(operand, scope, live | handed, uses, held | later)
            return live


def bound_names(pattern: ast.Pattern) -> frozenset[str]:
    match pattern:
        case ast.BindPattern(name=name):
            return frozenset((name,))
        case ast.StructPattern(fields=fields) | ast.CasePattern(fields=fields):
            return frozenset[str]().union(
                *(
                    bound_names(f.pattern) if f.pattern else frozenset((f.name,))
                    for f in fields
                )
            )
        case _:
            return frozenset()


def subexpressions(node: ast.BaseNode) -> tuple[ast.BaseNode, ...]:
    """The expressions directly inside a node, and record fields holding them."""
    found: list[ast.BaseNode] = []
    for f in dataclasses.fields(node):
        value = cast(object, getattr(node, f.name))
        items = cast(
            tuple[object, ...], value if isinstance(value, tuple) else (value,)
        )
        found.extend(i for i in items if isinstance(i, ast.Expr | ast.RecordField))
    return tuple(found)


def is_variable(ir: lir.Expr) -> bool:
    """Whether a value is read where a variable or a constant stands: a
    parameter, a name bound in the function, a slot of the frame, or the
    module's data. Its bytes stay as they are for as long as the call runs."""
    return isinstance(ir, lir.Local | lir.Frame | lir.Const)


def program_own(body: Body, value: Typed) -> Owned | None:
    """Note that a body's call owns a variable's value from here on."""
    return body.program.own(body.slots, value.type, value.ir)


#
# Pieces of lowered code, and literals
#


def conjunction(conditions: tuple[lir.Expr | None, ...]) -> lir.Expr | None:
    """All of the conditions, in order; None when there are none."""
    present = tuple(c for c in conditions if c is not None)
    if not present:
        return None
    return reduce(
        lambda acc, c: lir.If(acc, c, lir.Const(I32, 0)), present[1:], present[0]
    )


def in_turn(effects: tuple[lir.Expr, ...]) -> lir.Expr:
    """Evaluate each expression for its effects, in order. The last is the
    whole's last, so a call there is in tail position."""
    if not effects:
        return lir.Nothing()
    return run_then(effects[:-1], effects[-1])


def run_then(effects: tuple[lir.Expr, ...], value: lir.Expr) -> lir.Expr:
    """Evaluate each expression for its effects, in order, then answer value."""
    return reduce(lambda acc, e: lir.Seq(e, acc), reversed(effects), value)


def instruction(
    operator: vocab.BinaryOperator, type_: t.Type, pointer: lir.ValType
) -> tuple[str, vocab.PrimitiveType] | None:
    """The builtin instruction for an operator on two values of a type, if any."""
    if isinstance(type_, t.PrimitiveType):
        return builtins.binary(operator, type_.name, pointer)
    return None


def is_literal(node: ast.Expr) -> bool:
    return literal_value(node) is not None


def is_constant(node: ast.Expr) -> bool:
    """Whether an expression is a literal a const can have: a number, or an
    array or a record of such literals."""
    match node:
        case ast.ArrayExpr(elements=elements):
            return all(map(is_constant, elements))
        case ast.RecordExpr(fields=fields):
            return all(is_constant(f.value) for f in fields)
        case _:
            return is_literal(node)


def literal_value(node: ast.Expr) -> int | float | None:
    """The value of a number literal. A sign written on a literal is part of
    it, so `-128` is an Int8 and `-1` takes the type its place expects."""
    match node:
        case ast.IntExpr(value=value) | ast.FloatExpr(value=value):
            return value
        case ast.UnaryExpr(
            operator="+" | "-" as sign,
            operand=ast.IntExpr(value=value) | ast.FloatExpr(value=value),
        ):
            return -value if sign == "-" else value
        case _:
            return None


#
# Patterns
#


@dataclass(frozen=True)
class Split:
    """One way to make a value: the types of its parts, and `open`, which
    answers a pattern's own patterns for those parts, or None when the pattern
    does not match a value made this way."""

    type Open = Callable[[ast.Pattern], tuple[ast.Pattern, ...] | None]

    types: tuple[t.Type, ...]
    open: Open


def same_literal(pattern: ast.Pattern, literal: ast.Pattern) -> bool:
    """Whether a pattern matches what a literal pattern does."""
    return irrefutable(pattern) or (
        isinstance(pattern, ast.LiteralPattern)
        and isinstance(literal, ast.LiteralPattern)
        and literal_key(pattern.value) == literal_key(literal.value)
    )


def literal_key(node: ast.Expr) -> tuple[type, object]:
    match node:
        case (
            ast.IntExpr(value=value)
            | ast.FloatExpr(value=value)
            | ast.StringExpr(value=value)
            | ast.BoolExpr(value=value)
        ):
            return type(node), value
        case _:
            return type(node), None


def irrefutable(pattern: ast.Pattern) -> bool:
    return isinstance(pattern, ast.WildcardPattern | ast.BindPattern) or (
        isinstance(pattern, ast.LiteralPattern)
        and isinstance(pattern.value, ast.ParenExpr)
    )


def field_pattern(
    pattern: ast.StructPattern | ast.CasePattern, name: str
) -> ast.Pattern:
    for f in pattern.fields:
        if f.name == name:
            return f.pattern or ast.BindPattern(loc=f.loc, name=name)
    return ast.WildcardPattern(loc=pattern.loc)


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
            found = scope.lookup_type(name, node.loc)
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
    found = scope.types.get(value)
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


def deduce(
    formals: tuple[str, ...],
    pairs: tuple[tuple[ast.Type, t.Type], ...],
    loc: Loc,
) -> tuple[t.Type, ...]:
    """Read type arguments off the concrete types that meet each annotation."""
    bound = reduce(
        lambda acc, pair: bind_formals(pair[0], pair[1], frozenset(formals), acc),
        pairs,
        dict[str, t.Type](),
    )
    missing = tuple(f for f in formals if f not in bound)
    if missing:
        raise TypeCheckError(
            loc,
            "cannot-infer",
            f"cannot infer {', '.join(missing)}; write the type arguments",
        )
    return tuple(bound[f] for f in formals)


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


SPECIALIZATION_LIMIT = 512

# Nothing is stored in the first bytes of memory, so no address is 0.
NULL_BYTES = 16
# An enum's tag.
TAG_BYTES = 4
# A frame starts at a multiple of this, which every alignment divides.
FRAME_ALIGN = 16
# The parameter through which a function writes a memory result, and the one
# through which a closure's code reads what it captured. No source name has `@`.
OUT = "@out"
# What begins the name of a local that is a function's own, not a `let`'s.
OWN = "@own."
ENV = "@env"
# The emitter's function that gives up one owner of a closure's environment.
RELEASE_ENV = "@release.env"

BUILTIN_TYPE_NAMES = frozenset(
    (*builtins.VALTYPES, "USize", "Text", "Fn", "Self", "Arr", "Span")
)

# Where a pattern the checker makes up stands: it is never reported.
ANYWHERE = Loc(
    source.File(Path("<checker>"), ""),
    source.Span(source.Cursor(0, 0, 0), source.Cursor(0, 0, 0)),
)
WILDCARD = ast.WildcardPattern(loc=ANYWHERE)

I32 = lir.Scalar("i32")
BOOL = t.PrimitiveType("Bool")
INT32 = t.PrimitiveType("Int32")
USIZE = t.PrimitiveType("USize")
FLOAT32 = t.PrimitiveType("Float32")
FLOAT64 = t.PrimitiveType("Float64")
TEXT = t.PrimitiveType("Text")
UNIT = t.PrimitiveType("Unit")
UINT8 = t.PrimitiveType("UInt8")


def binding_site(name: str, loc: Loc) -> str:
    """Name a local by where it is bound, which is unique within a function."""
    return f"{name}@{loc.span.beg.line + 1}:{loc.span.beg.column + 1}"


def undefined(operator: str, type_: t.Type, loc: Loc) -> TypeCheckError:
    return TypeCheckError(
        loc,
        "undefined-operator",
        f"operator {operator} is not defined for {t.describe(type_)}",
    )


def unique(names: tuple[tuple[str, Loc], ...], what: str) -> None:
    seen: set[str] = set()
    for name, loc in names:
        if name in seen:
            raise TypeCheckError(loc, "duplicate-name", f"duplicate {what} {name!r}")
        seen.add(name)
