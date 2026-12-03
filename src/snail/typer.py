"""The type of each expression and pattern, from the types of its parts."""

from collections.abc import Callable
from dataclasses import dataclass
from functools import reduce
from pathlib import Path

from . import ast, source
from . import types as t
from .excepts import TypeCheckError
from .scopes import Builtin, Cast, Context, Scope, bind_formals, resolve
from .source import Loc

__all__ = [
    "Typer",
    "deduce",
    "field_pattern",
    "irrefutable",
    "is_constant",
    "is_literal",
    "literal_value",
]


#
# Public API
#


@dataclass(frozen=True)
class Typer:
    context: Context
    module: t.Module

    def cast(self, found: Cast, target: t.Type, loc: Loc) -> Builtin:
        """`value.cast::<To>()`: both types are Pod, and of one size."""
        context, source = self.context, found.receiver
        if not context.implements(target, found.trait):
            raise TypeCheckError(
                loc,
                "unsatisfied-bound",
                f"{t.describe(target)} does not implement Pod, which a cast requires",
            )
        if not (t.is_rigid(source) or t.is_rigid(target)):
            was, now = context.size(source), context.size(target)
            if was != now:
                raise TypeCheckError(
                    loc,
                    "size-mismatch",
                    f"a {t.describe(source)} is {was} bytes and a"
                    f" {t.describe(target)} is {now}: a cast keeps every byte",
                )
        return Builtin("cast", source, target)

    def visit_impl(self, impl: t.ImplDecl, self_type: t.Type, types: Scope) -> None:
        self.reject_overlap(impl)
        if impl.trait is None:
            return
        self.context.match(impl, self_type)
        for d in impl.node.def_list:
            self.require_trait_signature(impl, impl.trait, d, self_type, types)

    def require_trait_signature(
        self,
        impl: t.ImplDecl,
        trait: t.TraitDecl,
        d: ast.Def,
        self_type: t.Type,
        types: Scope,
    ) -> None:
        required = next(m for m in trait.node.body if m.name == d.name)
        visible = {**trait.module.visible, "Self": self_type}
        wanted = self.shape(required, visible, trait.module)
        if wanted == self.shape(d, {**types, "Self": self_type}, impl.module):
            return
        scope = self.context.rigid(visible, trait.module, required.formals)
        spelled = ", ".join(t.describe(resolve(p.type, scope)) for p in required.params)
        result = (
            t.UNIT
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
        types: Scope,
        module: t.Module,
    ) -> tuple[object, ...]:
        """A method's signature, to compare with another's: its own type
        parameters are named by position, so their names do not matter."""
        formals = {
            f.name: t.ParamType(
                f"#{index}",
                tuple(
                    sorted(
                        self.context.parameter(f, None, module).bounds,
                        key=lambda b: b.qualified,
                    )
                ),
                None,
            )
            for index, f in enumerate(node.formals)
        }
        scope = {**types, **formals}
        return (
            node.has_self,
            tuple(formals.values()),
            tuple(resolve(p.type, scope) for p in node.params),
            t.UNIT if node.return_type is None else resolve(node.return_type, scope),
        )

    def reject_overlap(self, later: t.ImplDecl) -> None:
        """Two impls that give one type the same method are an error when
        every type of one is a type of the other. Impls that share only some
        of their types are found when a call sees both."""
        impls = self.context.declarations.impls
        for earlier in impls[: impls.index(later)]:
            if earlier.trait is later.trait and self.same_types(earlier, later):
                self.report_overlap(earlier, later)

    def same_types(self, earlier: t.ImplDecl, later: t.ImplDecl) -> bool:
        names = {d.name for d in earlier.node.def_list}
        shares = any(d.name in names for d in later.node.def_list)
        if later.trait is None and not shares:
            return False
        return (
            self.context.match(earlier, self.context.header(later)) is not None
            or self.context.match(later, self.context.header(earlier)) is not None
        )

    def report_overlap(self, earlier: t.ImplDecl, later: t.ImplDecl) -> None:
        place = earlier.node.loc.as_link()
        if later.trait is not None:
            raise TypeCheckError(
                later.node.loc,
                "overlapping-impls",
                f"this impl of {later.trait.name} and the one at {place}"
                " are for the same type",
            )
        names = {d.name for d in earlier.node.def_list}
        shared = next(d for d in later.node.def_list if d.name in names)
        raise TypeCheckError(
            shared.loc,
            "duplicate-name",
            f"duplicate method {shared.name!r}: the impl at {place} defines it"
            " for the same type",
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
                    for name, payload in self.context.cases(type_)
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
                fields = self.context.fields(type_)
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


# Where a pattern the checker makes up stands: it is never reported.
ANYWHERE = Loc(
    source.File(Path("<checker>"), ""),
    source.Span(source.Cursor(0, 0, 0), source.Cursor(0, 0, 0)),
)


WILDCARD = ast.WildcardPattern(loc=ANYWHERE)


#
# Literals
#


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
# Type arguments
#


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
