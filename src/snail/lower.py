"""Lower each method `main` reaches, checking every method on the way.

One walk of a body, `Body`, visits each expression's parts and hands what
they came to to two visitors: the typer (typer.py) answers the expression's
type, and the `Lowerer` its lowered form. The walk runs twice. Every
declaration is lowered once where it is written, with each type parameter
standing for nothing, so an error is reported whether or not anything calls
the method; what that lowers is thrown away. Then each method `main` reaches
is lowered once per set of type arguments, and kept.
"""

import dataclasses
import struct
from collections.abc import Callable, Mapping
from dataclasses import dataclass, field, replace
from functools import reduce
from typing import TypeIs, cast

from . import ast, builtins, lir, modules, vocab
from . import types as t
from .excepts import TypeCheckError, UserError
from .scopes import (
    Builtin,
    Context,
    Layout,
    Method,
    Scope,
    declare,
    require_unique_names,
    resolve_result_type,
    resolve_type,
    round_up,
)
from .source import Loc
from .typer import (
    Call,
    Operation,
    Parts,
    Signature,
    Typer,
    boxed_hint,
    element_hint,
    expect_type,
    is_constant,
    is_irrefutable,
    is_literal,
    lambda_hint,
    lent_as_span,
    literal_first,
    literal_value,
    record_hints,
    written_pattern,
)

__all__ = ["lower"]


#
# Public API
#


def lower(
    sources: tuple[modules.Source, ...], entry: str, arch: vocab.Arch = "wasm32"
) -> lir.Module:
    program = Program(Context(declare(sources), pointer_type(arch)))
    program.lower_declarations()
    program.lower_entry(entry_main(program.context, sources[0], entry))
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


def entry_main(context: Context, source: modules.Source, entry: str) -> Method:
    module = context.declarations.modules[source.name]
    declaration = entry_struct(module, source, entry)
    loc = declaration.node.loc
    main = context.lookup_method(t.StructType(declaration), "main", loc, module)
    plain = isinstance(main, Method) and not (
        main.node.has_self or main.node.formals or main.node.params
    )
    if not isinstance(main, Method) or not plain:
        message = "entry main must be static, non-generic, and take no arguments"
        raise UserError(loc, "invalid-entry", message)
    return main


def entry_struct(module: t.Module, source: modules.Source, entry: str) -> t.StructDecl:
    declaration = module.visible.get(entry)
    own = isinstance(declaration, t.StructDecl) and declaration.module is module
    if not isinstance(declaration, t.StructDecl) or not own or declaration.node.formals:
        raise UserError(
            source.file.loc, "invalid-entry", "entry point must be a non-generic struct"
        )
    return declaration


#
# Declarations
#


#
# Derived impls
#


#
# Methods and their lookup
#


@dataclass(frozen=True)
class Specialization:
    """A method at its own type arguments, all with type parameters erased,
    and at one way of being passed its arguments: `lent` says, parameter by
    parameter with `self` first, which the caller keeps."""

    method: Method
    arguments: tuple[t.Type, ...]
    lent: tuple[bool, ...] = ()
    # Where a caller lends an argument, for the error if the method takes it.
    asked_at: Loc | None = field(default=None, compare=False)
    # Whether it writes its answer at an address it is given last, so that a
    # call whose answer fills a field of a new box is the caller's last.
    into: bool = False

    @staticmethod
    def at(
        method: Method,
        arguments: tuple[t.Type, ...],
        lent: tuple[bool, ...] = (),
        asked_at: Loc | None = None,
    ) -> Specialization:
        erased = Method(
            t.erase(method.receiver),
            method.node,
            method.impl,
            tuple((name, t.erase(type_)) for name, type_ in method.bindings),
        )
        kept = lent if any(lent) else ()
        return Specialization(erased, tuple(map(t.erase, arguments)), kept, asked_at)

    @property
    def name(self) -> str:
        spelled = ", ".join(t.describe(a, qualified=True) for a in self.arguments)
        modes = "".join("l" if lent else "t" for lent in self.lent)
        typed = self.method.name + (f"<{spelled}>" if self.arguments else "")
        passed = typed + (f" lent {modes}" if modes else "")
        return passed + (" into" if self.into else "")


#
# Specializations
#


@dataclass
class Program:
    """Everything lowered so far, and the specializations still to lower.

    This is the pass's one mutable object. Its caches are keyed by name, and a
    call requests a specialization that the loop in `drain` lowers later.
    """

    context: Context
    functions: dict[str, lir.Function] = field(default_factory=dict)
    started: set[str] = field(default_factory=set)
    counts: dict[str, bool] = field(default_factory=dict)
    # The module's data: each text literal's address, and the bytes so far.
    texts: dict[bytes, int] = field(default_factory=dict)
    blocks: dict[bytes, int] = field(default_factory=dict)
    statics: list[lir.Data] = field(default_factory=list)
    data_end: int = field(default_factory=lambda: NULL_BYTES)
    # The functions closures name by index, in index order.
    table: dict[str, int] = field(default_factory=dict)
    pending: list[Specialization] = field(default_factory=list)
    requested: dict[str, Specialization] = field(default_factory=dict)
    constants: dict[t.ConstDecl, Typed] = field(default_factory=dict)
    uses: Uses = field(default_factory=lambda: Uses())

    @property
    def pointer(self) -> lir.Scalar:
        return self.context.pointer

    @property
    def word(self) -> int:
        return self.context.word

    def request_specialization(self, specialization: Specialization) -> None:
        self.requested[specialization.name] = specialization
        self.pending.append(specialization)

    def lower_requested(self) -> None:
        while self.pending:
            specialization = self.pending.pop()
            if specialization.name not in self.started:
                self.lower_specialization(specialization)

    def lower_specialization(self, specialization: Specialization) -> None:
        if len(self.started) == SPECIALIZATION_LIMIT:
            raise TypeCheckError(
                specialization.method.node.loc,
                "specialization-limit",
                f"more than {SPECIALIZATION_LIMIT} specializations;"
                " does a generic method call itself at a growing type?",
            )
        self.started.add(specialization.name)
        method = specialization.method
        try:
            lowered = self.lower_method(
                method.node,
                self.context.method_scope(method, specialization.arguments),
                specialization.name,
                self.context.declaring_module(method, method.node),
                specialization.lent,
                specialization.into,
            )
        except TypeCheckError as error:
            if error.id != "not-owned" or specialization.asked_at is None:
                raise
            takes = f"{method.node.name} takes it, at {error.loc.as_link()}"
            message = f"this value has one owner and is used again later, but {takes}"
            raise TypeCheckError(
                specialization.asked_at, "not-owned", message
            ) from error
        self.functions[specialization.name] = lowered

    def lower_entry(self, main: Method) -> None:
        root = Specialization(main, ())
        self.request_specialization(root)
        self.lower_requested()
        scope = self.context.method_scope(main, ())
        result = resolve_result_type(main.node, scope)
        self.export_main(root.name, result)

    def lower_method(
        self,
        node: ast.Def,
        types: Scope,
        name: str,
        module: t.Module,
        lent_to: tuple[bool, ...] = (),
        into: bool = False,
    ) -> lir.Function:
        parameters, result = self.parameter_and_result_types(node, types)
        slots = Slots(self.pointer)
        given, values = self.function_parameters(parameters, slots, node.body is None)
        taken, returned = self.with_result_parameter(given, result)
        if into:
            taken, returned = (*taken, lir.Local(INTO, self.pointer)), lir.Empty()
        if node.body is None:
            return lir.Function(name, taken, returned, None, node.link_name)
        refs = {p.name for p in node.params if p.ref}
        lent = refs | {n for (n, _), to in zip(parameters, lent_to, strict=False) if to}
        views = {n for n, type_ in parameters if n in refs and is_span(type_)}
        values = tuple(
            (n, replace(v, lent=n in lent, view=n in views)) for n, v in values
        )
        names = self.body_values(node, values)
        fields = frozenset(names) - frozenset(n for n, _ in parameters)
        self.trace_body(node.body, tuple(n for n, _ in parameters), fields)
        typer, lowerer = Typer(self.context, module), Lowerer(self, name, slots)
        made = Body(typer, lowerer, types, names).result_for_caller(node.body, result)
        body = FunctionEnd(self, result, slots, into).end(made.ir)
        return lir.Function(name, taken, returned, body, frame=slots.frame)

    def parameter_and_result_types(
        self, node: ast.Def, types: Scope
    ) -> tuple[tuple[tuple[str, t.Type], ...], t.Type]:
        self_type = types["Self"]
        assert not isinstance(self_type, t.StructDecl | t.EnumDecl | t.TraitDecl)
        resolve = self.context.resolve_bounded_type
        receiver = (("self", self_type),) if node.has_self else ()
        written = tuple((p.name, resolve(p.type, types)) for p in node.params)
        returned = node.return_type
        result = t.UNIT if returned is None else resolve(returned, types)
        return receiver + written, result

    def with_result_parameter(
        self, taken: tuple[lir.Local, ...], result: t.Type
    ) -> tuple[tuple[lir.Local, ...], lir.Type]:
        """A function's Wasm parameters and result. A memory result is
        written where a last parameter says."""
        if self.in_memory(result):
            return (*taken, lir.Local(OUT, self.pointer)), lir.Empty()
        return taken, self.ir_type(result)

    def trace_body(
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
        variables = {n: Var(n) for n in parameters}
        fields = dict.fromkeys(aliases, variables["self"]) if aliases else {}
        scope = {**fields, **variables}
        before = LastUses(self.uses, scope).before(body, frozenset())
        unused = frozenset(variables.values()) - before
        self.uses.dead[id(body)] = tuple(sorted(v.name for v in unused))

    def function_parameters(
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
            scalar = self.scalar_type(type_)
            if self.context.is_zero_size(type_):
                value: lir.Expr = lir.Local(name, lir.Empty())
            else:
                value = lir.Local(name, scalar or self.pointer)
                taken.append(value)
                if scalar is None and not extern:
                    room = slots.take(self.context.layout(type_))
                    slots.given[name] = (room.offset, t.erase(type_))
            values.append((name, Typed(value, type_)))
        slots.parameters = slots.size
        return tuple(taken), tuple(values)

    def own_place(self, slots: Slots, type_: t.Type, place: lir.Expr) -> Owned | None:
        """Note that a call owns a value it made, or a variable at its last
        use: whoever takes the value next owns it without counting, and if
        nobody does it is released. `place` is a slot's address for a memory
        value, or the local that holds a box. A value with no block to count
        is noted when it is in memory, where owning it means that its bytes
        are its own."""
        if not self.holds_counted_block(type_) and not self.in_memory(type_):
            return None
        owned = Owned(place, type_)
        slots.pending.append(owned)
        return owned

    def release_owned(self, owned: Owned) -> lir.Expr:
        if isinstance(owned, Reusable):
            return self.free_kept_block(owned)
        if not self.holds_counted_block(owned.type):
            return lir.Nothing()
        erased = t.erase(owned.type)
        if isinstance(erased, t.VecType):
            release = self.release_vec_function(erased.element)
            return lir.Call(release, (owned.place,), lir.Empty())
        nullable = self.context.nullable_box(erased)
        box = erased if isinstance(erased, t.BoxType) else nullable and nullable[0]
        if box:
            release = self.box_release_function(box)
            return lir.Call(release, (owned.place,), lir.Empty())
        return self.release_at(owned.type, owned.place)

    def box_release_function(self, box: t.BoxType) -> str:
        if box.unique:
            return self.free_box_function(box.element)
        return self.release_box_function(box.element)

    def free_box_function(self, element: t.Type) -> str:
        """The function that lets go of a box with one owner, if there is
        one: what it holds, then the block."""
        erased = t.erase(element)
        name = f"@free Own<{t.describe(erased, qualified=True)}>"
        box = lir.Local("box", self.pointer)

        def body() -> lir.Expr:
            some = self.compare("ne", box, 0)
            return lir.If(some, self.let_go_of_box(erased, box), lir.Nothing())

        return self.define_once(name, (box,), body)

    def let_go_of_box(self, element: t.Type, box: lir.Local) -> lir.Expr:
        size = lir.Const(self.pointer, self.context.size(element))
        freed = lir.Call("@free", (box, size), lir.Empty())
        match element:
            case t.StructType() | t.RecordType():
                return self.let_go_of_fields(
                    self.context.fields(element), box, 0, freed
                )
            case t.EnumType() if self.context.nullable_box(element) is None:
                payload = self.context.payload_offset(element)
                body: lir.Expr = freed
                cases = tuple(enumerate(self.context.cases(element)))
                for tag, (_, fields) in reversed(cases):
                    inside = self.let_go_of_fields(fields, box, payload, freed)
                    body = lir.If(tag_equals(box, tag), inside, body)
                return body
            case _:
                return effects_in_turn((self.release_at(element, box), freed))

    def let_go_of_fields(
        self, fields: tuple[t.Field, ...], box: lir.Local, start: int, freed: lir.Expr
    ) -> lir.Expr:
        """Release the fields of a box with one owner, then free its block.
        The block's first word is a field's, so the block cannot be freed
        first as a counted box is. Instead the last pointer among the fields
        is read before the block is freed and released after, in tail
        position: a long list is let go of in constant stack."""
        offsets, _ = self.context.layout_in_sequence(tuple(f.type for f in fields))
        held = tuple(
            (f.type, start + offset)
            for f, offset in zip(fields, offsets, strict=True)
            if self.holds_counted_block(f.type)
        )
        pointers = tuple(h for h in held if self.pointer_release(h[0]) is not None)
        last = pointers[-1] if pointers else None
        others = tuple(
            self.release_at(type_, self.offset_address(box, at))
            for type_, at in held
            if (type_, at) != last
        )
        if last is None:
            return effects_in_turn((*others, freed))
        release = self.pointer_release(last[0])
        assert release is not None
        kept = lir.Local("last", self.pointer)
        tail = lir.Call(release, (kept,), lir.Empty())
        read = self.load_value(last[0], box, last[1])
        return lir.Let(kept.name, read, effects_in_turn((*others, freed, tail)))

    def pointer_release(self, type_: t.Type) -> str | None:
        """The function that releases a value that is one pointer: a box, or
        an enum that is a box or nothing."""
        erased = t.erase(type_)
        if isinstance(erased, t.BoxType):
            return self.box_release_function(erased)
        nullable = self.context.nullable_box(erased)
        return None if nullable is None else self.box_release_function(nullable[0])

    def free_kept_block(self, kept: Reusable) -> lir.Expr:
        """Free a block kept for reuse that no box took on this path. A
        counted box's local holds zero when the box had other owners."""
        size = lir.Const(self.pointer, kept.size)
        freed = lir.Call("@free", (kept.place, size), lir.Empty())
        if kept.taken:
            return lir.Nothing()
        if kept.certain:
            return freed
        return lir.If(self.compare("ne", kept.place, 0), freed, lir.Nothing())

    def header_of(self, box: t.BoxType) -> int:
        """A box with one owner has no count before its value."""
        return 0 if box.unique else self.box_header_bytes(box.element)

    def reuse_or_release(self, box: lir.Expr, element: t.Type) -> lir.Expr:
        """Give up a box for the next box of its size to take. When this was
        its one owner, what it held is released and the block is the answer.
        Otherwise it has one owner fewer, and the answer is no block."""
        held = self.release_at(
            element, self.offset_address(box, self.box_header_bytes(element))
        )
        unique = self.compare("eq", self.read_word(box, 0), 1)
        shared = lir.Seq(lir.Call("@last", (box,), I32), lir.Const(self.pointer, 0))
        return lir.If(unique, lir.Seq(held, box), shared)

    def span_set(
        self,
        slots: Slots,
        type_: t.SpanType,
        span: lir.Expr,
        index: lir.Expr,
        value: lir.Expr,
        mine: bool,
        site: str,
    ) -> lir.Expr:
        """`s.set(index, value)`: s with one element replaced. When the call
        owns the span and the span is the one owner of its boxed array, the
        element is replaced where it is; otherwise the elements are copied
        into a new boxed array first. `mine` says the call owns the span."""
        element = type_.element
        held = lir.Local(site, self.pointer)
        at = lir.Local(site + ".index", self.pointer)
        new = lir.Local(site + ".value", self.ir_type(element))
        unique = lir.Local(site + ".unique", I32)
        target = lir.Local(site + ".box", self.pointer)
        start = lir.Local(site + ".start", self.pointer)
        box, offset = self.read_word(held, 0), self.read_word(held, 1)
        count = self.read_word(held, 2)
        alone = (
            self.compare("eq", self.read_word(box, 0), 1) if mine else lir.Const(I32, 0)
        )
        first = self.offset_address(target, self.boxed_array_header(element))
        past = self.arithmetic(
            "mul", self.arithmetic("add", start, at), self.context.stride(element)
        )
        where = self.arithmetic("add", first, past)
        replaced = (
            self.release_at(element, where),
            self.store_value(element, where, 0, new),
        )
        writes, slot = self.new_span(slots, type_, target, start, count)
        body = let_each(
            (
                (unique, alone),
                (
                    target,
                    lir.If(unique, box, self.span_copy(element, held, mine, site)),
                ),
                (start, lir.If(unique, offset, lir.Const(self.pointer, 0))),
            ),
            effects_then_value((*replaced, *writes), slot),
        )
        outside = self.compare("ge_u", at, count)
        checked = lir.If(outside, lir.Unreachable(self.pointer), body)
        return let_each(((held, span), (at, index), (new, value)), checked)

    def span_copy(
        self, element: t.Type, held: lir.Local, mine: bool, site: str
    ) -> lir.Expr:
        """A new boxed array with a span's elements, each with one more owner.
        A call that owns the span gives up its owner of the old array."""
        fresh = lir.Local(site + ".fresh", self.pointer)
        box, offset = self.read_word(held, 0), self.read_word(held, 1)
        count = self.read_word(held, 2)
        header, stride = self.boxed_array_header(element), self.context.stride(element)
        source = self.arithmetic(
            "add",
            self.offset_address(box, header),
            self.arithmetic("mul", offset, stride),
        )
        elements = self.offset_address(fresh, header)
        copied = lir.Builtin(
            "(memory.copy {0} {1} {2})",
            (elements, source, self.arithmetic("mul", count, stride)),
            lir.Empty(),
        )
        kept: lir.Expr = lir.Nothing()
        if self.holds_counted_block(element):
            each = self.retain_or_release_each_function("retain", element)
            kept = lir.Call(each, (elements, count), lir.Empty())
        left: lir.Expr = lir.Nothing()
        if mine:
            left = lir.Call(self.release_array_function(element), (box,), lir.Empty())
        effects = (*self.new_boxed_array(fresh, count), copied, kept, left)
        made = self.allocate_boxed_array(element, count)
        return lir.Let(fresh.name, made, effects_then_value(effects, fresh))

    def retain_value(self, type_: t.Type, value: lir.Expr) -> lir.Expr:
        assert not self.context.is_affine(type_), "a box with one owner is not counted"
        if self.context.nullable_box(type_) is not None:
            kept = lir.Call("@retain", (value,), lir.Empty())
            return lir.If(self.compare("ne", value, 0), kept, lir.Nothing())
        if isinstance(t.erase(type_), t.BoxType):
            return lir.Call("@retain", (value,), lir.Empty())
        return self.retain_at(type_, value)

    def holds_counted_block(self, type_: t.Type) -> bool:
        """Whether a value of the type holds a counted block somewhere: a box,
        the boxed array a span or a text refers to, or a closure's
        environment. A type that holds none needs no counting at all."""
        erased = t.erase(type_)
        name = t.describe(erased, qualified=True)
        if name not in self.counts:
            self.counts[name] = self.type_holds_block(erased)
        return self.counts[name]

    def type_holds_block(self, type_: t.Type) -> bool:
        match type_:
            case t.BoxType() | t.VecType() | t.SpanType() | t.FnType():
                return True
            case t.PrimitiveType(name=name):
                return name == "Text"
            case t.ArrayType(element=element):
                return type_.count > 0 and self.holds_counted_block(element)
            case t.StructType() | t.RecordType():
                return any(
                    self.holds_counted_block(f.type) for f in self.context.fields(type_)
                )
            case t.EnumType():
                return any(
                    self.holds_counted_block(f.type)
                    for _, fields in self.context.cases(type_)
                    for f in fields
                )
            case t.ParamType() | t.LengthType():
                raise AssertionError("erased by the caller, and no value's type")

    def sole_block(
        self, type_: t.Type, address: lir.Expr
    ) -> tuple[str, lir.Expr] | None:
        """For a value that is one block's owner (a box, a span, a text, a
        closure): the function that releases the block, and the block as read
        from the value at an address."""
        match t.erase(type_):
            case t.BoxType() as box:
                return self.box_release_function(box), self.read_word(address, 0)
            case t.EnumType() as enum if self.context.nullable_box(enum) is not None:
                nullable = self.context.nullable_box(enum)
                assert nullable is not None
                release = self.box_release_function(nullable[0])
                return release, self.read_word(address, 0)
            case t.SpanType(element=element):
                return self.release_array_function(element), self.read_word(address, 0)
            case t.PrimitiveType(name="Text"):
                return self.release_array_function(t.UINT8), self.read_word(address, 0)
            case t.FnType():
                return RELEASE_ENV, self.read_word(address, 1)
            case _:
                return None

    def retain_at(self, type_: t.Type, address: lir.Expr) -> lir.Expr:
        if not self.holds_counted_block(type_):
            return lir.Nothing()
        if self.context.nullable_box(type_) is not None:
            return self.retain_value(type_, self.read_word(address, 0))
        found = self.sole_block(type_, address)
        if found is not None:
            return lir.Call("@retain", (found[1],), lir.Empty())
        return lir.Call(
            self.retain_or_release_function("retain", t.erase(type_)),
            (address,),
            lir.Empty(),
        )

    def vec_header(self, element: t.Type) -> int:
        """A Vec's block starts with its length and the length it was made
        with; then its values."""
        align = (
            1
            if self.context.is_zero_size(element)
            else self.context.layout(element).align
        )
        return round_up(2 * self.word, align)

    def vec_bytes(self, element: t.Type, length: lir.Expr) -> lir.Expr:
        values = self.arithmetic("mul", length, self.context.stride(element))
        return self.arithmetic("add", values, self.vec_header(element))

    def release_vec_function(self, element: t.Type) -> str:
        """The function that drops a Vec: what it holds, then its block."""
        erased = t.erase(element)
        vec = lir.Local("vec", self.pointer)

        def body() -> lir.Expr:
            length = self.read_word(vec, 0)
            made = self.vec_bytes(erased, self.read_word(vec, 1))
            freed = lir.Call("@free", (vec, made), lir.Empty())
            if not self.holds_counted_block(erased):
                return freed
            each = self.retain_or_release_each_function("drop", erased)
            values = self.offset_address(vec, self.vec_header(erased))
            return lir.Seq(lir.Call(each, (values, length), lir.Empty()), freed)

        name = f"@release Vec<{t.describe(erased, qualified=True)}>"
        return self.define_once(name, (vec,), body)

    def filled_vec(
        self,
        slots: Slots,
        element: t.Type,
        length: lir.Expr,
        value: lir.Expr,
        site: str,
    ) -> lir.Expr:
        """`Vec<T>.filled(n, x)`: a new Vec of `n` copies of `x`."""
        vec = lir.Local(site + ".vec", self.pointer)
        count = lir.Local(site + ".length", self.pointer)
        made = lir.Call("@alloc", (self.vec_bytes(element, count),), self.pointer)
        values = self.offset_address(vec, self.vec_header(element))
        fill = lir.Call(
            self.fill_function(element), (values, count, value), lir.Empty()
        )
        self.own_place(slots, t.VecType(element), vec)
        counts = (self.write_word(vec, 0, count), self.write_word(vec, 1, count))
        filled = effects_then_value((*counts, fill), vec)
        return lir.Let(count.name, length, lir.Let(vec.name, made, filled))

    def fill_function(self, element: t.Type) -> str:
        erased = t.erase(element)
        name = f"@fill {t.describe(erased, qualified=True)}"
        at, count = lir.Local("at", self.pointer), lir.Local("count", self.pointer)
        value = lir.Local("value", self.ir_type(erased))

        def body() -> lir.Expr:
            stride = self.context.stride(erased)
            rest = (
                self.arithmetic("add", at, stride),
                self.arithmetic("sub", count, 1),
                value,
            )
            again = lir.Call(name, rest, lir.Empty())
            stored = self.store_value(erased, at, 0, value)
            done = self.compare("eq", count, 0)
            return lir.If(done, lir.Nothing(), lir.Seq(stored, again))

        return self.define_once(name, (at, count, value), body)

    def release_at(self, type_: t.Type, address: lir.Expr) -> lir.Expr:
        if not self.holds_counted_block(type_):
            return lir.Nothing()
        if isinstance(t.erase(type_), t.VecType):
            return self.release_owned(Owned(self.load_value(type_, address), type_))
        found = self.sole_block(type_, address)
        if found is not None:
            return lir.Call(found[0], (found[1],), lir.Empty())
        return lir.Call(
            self.retain_or_release_function("drop", t.erase(type_)),
            (address,),
            lir.Empty(),
        )

    def retain_or_release_function(self, kind: str, type_: t.Type) -> str:
        """The function that retains or releases every block inside a struct,
        a record, an enum or an array at an address. The last release is a
        tail call, so a chain unwinds in constant stack."""
        name = f"@{kind} {t.describe(type_, qualified=True)}"
        at = lir.Local("at", self.pointer)
        return self.define_once(
            name, (at,), lambda: self.retain_or_release_body(kind, type_, at)
        )

    def define_once(
        self, name: str, taken: tuple[lir.Local, ...], body: Callable[[], lir.Expr]
    ) -> str:
        """Define a function the compiler writes, unless it is there. It is
        named before its body is made: a type may reach itself through an
        array or a box."""
        if name not in self.functions:
            self.functions[name] = lir.Function(name, taken, lir.Empty(), lir.Nothing())
            self.functions[name] = lir.Function(name, taken, lir.Empty(), body())
        return name

    def retain_or_release_body(
        self, kind: str, type_: t.Type, at: lir.Local
    ) -> lir.Expr:
        match type_:
            case t.ArrayType(element=element):
                each = self.retain_or_release_each_function(kind, element)
                count = lir.Const(self.pointer, type_.count)
                return lir.Call(each, (at, count), lir.Empty())
            case t.EnumType():
                return self.retain_or_release_cases(kind, type_, at)
            case _:
                fields = self.context.fields(type_)
                return self.retain_or_release_fields(kind, fields, at, 0)

    def retain_or_release_cases(
        self, kind: str, type_: t.EnumType, at: lir.Local
    ) -> lir.Expr:
        """An enum's blocks are found by its tag."""
        payload = self.context.payload_offset(type_)
        body: lir.Expr = lir.Nothing()
        for tag, (_, fields) in reversed(tuple(enumerate(self.context.cases(type_)))):
            if any(self.holds_counted_block(f.type) for f in fields):
                inside = self.retain_or_release_fields(kind, fields, at, payload)
                body = lir.If(tag_equals(at, tag), inside, body)
        return body

    def retain_or_release_fields(
        self, kind: str, fields: tuple[t.Field, ...], at: lir.Local, start: int
    ) -> lir.Expr:
        act = self.retain_at if kind == "retain" else self.release_at
        offsets, _ = self.context.layout_in_sequence(tuple(f.type for f in fields))
        return effects_in_turn(
            tuple(
                act(f.type, self.offset_address(at, start + offset))
                for f, offset in zip(fields, offsets, strict=True)
                if self.holds_counted_block(f.type)
            )
        )

    def retain_or_release_each_function(self, kind: str, element: t.Type) -> str:
        """The function that retains or releases the blocks of `count` values
        in a row, starting at an address: a loop, written as a tail call."""
        erased = t.erase(element)
        name = f"@{kind} each {t.describe(erased, qualified=True)}"
        at, count = lir.Local("at", self.pointer), lir.Local("count", self.pointer)

        def body() -> lir.Expr:
            act = self.retain_at if kind == "retain" else self.release_at
            stride = self.context.layout(erased).stride
            rest = (
                self.arithmetic("add", at, stride),
                self.arithmetic("sub", count, 1),
            )
            again = lir.Call(name, rest, lir.Empty())
            done = self.compare("eq", count, 0)
            return lir.If(done, lir.Nothing(), lir.Seq(act(erased, at), again))

        return self.define_once(name, (at, count), body)

    def release_box_function(self, element: t.Type) -> str:
        """The function that gives up one owner of a box of a type. When none
        is left it frees the box and releases what the box held.

        The box is freed first. Freeing only links the block into a list
        through its first word, and releasing never allocates, so what the
        box held is still there to release; and that order leaves the release
        in tail position, so a long chain of boxes is freed in constant stack.
        """
        erased = t.erase(element)
        if isinstance(erased, t.ArrayType):
            return self.release_array_function(erased.element)
        name = f"@release &{t.describe(erased, qualified=True)}"
        box = lir.Local("box", self.pointer)

        def body() -> lir.Expr:
            header = self.box_header_bytes(erased)
            size = lir.Const(self.pointer, header + self.context.size(erased))
            freed = lir.Call("@free", (box, size), lir.Empty())
            held = self.release_at(erased, self.offset_address(box, header))
            return self.if_last_owner(box, (freed, held))

        return self.define_once(name, (box,), body)

    def if_last_owner(self, box: lir.Local, effects: tuple[lir.Expr, ...]) -> lir.Expr:
        last = lir.Call("@last", (box,), I32)
        return lir.If(last, effects_in_turn(effects), lir.Nothing())

    def release_array_function(self, element: t.Type) -> str:
        """The function that gives up one owner of a boxed array, which a
        `&Arr<T, n>` and every span of it share. Its length is in the block."""
        erased = t.erase(element)
        name = f"@release Span<{t.describe(erased, qualified=True)}>"
        box = lir.Local("box", self.pointer)

        def body() -> lir.Expr:
            length = self.read_word(box, 1)
            size = self.boxed_array_bytes(erased, length)
            freed = lir.Call("@free", (box, size), lir.Empty())
            if not self.holds_counted_block(erased):
                return self.if_last_owner(box, (freed,))
            each = self.retain_or_release_each_function("drop", erased)
            elements = self.offset_address(box, self.boxed_array_header(erased))
            held = lir.Call(each, (elements, length), lir.Empty())
            return self.if_last_owner(box, (freed, held))

        return self.define_once(name, (box,), body)

    def boxed_array_header(self, element: t.Type) -> int:
        return self.box_header_bytes(t.ArrayType(element, t.LengthType(1)))

    def boxed_array_bytes(self, element: t.Type, length: lir.Expr) -> lir.Expr:
        """The size of a boxed array's block: its header, then the elements."""
        elements = self.arithmetic("mul", length, self.context.stride(element))
        return self.arithmetic("add", elements, self.boxed_array_header(element))

    def new_boxed_array(
        self, box: lir.Local, length: lir.Expr | int
    ) -> tuple[lir.Expr, lir.Expr]:
        """A new boxed array starts with a count of one owner, then its length."""
        return self.write_word(box, 0, 1), self.write_word(box, 1, length)

    def arithmetic(self, op: str, left: lir.Expr, right: lir.Expr | int) -> lir.Expr:
        """`add`, `sub` or `mul` of two addresses or counts."""
        p = self.pointer.valtype
        operand = lir.Const(self.pointer, right) if isinstance(right, int) else right
        return lir.Builtin(f"({p}.{op} {{0}} {{1}})", (left, operand), self.pointer)

    def compare(self, op: str, left: lir.Expr, right: lir.Expr | int) -> lir.Expr:
        """`eq`, `le_u`, `gt_u` or `ge_u` of two addresses or counts."""
        p = self.pointer.valtype
        operand = lir.Const(self.pointer, right) if isinstance(right, int) else right
        return lir.Builtin(f"({p}.{op} {{0}} {{1}})", (left, operand), I32)

    def body_values(
        self, node: ast.Def, parameters: tuple[tuple[str, Typed], ...]
    ) -> dict[str, Typed]:
        """What a body's names read. In a struct's instance method a field's
        name reads the field of `self`, unless a parameter has the name."""
        fields: dict[str, Typed] = {}
        if node.has_self and isinstance(parameters[0][1].type, t.StructType):
            receiver = parameters[0][1]
            for index, f in enumerate(self.context.fields(receiver.type)):
                got = self.read_field(receiver.type, index, receiver.ir)
                fields[f.name] = Typed(got, f.type, lent=receiver.lent)
        return {**fields, **dict(parameters)}

    def lower_builtin(
        self,
        method: Builtin,
        slots: Slots,
        receiver: lir.Expr,
        arguments: tuple[lir.Expr, ...],
        site: str,
    ) -> lir.Expr:
        match method.name, method.receiver:
            case "len", t.VecType():
                return self.read_word(receiver, 0)
            case "filled", t.VecType(element=element):
                return self.filled_vec(slots, element, arguments[0], arguments[1], site)
            case "utf8", _:
                # A text is laid out as the span of its bytes.
                return receiver
            case "concat", _:
                return self.concat(slots, receiver, arguments[0], site)
            case "len", t.ArrayType() as array:
                return lir.Seq(receiver, lir.Const(self.pointer, array.count))
            case "len", _:
                return self.read_word(receiver, 2)
            case "span", t.ArrayType() as array:
                return self.span_of_array(slots, receiver, array, site)
            case "span", t.BoxType(element=t.ArrayType() as array):
                return self.span_of_boxed_array(slots, receiver, array)
            case "make", t.SpanType(element=element):
                return self.make_span(slots, element, arguments[0], arguments[1], site)
            case "subspan", _:
                return self.subspan(slots, method.receiver, receiver, arguments, site)
            case "cast", _:
                return self.reinterpret(slots, method.receiver, method.result, receiver)
            case _:
                raise AssertionError(method.name)

    def reinterpret(
        self, slots: Slots, source: t.Type, target: t.Type, ir: lir.Expr
    ) -> lir.Expr:
        """The bytes of a value as a value of another type of the same size.
        A value in memory is cast where it is: nothing is mutated, so it and
        the cast can share their bytes."""
        if t.is_rigid(source) or t.is_rigid(target):
            return lir.Seq(ir, lir.Unreachable(self.ir_type(target)))
        source, to = t.erase(source), t.erase(target)
        if self.context.is_zero_size(source):
            return lir.Seq(ir, lir.Nothing())
        was, now = self.scalar_type(source), self.scalar_type(to)
        if was is None and now is None:
            return ir
        if was is None:
            return self.load_value(to, ir)
        if now is None:
            slot = slots.take(self.context.layout(to))
            return lir.Seq(self.store_value(source, slot, 0, ir), slot)
        assert isinstance(source, t.PrimitiveType)
        assert isinstance(to, t.PrimitiveType)
        template = builtins.reinterpret(source.name, to.name, self.pointer.valtype)
        return lir.Builtin(template, (ir,), now)

    def constant_value(self, declared: t.ConstDecl) -> Typed:
        """A const's value: a number is the number, and a value in memory is
        the address of its bytes in the module's data, put there once."""
        if declared not in self.constants:
            self.constants[declared] = self.evaluate_constant(declared)
        return self.constants[declared]

    def evaluate_constant(self, declared: t.ConstDecl) -> Typed:
        """Work out a const. For now its value is a literal, and its type is
        Pod, so the value is its bytes and nothing else."""
        node, module = declared.node, declared.module
        type_ = self.constant_type(declared)
        if not is_constant(node.value):
            only = "a const is a literal: a number, or an array or a record of literals"
            raise TypeCheckError(node.value.loc, "not-constant", only)
        name = f"const {module.name}.{node.name}"
        lowerer = Lowerer(self, name, Slots(self.pointer))
        body = Body(Typer(self.context, module), lowerer, module.visible, {})
        number = body.expr_of_type(node.value, type_).ir
        return self.constant_in_place(node.value, type_, number)

    def constant_type(self, declared: t.ConstDecl) -> t.Type:
        context, written = self.context, declared.node.type
        type_ = context.resolve_bounded_type(written, declared.module.visible)
        if not context.implements(type_, context.prelude_trait("Pod")):
            message = f"a const is Pod, and {t.describe(type_)} is not"
            raise TypeCheckError(written.loc, "not-pod", message)
        return type_

    def constant_in_place(
        self, value: ast.Expr, type_: t.Type, number: lir.Expr
    ) -> Typed:
        """A number is the number, and a value in memory is the address of
        its bytes in the module's data."""
        if self.context.is_zero_size(type_):
            return Typed(lir.Nothing(), type_)
        if self.scalar_type(type_) is not None:
            return Typed(number, type_)
        align = self.context.layout(type_).align
        address = self.static_data(self.literal_bytes(value, type_), align)
        return Typed(lir.Const(self.pointer, address), type_)

    def literal_bytes(self, node: ast.Expr, type_: t.Type) -> bytes:
        """The bytes of a literal of a Pod type, which has been checked
        against the type. No byte of a Pod value is padding, so its parts'
        bytes in order are its own."""
        match type_, node:
            case t.PrimitiveType(name=name), _:
                value = literal_value(node)
                assert value is not None
                size = self.context.layout(type_).size
                if name in builtins.FLOATS:
                    return struct.pack("<f" if size == 4 else "<d", value)
                assert isinstance(value, int)
                return (value % (1 << 8 * size)).to_bytes(size, "little")
            case t.ArrayType(element=element), ast.ArrayExpr(elements=elements):
                return b"".join(self.literal_bytes(e, element) for e in elements)
            case t.RecordType(fields=fields), ast.RecordExpr(fields=written):
                values = {f.name: f.value for f in written}
                return b"".join(
                    self.literal_bytes(values[f.name], f.type) for f in fields
                )
            case _:
                raise AssertionError(f"not a literal of {t.describe(type_)}")

    def lower_declarations(self) -> None:
        """Lower each declaration once, whether `main` reaches it or not, with
        its type parameters standing for nothing. What is lowered is thrown
        away: the errors are what it is for."""
        scratch = Program(self.context)
        for module in self.context.declarations.modules.values():
            for constant in module.constants.values():
                scratch.constant_value(constant)
        for module, node in self.context.declarations.definitions:
            scratch.lower_declaration(module, node)

    def lower_declaration(
        self, module: t.Module, node: ast.Struct | ast.Enum | ast.Trait | ast.Impl
    ) -> None:
        match node:
            case ast.Struct() | ast.Enum():
                self.context.layout(self.context.rigid_declared_type(module, node))
            case ast.Trait():
                self.lower_trait(module, node)
            case ast.Impl():
                self.lower_impl(module, node)

    def lower_trait(self, module: t.Module, node: ast.Trait) -> None:
        trait = module.visible[node.name]
        assert isinstance(trait, t.TraitDecl)
        self_type = t.ParamType("Self", self.context.with_supertraits(trait), None)
        self.lower_defs(node.body, module.visible, self_type, module)

    def lower_impl(self, module: t.Module, node: ast.Impl) -> None:
        context = self.context
        types = context.with_rigid_parameters(module.visible, module, node.formals)
        self_type = context.resolve_bounded_type(node.type, types)
        impl = context.impl_declared_by(node)
        Typer(context, module).visit_impl(impl, self_type, types)
        self.lower_defs(node.def_list, types, self_type, module)

    def lower_defs(
        self,
        defs: tuple[ast.Def, ...],
        types: Scope,
        self_type: t.Type,
        module: t.Module,
    ) -> None:
        for d in defs:
            scope = self.context.with_rigid_parameters(
                {**types, "Self": self_type}, module, d.formals
            )
            name = f"{t.describe(self_type, qualified=True)}.{d.name}"
            self.lower_method(d, scope, name, module)

    #
    # Representations
    #

    def ir_type(self, type_: t.Type) -> lir.Type:
        """What stands for a value of the type in Wasm: nothing for a type of
        size zero, a scalar for itself, and for a memory value its address."""
        if self.context.is_zero_size(type_):
            return lir.Empty()
        return self.scalar_type(type_) or self.pointer

    def scalar_type(self, type_: t.Type) -> lir.Scalar | None:
        erased = t.erase(type_)
        if self.context.nullable_box(erased) is not None:
            return self.pointer
        match erased:
            case t.PrimitiveType(name="Text" | "Unit"):
                return None
            case t.PrimitiveType(name="USize") | t.BoxType() | t.VecType():
                return self.pointer
            case t.PrimitiveType(name=name):
                return lir.Scalar(builtins.VALTYPES[name])
            case _:
                return None

    def offset_address(self, address: lir.Expr, offset: int) -> lir.Expr:
        if offset == 0:
            return address
        if isinstance(address, lir.Frame):
            return lir.Frame(address.offset + offset, address.type)
        p = self.pointer.valtype
        return lir.Builtin(
            f"({p}.add {{0}} ({p}.const {offset}))", (address,), self.pointer
        )

    def load_value(self, type_: t.Type, address: lir.Expr, offset: int = 0) -> lir.Expr:
        """The value of a type that is at an address: a scalar is read, a
        memory value is its address, and one of size zero is nothing."""
        if self.context.is_zero_size(type_):
            return lir.Seq(address, lir.Nothing())
        scalar = self.scalar_type(type_)
        if scalar is None:
            return self.offset_address(address, offset)
        bits, signed = self.memory_width(type_)
        return lir.Load(scalar, address, offset, bits, signed)

    def store_value(
        self, type_: t.Type, address: lir.Expr, offset: int, value: lir.Expr
    ) -> lir.Expr:
        """Put a value of a type at an address: a scalar is written, a memory
        value is copied, and one of size zero is only evaluated."""
        if self.context.is_zero_size(type_):
            return value
        if self.scalar_type(type_) is None:
            return lir.Copy(
                self.offset_address(address, offset),
                value,
                self.context.layout(type_).size,
            )
        return lir.Store(address, offset, value, self.memory_width(type_)[0])

    def memory_width(self, type_: t.Type) -> tuple[lir.Width, bool]:
        erased = t.erase(type_)
        pointer = isinstance(erased, t.BoxType | t.VecType) or erased == t.USIZE
        if pointer or self.context.nullable_box(erased) is not None:
            return (64 if self.word == 8 else 32), False
        assert isinstance(erased, t.PrimitiveType)
        bits = builtins.BITS[erased.name]
        assert bits != 0
        return bits, erased.name in builtins.SIGNED

    def box_header_bytes(self, type_: t.Type) -> int:
        """How many bytes of a box come before the value it holds: its count,
        and for an array its length, which a span of it will need."""
        erased = t.erase(type_)
        words = 2 if isinstance(erased, t.ArrayType) else 1
        align = (
            1
            if self.context.is_zero_size(erased)
            else self.context.layout(erased).align
        )
        return round_up(words * self.word, align)

    def read_field(self, type_: t.Type, index: int, receiver: lir.Expr) -> lir.Expr:
        fields = self.context.fields(type_)
        offsets, _ = self.context.layout_in_sequence(tuple(f.type for f in fields))
        return self.load_value(fields[index].type, receiver, offsets[index])

    def static_block(self, content: bytes, align: int) -> int:
        """Bytes in the module's data, put there once however often asked."""
        if content not in self.blocks:
            self.blocks[content] = self.static_data(content, max(align, self.word))
        return self.blocks[content]

    def static_data(self, content: bytes, align: int) -> int:
        address = round_up(self.data_end, align)
        self.statics.append(lir.Data(address, content))
        self.data_end = address + len(content)
        return address

    def word_bytes(self, *values: int) -> bytes:
        return b"".join(v.to_bytes(self.word, "little", signed=v < 0) for v in values)

    def text_literal(self, content: bytes) -> lir.Expr:
        """A text literal: in the module's data, a boxed array of its bytes,
        then a span over it. The array's count of -1 says it is never freed.
        Equal literals are one."""
        if content not in self.texts:
            word = self.word
            box = round_up(self.data_end, word)
            padding = bytes(-len(content) % word)
            array = self.word_bytes(-1, len(content)) + content + padding
            span = self.word_bytes(box, 0, len(content))
            self.static_data(array + span, word)
            self.texts[content] = box + len(array)
        return lir.Const(self.pointer, self.texts[content])

    def export_main(self, name: str, result: t.Type) -> None:
        """Export the entry as `main`. One that answers a memory value or a
        box is wrapped: the host does not say where to put a result, and
        nobody would release it."""
        if not self.in_memory(result) and not self.holds_counted_block(result):
            self.functions[name] = replace(self.functions[name], export="main")
            return
        slots = Slots(self.pointer)
        body = self.call_then_release(name, result, slots)
        self.functions["@main"] = lir.Function(
            "@main", (), lir.Empty(), body, export="main", frame=slots.frame
        )

    def call_then_release(self, name: str, result: t.Type, slots: Slots) -> lir.Expr:
        if self.in_memory(result):
            into = slots.take(self.context.layout(result))
            called = lir.Call(name, (), self.pointer, into)
            return effects_in_turn((called, self.release_at(result, into)))
        erased = t.erase(result)
        assert isinstance(erased, t.BoxType)
        release = self.release_box_function(erased.element)
        return lir.Call(release, (lir.Call(name, (), self.pointer),), lir.Empty())

    def in_memory(self, type_: t.Type) -> bool:
        return not self.context.is_zero_size(type_) and self.scalar_type(type_) is None

    def read_word(self, address: lir.Expr, index: int) -> lir.Expr:
        bits: lir.Width = 64 if self.word == 8 else 32
        return lir.Load(self.pointer, address, index * self.word, bits)

    def write_word(
        self, address: lir.Expr, index: int, value: lir.Expr | int
    ) -> lir.Expr:
        bits: lir.Width = 64 if self.word == 8 else 32
        if isinstance(value, int):
            value = lir.Const(self.pointer, value)
        return lir.Store(address, index * self.word, value, bits)

    def span_bytes_address(self, span: lir.Expr) -> lir.Expr:
        """Where a span of bytes starts: past its box's two words, at its offset."""
        bytes_ = self.offset_address(self.read_word(span, 0), 2 * self.word)
        return self.arithmetic("add", bytes_, self.read_word(span, 1))

    def new_span(
        self,
        slots: Slots,
        type_: t.Type,
        box: lir.Expr,
        offset: lir.Expr | int,
        count: lir.Expr | int,
    ) -> tuple[tuple[lir.Expr, ...], lir.Expr]:
        """A new span or text, which the call owns: what writes it, and its
        address. It is a boxed array, an offset into it, and a count."""
        slot = slots.take(self.context.layout(builtins.BYTES))
        self.own_place(slots, type_, slot)
        return self.span_words(slot, box, offset, count), slot

    def span_words(
        self,
        slot: lir.Expr,
        box: lir.Expr,
        offset: lir.Expr | int,
        count: lir.Expr | int,
    ) -> tuple[lir.Expr, ...]:
        return (
            self.write_word(slot, 0, box),
            self.write_word(slot, 1, offset),
            self.write_word(slot, 2, count),
        )

    def span_view(
        self, slots: Slots, values: lir.Expr, type_: t.VecType | t.ArrayType
    ) -> lir.Expr:
        """A span over a Vec's or an array's values that nobody owns. Its box
        is where a boxed array's two words would come before the values; a
        view never reads them."""
        held = slots.local(self.pointer)
        slot = slots.take(self.context.layout(builtins.BYTES))
        if isinstance(type_, t.VecType):
            box, count = held, self.read_word(held, 0)
        else:
            box = self.arithmetic("sub", held, 2 * self.word)
            count = lir.Const(self.pointer, type_.count)
        writes = self.span_words(slot, box, 0, count)
        return lir.Let(held.name, values, effects_then_value(writes, slot))

    def span_of_array(
        self, slots: Slots, array: lir.Expr, type_: t.ArrayType, site: str
    ) -> lir.Expr:
        """A span over all of an array, which goes into a new box for it. The
        span owns the box."""
        size, header = self.context.size(type_), self.box_header_bytes(type_)
        box = lir.Local(site + ".box", self.pointer)
        bytes_ = lir.Const(self.pointer, header + size)
        made = lir.Call("@alloc", (bytes_,), self.pointer)
        elements = self.offset_address(box, header)
        fill = self.copy_into_box(array, type_, elements) if size else (array,)
        span = t.SpanType(type_.element)
        writes, slot = self.new_span(slots, span, box, 0, type_.count)
        counts = self.new_boxed_array(box, type_.count)
        return lir.Let(
            box.name, made, effects_then_value((*counts, *fill, *writes), slot)
        )

    def copy_into_box(
        self, array: lir.Expr, type_: t.ArrayType, elements: lir.Expr
    ) -> tuple[lir.Expr, ...]:
        """An array's bytes into a box, which then owns one more of each
        block they hold."""
        copied = lir.Copy(elements, array, self.context.size(type_))
        if not self.holds_counted_block(type_.element):
            return (copied,)
        each = self.retain_or_release_each_function("retain", type_.element)
        count = lir.Const(self.pointer, type_.count)
        return copied, lir.Call(each, (elements, count), lir.Empty())

    def make_span(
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
        program runs; the span owns the box."""
        length = lir.Local(site + ".count", self.pointer)
        closure = lir.Local(site + ".each", self.pointer)
        box = lir.Local(site + ".box", self.pointer)
        operands = (
            self.offset_address(box, self.boxed_array_header(element)),
            lir.Const(self.pointer, 0),
            length,
            lir.Load(I32, closure, 0, 32),
            self.read_word(closure, 1),
        )
        filled = lir.Call(self.make_each_function(element), operands, lir.Empty())
        writes, slot = self.new_span(slots, t.SpanType(element), box, 0, length)
        effects = (*self.new_boxed_array(box, length), filled, *writes)
        made = self.allocate_boxed_array(element, length)
        body = lir.Let(box.name, made, effects_then_value(effects, slot))
        return lir.Let(length.name, count, lir.Let(closure.name, each, body))

    def allocate_boxed_array(self, element: t.Type, length: lir.Expr) -> lir.Expr:
        """A length whose bytes no memory could hold traps before any are
        asked for."""
        header = self.boxed_array_header(element)
        most = ((1 << (8 * self.word - 1)) - header) // max(
            self.context.stride(element), 1
        )
        size = self.boxed_array_bytes(element, length)
        made = lir.Call("@alloc", (size,), self.pointer)
        fits = self.compare("le_u", length, most)
        return lir.If(fits, made, lir.Unreachable(self.pointer))

    def make_each_function(self, element: t.Type) -> str:
        """The function that fills the values of a new array from an index on,
        each with what a closure answers for its index: a loop, written as a
        tail call. The closure is given as its code and its environment."""
        name = f"@make each {t.describe(t.erase(element), qualified=True)}"
        if name not in self.functions:
            self.functions[name] = self.make_each(name, element)
        return name

    def make_each(self, name: str, element: t.Type) -> lir.Function:
        at, index = lir.Local("at", self.pointer), lir.Local("index", self.pointer)
        count, env = lir.Local("count", self.pointer), lir.Local("env", self.pointer)
        code = lir.Local("code", I32)
        slots = Slots(self.pointer)
        lowerer = Lowerer(self, name, slots)
        # The code owns the environment it is called with, and this loop
        # only reads the closure: one more owner for each call.
        kept = lir.Call("@retain", (env,), lir.Empty())
        given = (Typed(index, t.USIZE),)
        value = lowerer.call_function(code, False, given, element, "each", env)
        stored = self.store_value(element, at, 0, lowerer.owned_value(value))
        after = self.offset_address(at, self.context.stride(element))
        rest = (after, self.arithmetic("add", index, 1), count, code, env)
        again = lir.Call(name, rest, lir.Empty())
        done = self.compare("eq", index, count)
        loop = lir.If(done, lir.Nothing(), effects_then_value((kept, stored), again))
        body = FunctionEnd(self, t.UNIT, slots).end(loop)
        taken = (at, index, count, code, env)
        return lir.Function(name, taken, lir.Empty(), body, frame=slots.frame)

    def span_of_boxed_array(
        self, slots: Slots, box: lir.Expr, type_: t.ArrayType
    ) -> lir.Expr:
        """A span over all of a boxed array: one more owner of the same box."""
        held = slots.local(self.pointer)
        span = t.SpanType(type_.element)
        writes, slot = self.new_span(slots, span, held, 0, type_.count)
        kept = lir.Call("@retain", (held,), lir.Empty())
        return lir.Let(held.name, box, effects_then_value((kept, *writes), slot))

    def subspan(
        self,
        slots: Slots,
        type_: t.Type,
        span: lir.Expr,
        arguments: tuple[lir.Expr, ...],
        site: str,
        view: bool = False,
    ) -> lir.Expr:
        """`s.subspan(start, count)`: count values from start, within s's
        count: one more owner of the same boxed array, or of a view none."""
        held = lir.Local(site, self.pointer)
        start = lir.Local(site + ".start", self.pointer)
        count = lir.Local(site + ".count", self.pointer)
        box, had = self.read_word(held, 0), self.read_word(held, 2)
        past = self.compare("gt_u", start, had)
        beyond = self.compare("gt_u", count, self.arithmetic("sub", had, start))
        outside = lir.Builtin("(i32.or {0} {1})", (past, beyond), I32)
        offset = self.arithmetic("add", self.read_word(held, 1), start)
        if view:
            slot = slots.take(self.context.layout(builtins.BYTES))
            made = effects_then_value(self.span_words(slot, box, offset, count), slot)
        else:
            writes, slot = self.new_span(slots, type_, box, offset, count)
            kept = lir.Call("@retain", (box,), lir.Empty())
            made = effects_then_value((*writes, kept), slot)
        checked = lir.If(outside, lir.Unreachable(self.pointer), made)
        first, second = arguments
        return let_each(((held, span), (start, first), (count, second)), checked)

    def concat(
        self, slots: Slots, left: lir.Expr, right: lir.Expr, site: str
    ) -> lir.Expr:
        """`a.concat(b)`: a's bytes then b's, copied into a new boxed array."""
        return self.join_texts(slots, (b"", b"", b""), (left, right), site)

    def join_texts(
        self,
        slots: Slots,
        literals: tuple[bytes, ...],
        values: tuple[lir.Expr, ...],
        site: str,
    ) -> lir.Expr:
        """One text: `literals[0]`, `values[0]`, `literals[1]`, and so on.
        With nothing to join, the one text there is answers."""
        if not values:
            return self.text_literal(literals[0])
        if len(values) == 1 and not any(literals):
            return values[0]
        data = self.static_data(b"".join(literals), 1) if any(literals) else 0
        join = TextJoin(self, literals, data, site)
        box = lir.Local(site, self.pointer)
        writes, slot = self.new_span(slots, t.TEXT, box, 0, join.total)
        made = lir.Call("@alloc_bytes", (join.total,), self.pointer)
        copies = join.copies(box, len(values))
        filled = lir.Let(box.name, made, effects_then_value((*copies, *writes), slot))
        return let_each(join.bindings(values), filled)

    def table_index(self, function: str) -> lir.Expr:
        index = self.table.setdefault(function, len(self.table))
        return lir.FunctionIndex(function, index)


#
# Scopes
#


@dataclass(frozen=True)
class FunctionEnd:
    """End a function: hand over its result, which the body gave up for its
    caller to own.

    A memory result is copied to where the caller asked. A call in tail
    position is handed this function's `out`, so it stays a tail call. A
    closure's code releases its environment last, or before such a call,
    whose arguments are computed first.
    """

    program: Program
    result: t.Type
    slots: Slots
    # Set where the answer is written at an address the caller gives.
    into: bool = False

    def end(self, value: lir.Expr) -> lir.Expr:
        memory = self.program.in_memory(self.result)
        match value:
            case lir.Let(name=name, value=bound, body=lir.Local(name=answer)) if (
                answer == name and name.startswith(OWN)
            ):
                # A value the call owns, bound only to be the result, is the
                # result: the call that makes it can be the last thing done.
                return self.end(bound)
            case lir.Let(name=name, value=bound, body=body):
                return lir.Let(name, bound, self.end(body))
            case lir.Seq(first=lir.Store() as store, then=lir.Local() as box) if (
                filled := self.field_filled(store, box)
            ):
                return filled
            case lir.Seq(first=first, then=then):
                return lir.Seq(first, self.end(then))
            case lir.If(condition=condition, then=then, otherwise=otherwise):
                return lir.If(condition, self.end(then), self.end(otherwise))
            case lir.Call() if self.into and self.can_write(value):
                into = lir.Local(INTO, self.program.pointer)
                return self.tail_call(self.call_into(value, into))
            case lir.Call() | lir.CallIndirect() if (
                value.into is not None
            ) == memory and not self.into:
                return self.tail_call(value)
            case lir.Unreachable():
                empty = memory or self.into
                return lir.Unreachable(lir.Empty() if empty else value.type)
            case _:
                return self.answer(value)

    def field_filled(self, store: lir.Store, box: lir.Local) -> lir.Expr | None:
        """A new box as the answer, when the last thing it is filled with is
        a call that can write its answer into the field itself. In a function
        that writes its answer, that call is then its last."""
        call = self.call_filling(store, box)
        if call is None:
            return None
        field_at = self.program.offset_address(box, store.offset)
        filled = self.call_into(call, field_at)
        if self.into:
            return lir.Seq(self.answer(box), self.tail_call(filled))
        return lir.Seq(filled, self.answer(box))

    def call_filling(self, store: lir.Store, box: lir.Local) -> lir.Call | None:
        """The call whose answer a store of a box's field writes, when the
        call can write it there itself."""
        if store.address != box or self.slots.cleanup:
            return None
        value = store.value
        while isinstance(value, lir.Let) and value.body == lir.Local(
            value.name, value.body.type
        ):
            value = value.value
        if isinstance(value, lir.Call) and self.can_write(value):
            return value
        return None

    def can_write(self, call: lir.Call) -> bool:
        """Whether a call's function could write its answer where it is told."""
        specialization = self.program.requested.get(call.function)
        if specialization is None or call.into is not None:
            return False
        return specialization.method.node.body is not None

    def call_into(self, call: lir.Call, address: lir.Expr) -> lir.Call:
        specialization = replace(self.program.requested[call.function], into=True)
        self.program.request_specialization(specialization)
        arguments = (*call.arguments, address)
        return replace(
            call, function=specialization.name, arguments=arguments, type=lir.Empty()
        )

    def answer(self, value: lir.Expr) -> lir.Expr:
        program, cleanup = self.program, tuple(self.slots.cleanup)
        if self.into:
            width, _ = program.memory_width(self.result)
            into = lir.Local(INTO, program.pointer)
            handed = lir.Store(into, 0, value, width)
            return effects_then_value((handed, *cleanup), lir.Nothing())
        if program.in_memory(self.result):
            out = lir.Local(OUT, program.pointer)
            handed = lir.Copy(out, value, program.context.layout(self.result).size)
            return effects_then_value((handed, *cleanup), lir.Nothing())
        if isinstance(value.type, lir.Empty):
            return effects_then_value((value, *cleanup), lir.Nothing())
        if not cleanup:
            return value
        answer = self.slots.local(value.type)
        return lir.Let(answer.name, value, effects_then_value(cleanup, answer))

    def tail_call(self, call: lir.Call | lir.CallIndirect) -> lir.Expr:
        program, cleanup = self.program, tuple(self.slots.cleanup)
        if program.in_memory(self.result):
            arguments = (*call.arguments, lir.Local(OUT, program.pointer))
            call = replace(call, arguments=arguments, type=lir.Empty(), into=None)
        if not cleanup:
            return call
        bound: list[tuple[lir.Local, lir.Expr]] = []
        arguments = tuple(self.bound_first(a, bound) for a in call.arguments)
        if isinstance(call, lir.CallIndirect):
            call = replace(call, index=self.bound_first(call.index, bound))
        made = effects_then_value(cleanup, replace(call, arguments=arguments))
        return let_each(tuple(bound), made)

    def bound_first(
        self, value: lir.Expr, bound: list[tuple[lir.Local, lir.Expr]]
    ) -> lir.Expr:
        """An operand of a call that the cleanup comes before: a local it is
        bound to, in `bound`, unless nothing could change it."""
        fixed = isinstance(value, lir.Local | lir.Const)
        if fixed or isinstance(value.type, lir.Empty):
            return value
        local = self.slots.local(value.type)
        bound.append((local, value))
        return local


@dataclass(frozen=True)
class TextJoin:
    """The code that joins texts into one. Everything is copied once, into
    one new boxed array: each literal from the module's data, where they are
    stored end to end from `data`, and each value from its own bytes."""

    program: Program
    literals: tuple[bytes, ...]
    data: int
    site: str

    @property
    def total(self) -> lir.Local:
        return lir.Local(self.site + ".length", self.program.pointer)

    def value(self, index: int) -> lir.Local:
        return lir.Local(f"{self.site}.{index}", self.program.pointer)

    def start(self, index: int) -> lir.Local:
        """Where a value goes: after the literal before it."""
        return lir.Local(f"{self.site}.at{index}", self.program.pointer)

    def length(self, index: int) -> lir.Expr:
        return self.program.read_word(self.value(index), 2)

    def end(self, index: int) -> lir.Expr:
        """Where the literal after a value ends."""
        p = self.program.pointer.valtype
        after = len(self.literals[index + 1])
        return lir.Builtin(
            f"({p}.add ({p}.add {{0}} {{1}}) ({p}.const {after}))",
            (self.start(index), self.length(index)),
            self.program.pointer,
        )

    def bindings(
        self, values: tuple[lir.Expr, ...]
    ) -> tuple[tuple[lir.Local, lir.Expr], ...]:
        """Each value, then where each goes, then the length of the whole."""
        first = lir.Const(self.program.pointer, len(self.literals[0]))
        held = tuple((self.value(i), value) for i, value in enumerate(values))
        starts = tuple(
            (self.start(i), first if i == 0 else self.end(i - 1))
            for i in range(len(values))
        )
        return (*held, *starts, (self.total, self.end(len(values) - 1)))

    def copies(self, box: lir.Local, count: int) -> tuple[lir.Expr, ...]:
        program = self.program
        bytes_ = program.offset_address(box, 2 * program.word)
        first = self.copy_literal(0, bytes_, lir.Const(program.pointer, 0))
        rest = (self.copy_value(index, bytes_) for index in range(count))
        return first + tuple(copy for copies in rest for copy in copies)

    def copy_literal(
        self, index: int, bytes_: lir.Expr, to: lir.Expr
    ) -> tuple[lir.Expr, ...]:
        p = self.program.pointer.valtype
        start = self.data + sum(map(len, self.literals[:index]))
        length = len(self.literals[index])
        copy = lir.Builtin(
            f"(memory.copy ({p}.add {{0}} {{1}}) ({p}.const {start})"
            f" ({p}.const {length}))",
            (bytes_, to),
            lir.Empty(),
        )
        return (copy,) if length else ()

    def copy_value(self, index: int, bytes_: lir.Expr) -> tuple[lir.Expr, ...]:
        """A value's bytes, then the literal after it."""
        program = self.program
        p = program.pointer.valtype
        start, length = self.start(index), self.length(index)
        source = program.span_bytes_address(self.value(index))
        copy = lir.Builtin(
            f"(memory.copy ({p}.add {{0}} {{1}}) {{2}} {{3}})",
            (bytes_, start, source, length),
            lir.Empty(),
        )
        end = lir.Builtin(f"({p}.add {{0}} {{1}})", (start, length), program.pointer)
        return (copy, *self.copy_literal(index + 1, bytes_, end))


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
    # Lent for this call: read here, owned and released by someone who
    # outlives the call. A `ref` parameter, and what is read out of one.
    lent: bool = False
    # A `ref` span parameter, which may be a Vec's or an array's values with
    # no box of their own to count: never copied, and lent on only to another
    # `ref` parameter.
    view: bool = False


@dataclass(eq=False)
class Owned:
    """A value a call owns: where it is, for its release, and its type. `place`
    is good anywhere in the function: an address in the frame, or a local of
    the function's own."""

    place: lir.Expr
    type: t.Type


@dataclass(eq=False)
class Reusable(Owned):
    """A block whose one owner let go of it at a match, kept for the next box
    of its size. `place` is a local that holds the block.

    `taken` says whether a box took it on the path being lowered. Branches
    agree on that once lowered: a branch that leaves it while another takes
    it frees it on entry. A block kept inside a branch is `closed` once the
    branch is lowered: the branches after it cannot take it, and it is
    released as its branch left it."""

    size: int = 0
    taken: bool = False
    closed: bool = False
    # What is known to be in the block where it is surely kept: each part a
    # pattern read out of it, as the local it is bound to, and the tag of
    # the case it was. A box built in the block need not write those again.
    unchanged: dict[tuple[int, int], lir.Expr] = field(
        default_factory=lambda: dict[tuple[int, int], lir.Expr]()
    )

    @property
    def certain(self) -> bool:
        """Whether the block is surely there, as a box with one owner's is.
        A counted box's is there only if its count was one, and its local is
        zero otherwise."""
        erased = t.erase(self.type)
        return isinstance(erased, t.BoxType) and erased.unique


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
    # Those of them that are an argument of a call, and are copied only for
    # what follows the call: lent to the call, they need no copy.
    lendable: set[int] = field(default_factory=set[int])
    # The mentions of a variable as an operand after an operand of the same
    # expression that hands it away: a call must not be lent what it is also
    # handed, so such a mention is a copy.
    also_handed: set[int] = field(default_factory=set[int])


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
    # Where the expression being lowered is written, for an error about it.
    at: Loc | None = None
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


#
# Expressions
#


@dataclass(frozen=True)
class Body:
    """The walk of one body. It visits the parts of each expression, then
    hands what they came to to the typer and to the lowerer."""

    typer: Typer
    lowerer: Lowerer
    scope: Scope
    values: Mapping[str, Typed]

    def result_for_caller(self, node: ast.Expr, expected: t.Type | None) -> Typed:
        lowerer = self.lowerer
        lowerer.slots.at = node.loc
        entry = lowerer.release_variables(self.values_unused_from(node))
        mark = lowerer.pending_mark()
        return lowerer.value_for_caller(self.expr_of_type(node, expected), mark, entry)

    def expr_of_type(self, node: ast.Expr, required: t.Type | None) -> Typed:
        value = self.expr(node, required)
        if required is not None:
            expect_type(required, value.type, node.loc)
        return value

    def expr(self, node: ast.Expr, expected: t.Type | None = None) -> Typed:
        """An expression's value. `expected` is only a hint: a literal takes
        its type from it."""
        slots = self.lowerer.slots
        outer, slots.mark = slots.mark, len(slots.pending)
        around, slots.at = slots.at, node.loc
        value = self.expr_by_kind(node, expected)
        mark, slots.mark = slots.mark, outer
        slots.at = around or node.loc
        return self.lowerer.release_temporaries(value, mark)

    def expr_by_kind(self, node: ast.Expr, expected: t.Type | None) -> Typed:
        match node:
            case ast.BoolExpr():
                return self.lowerer.visit_bool_expr(node)
            case ast.IntExpr() | ast.FloatExpr() | ast.UnaryExpr() if is_literal(node):
                return self.number_literal(node, expected)
            case ast.StringExpr():
                return self.lowerer.visit_string_expr(node)
            case ast.LidExpr():
                return self.lid_expr(node)
            case ast.ParenExpr(value=None):
                return Typed(lir.Nothing(), t.UNIT)
            case ast.ParenExpr(value=value) if value is not None:
                return self.expr(value, expected)
            case ast.LetExpr():
                return self.let_expr(node, expected)
            case ast.SequenceExpr():
                return self.sequence_expr(node, expected)
            case ast.IfExpr():
                return self.if_expr(node, expected)
            case ast.UnaryExpr(operator="&"):
                return self.box_expr(node, expected)
            case ast.UnaryExpr():
                return self.unary_expr(node)
            case ast.DerefExpr():
                return self.deref_expr(node)
            case ast.BinaryExpr(operator="and" | "or"):
                return self.logical_expr(node)
            case ast.BinaryExpr():
                return self.binary_expr(node)
            case ast.ConversionExpr():
                return self.conversion_expr(node)
            case ast.FmtExpr():
                return self.fmt_expr(node)
            case ast.ArrayExpr():
                return self.array_expr(node, expected)
            case ast.RecordExpr():
                return self.record_expr(node, expected)
            case ast.ConstructionExpr():
                return self.construction_expr(node, expected)
            case ast.CaseExpr():
                return self.case_expr(node, expected)
            case ast.LambdaExpr():
                return self.lambda_expr(node, expected)
            case ast.CallExpr():
                return self.call_expr(node)
            case ast.MatchExpr():
                return self.match_expr(node, expected)
            case ast.DotExpr():
                return self.dot_expr(node)
            case ast.IndexExpr():
                return self.index_expr(node)
            case ast.MethodCallExpr():
                return self.method_call_expr(node, expected)
            case ast.StaticMethodCallExpr():
                return self.static_method_call_expr(node, expected)
            case _:
                raise NotImplementedError()

    #
    # Literals, names and operators
    #

    def number_literal(self, node: ast.Expr, expected: t.Type | None) -> Typed:
        value = literal_value(node)
        assert value is not None
        type_ = self.typer.visit_number(node, value, expected)
        return self.lowerer.visit_number(value, type_)

    def lid_expr(self, node: ast.LidExpr) -> Typed:
        name, module = node.name, self.typer.module
        if name in self.values:
            last = self.uses.last.get(id(node))
            dying = None if last is None else self.values[last]
            return self.lowerer.visit_lid_expr(node, self.values[name], dying)
        parameter = self.scope.get(name)
        if isinstance(parameter, t.ParamType):
            return self.lowerer.visit_const_parameter(parameter)
        if name in module.constants:
            return self.lowerer.program.constant_value(module.constants[name])
        raise TypeCheckError(node.loc, "missing-symbol", f"unknown name {name!r}")

    def box_expr(self, node: ast.UnaryExpr, expected: t.Type | None) -> Typed:
        inner = boxed_hint(expected)
        if isinstance(node.operand, ast.CaseExpr):
            return self.boxed_case_expr(node, node.operand, expected)
        if isinstance(node.operand, ast.ConstructionExpr):
            return self.boxed_construction_expr(node, node.operand, expected)
        operand = self.expr(node.operand, inner)
        type_ = self.typer.visit_box_expr(node, operand.type, expected)
        return self.lowerer.visit_box_expr(type_, operand)

    def boxed_case_expr(
        self, node: ast.UnaryExpr, operand: ast.CaseExpr, expected: t.Type | None
    ) -> Typed:
        """`&E.C { .. }`: the case is built where its box keeps it."""
        signature = self.typer.case_signature(operand, boxed_hint(expected), self.scope)
        written = tuple(f.value for f in operand.fields)
        values, signature = self.arguments_in_turn(signature, written)
        case = self.typer.visit_case_expr(operand, signature, types_of(values))
        type_ = self.typer.visit_box_expr(node, case.type, expected)
        return self.lowerer.visit_boxed_case_expr(type_, case, values)

    def boxed_construction_expr(
        self,
        node: ast.UnaryExpr,
        operand: ast.ConstructionExpr,
        expected: t.Type | None,
    ) -> Typed:
        """`&S { .. }`: the struct is built where its box keeps it."""
        hint = boxed_hint(expected)
        signature = self.typer.construction_signature(operand, hint, self.scope)
        written = tuple(f.value for f in operand.fields)
        values, signature = self.arguments_in_turn(signature, written)
        struct = self.typer.visit_construction_expr(
            operand, signature, types_of(values)
        )
        type_ = self.typer.visit_box_expr(node, struct, expected)
        return self.lowerer.visit_boxed_fields(type_, struct, operand.fields, values)

    def unary_expr(self, node: ast.UnaryExpr) -> Typed:
        operand = self.expr(node.operand)
        operation = self.typer.visit_unary_expr(node, operand.type)
        return self.lowerer.visit_operation(operation, (operand,))

    def deref_expr(self, node: ast.DerefExpr) -> Typed:
        receiver = self.expr(node.receiver)
        self.typer.visit_deref_expr(node, receiver.type)
        return self.lowerer.unbox(receiver)

    def logical_expr(self, node: ast.BinaryExpr) -> Typed:
        lowerer = self.lowerer
        left = self.expr(node.left, t.BOOL)
        before = lowerer.blocks_kept()
        right = self.expr(node.right, t.BOOL)
        evaluated = lowerer.branch_left(before)
        unchanged = tuple(taken for _, taken in before)
        _, frees = lowerer.join_kept(before, (evaluated, unchanged))
        self.typer.visit_logical_expr(node, left.type, right.type)
        skipped = self.values_named(self.uses.skipped.get(id(node), ()))
        return lowerer.visit_logical_expr(node, left, right, skipped, frees)

    def binary_expr(self, node: ast.BinaryExpr) -> Typed:
        if literal_first(node):
            right = self.expr(node.right)
            left = self.expr(node.left, right.type)
        else:
            left = self.expr(node.left)
            call = self.typer.operator_call(node, left.type)
            if call is not None:
                return self.method_call(left.type, left, call, t.BOOL)
            right = self.expr(node.right, left.type)
        operation = self.typer.visit_binary_expr(node, left.type, right.type)
        return self.lowerer.visit_binary_expr(node, operation, left, right)

    def conversion_expr(self, node: ast.ConversionExpr) -> Typed:
        value = self.expr(node.value)
        conversion = self.typer.visit_conversion_expr(node, value.type)
        return self.lowerer.visit_conversion_expr(conversion, value)

    def fmt_expr(self, node: ast.FmtExpr) -> Typed:
        arguments = tuple(self.expr(a) for a in node.arguments)
        displays = self.typer.visit_fmt_expr(node, types_of(arguments))
        return self.lowerer.visit_fmt_expr(node, displays, arguments)

    #
    # Control
    #

    def sequence_expr(self, node: ast.SequenceExpr, expected: t.Type | None) -> Typed:
        left, right = self.expr(node.left, t.UNIT), self.expr(node.right, expected)
        type_ = self.typer.visit_sequence_expr(node, left.type, right.type)
        return self.lowerer.visit_sequence_expr(type_, left, right)

    def if_expr(self, node: ast.IfExpr, expected: t.Type | None) -> Typed:
        lowerer = self.lowerer
        condition = self.expr(node.condition, t.BOOL)
        before = lowerer.blocks_kept()
        consequence = self.branch(node.consequence, expected)
        left = lowerer.branch_left(before)
        alternative = self.branch(node.alternative, expected)
        right = lowerer.branch_left(before)
        first, second = lowerer.join_kept(before, (left, right))
        consequence = consequence.entered_with(first)
        alternative = alternative.entered_with(second)
        type_ = self.typer.visit_if_expr(
            node,
            condition.type,
            consequence.value.type,
            alternative.value.type,
            expected,
        )
        return self.lowerer.visit_if_expr(type_, condition, consequence, alternative)

    def branch(self, node: ast.Expr, expected: t.Type | None) -> Branch:
        mark = self.lowerer.pending_mark()
        entry = self.lowerer.release_variables(self.values_unused_from(node))
        return Branch(self.expr(node, expected), mark, entry)

    def let_expr(self, node: ast.LetExpr, expected: t.Type | None) -> Typed:
        lowerer = self.lowerer
        mark = lowerer.pending_mark()
        annotation = None if node.type is None else self.resolve_type(node.type)
        init = self.expr_of_type(node.init, annotation)
        body, binding = self.let_binding(node.pattern, init, node.body)
        left = lowerer.release_pending_since(mark)
        return lowerer.visit_let_expr(binding, left, body.expr(node.body, expected))

    def let_binding(
        self, pattern: ast.Pattern, value: Typed, body: ast.Expr
    ) -> tuple[Body, Binding]:
        lowerer = self.lowerer
        if isinstance(pattern, ast.BindPattern):
            unused = pattern.name in self.uses.unused.get(id(body), frozenset())
            local = lowerer.local_for_binding(pattern, value.type)
            held = value.ir if unused else lowerer.owned_stable_value(value)
            inner = self.with_value(pattern.name, Typed(local, value.type))
            return inner, Binding(local, held, ())
        local, subject = lowerer.bind_match_subject("let", pattern.loc, value)
        test = self.pattern(pattern, subject)
        self.typer.visit_let_pattern(pattern, value.type)
        fields = self.fields_taken(pattern, body, subject)
        if fields is None:
            inner, parts = self.bind_pattern_names(test.bindings, body)
            return inner, Binding(local, value.ir, parts)
        shared = lowerer.shared_test(subject)
        unique = None if shared is None else shared[0]
        inner, parts = self.bind_pattern_names(test.bindings, body, True, unique)
        _, apart = lowerer.taken_apart(subject, fields, unique, False)
        if shared is not None:
            parts = (shared, *parts)
        return inner, Binding(local, value.ir, parts, (apart,))

    def match_expr(self, node: ast.MatchExpr, expected: t.Type | None) -> Typed:
        lowerer = self.lowerer
        mark = lowerer.pending_mark()
        value = self.expr(node.value)
        local, subject = lowerer.bind_match_subject("match", node.loc, value)
        left = lowerer.take_pending_since(mark)
        tests = tuple(self.pattern(arm.pattern, subject) for arm in node.arms)
        self.typer.visit_match_patterns(node, value.type)
        before = lowerer.blocks_kept(left)
        arms: list[Arm] = []
        ended: list[tuple[bool, ...]] = []
        for arm, test in zip(node.arms, tests, strict=True):
            first = arms[0].branch.value.type if arms else None
            hint = first if expected is None else expected
            arms.append(self.match_arm(arm, test, left, hint, value, subject))
            ended.append(lowerer.branch_left(before))
        frees = lowerer.join_kept(before, tuple(ended))
        arms = [arm.entered_with(f) for arm, f in zip(arms, frees, strict=True)]
        found = tuple(arm.branch.value.type for arm in arms)
        type_ = self.typer.visit_match_expr(node, found, expected)
        return lowerer.visit_match_expr(type_, local, value, tests, tuple(arms))

    def match_arm(
        self,
        arm: ast.MatchArm,
        test: Test,
        left: tuple[Owned, ...],
        expected: t.Type | None,
        subject: Typed,
        matched: Typed,
    ) -> Arm:
        """One arm of a match. What the matched value left owned, itself
        perhaps, is released as the arm is entered, once each name the arm
        uses owns its part. What the other arms use and this one does not is
        named as it was before the pattern's names.

        A value the arm owns and takes apart is let go of by `taken_apart`:
        its one owner moves the parts out instead of counting them, and keeps
        a box's block when the arm builds a box."""
        lowerer = self.lowerer
        dead = lowerer.release_variables(self.values_unused_from(arm.body))
        start = lowerer.restore_pending(left)
        fields = self.fields_taken(arm.pattern, arm.body, subject)
        if fields is None:
            body, held = self.bind_pattern_names(test.bindings, arm.body)
            entry = (*dead, *lowerer.release_pending_since(start))
            mark = lowerer.pending_mark()
            return Arm(Branch(body.expr(arm.body, expected), mark, entry), held)
        shared = lowerer.shared_test(subject)
        unique = None if shared is None else shared[0]
        body, held = self.bind_pattern_names(test.bindings, arm.body, True, unique)
        kept, apart = lowerer.taken_apart(subject, fields, unique, builds_box(arm.body))
        if kept is not None and kept.certain:
            tag = self.case_tag(arm.pattern, subject)
            kept.unchanged = lowerer.parts_in_place(matched, held, tag)
        entry = (*dead, *lowerer.release_pending_since(start))
        mark = lowerer.pending_mark()
        if shared is not None:
            held = (shared, *held)
        if kept is None:
            entry = (apart, *entry)
        else:
            lowerer.slots.pending.append(kept)
            assert isinstance(kept.place, lir.Local)
            held = (*held, (kept.place, apart))
        return Arm(Branch(body.expr(arm.body, expected), mark, entry), held)

    def case_tag(self, pattern: ast.Pattern, subject: Typed) -> int | None:
        """The tag of the case a pattern takes a boxed enum apart as."""
        if not isinstance(pattern, ast.CasePattern):
            return None
        inner = self.lowerer.unbox(subject)
        return self.typer.visit_case_pattern(pattern, inner.type, self.scope).tag

    def fields_taken(
        self, pattern: ast.Pattern, body: ast.Expr, subject: Typed
    ) -> tuple[tuple[Typed, bool], ...] | None:
        """Every field of the case or struct that an arm's pattern takes a
        value apart into, and whether a name the arm uses takes it. None
        unless the call owns the value and the pattern names fields and
        nothing deeper."""
        lowerer = self.lowerer
        if not lowerer.owns_whole(subject):
            return None
        if not isinstance(pattern, ast.CasePattern | ast.StructPattern):
            return None
        boxed = isinstance(subject.type, t.BoxType)
        inner = lowerer.unbox(subject) if boxed else subject
        if isinstance(pattern, ast.CasePattern):
            parts = self.typer.visit_case_pattern(pattern, inner.type, self.scope)
        else:
            parts = self.typer.visit_struct_pattern(pattern, inner.type, self.scope)
        written = tuple(written_pattern(f) for f in pattern.fields)
        if not all(
            isinstance(w, ast.BindPattern | ast.WildcardPattern) for w in written
        ):
            return None
        unused = self.uses.unused.get(id(body), frozenset())
        moved = {
            parts.chosen[i]
            for i, w in enumerate(written)
            if isinstance(w, ast.BindPattern) and w.name not in unused
        }
        every = replace(parts, chosen=tuple(range(len(parts.fields))))
        values = lowerer.read_fields(inner, every)
        return tuple((value, i in moved) for i, value in enumerate(values))

    #
    # Patterns
    #

    def pattern(self, pattern: ast.Pattern, subject: Typed) -> Test:
        """A pattern that tests something meets what a box holds, not the box."""
        if not is_irrefutable(pattern):
            subject = self.lowerer.unbox_fully(subject)
        typer, scope = self.typer, self.scope
        match pattern:
            case ast.WildcardPattern():
                return Test(None, ())
            case ast.BindPattern():
                return Test(None, ((pattern, subject),))
            case ast.LiteralPattern(value=ast.ParenExpr()):
                typer.visit_unit_pattern(pattern, subject.type)
                return Test(None, ())
            case ast.LiteralPattern():
                return self.literal_pattern(pattern, subject)
            case ast.CasePattern():
                parts = typer.visit_case_pattern(pattern, subject.type, scope)
                return self.fields_pattern(pattern, subject, parts)
            case ast.StructPattern():
                parts = typer.visit_struct_pattern(pattern, subject.type, scope)
                return self.fields_pattern(pattern, subject, parts)
            case _:
                raise NotImplementedError()

    def literal_pattern(self, pattern: ast.LiteralPattern, subject: Typed) -> Test:
        literal = self.expr(pattern.value, subject.type)
        test = self.typer.visit_literal_pattern(pattern, subject.type, literal.type)
        return self.lowerer.visit_literal_pattern(pattern, test, subject, literal)

    def fields_pattern(
        self, pattern: ast.CasePattern | ast.StructPattern, subject: Typed, parts: Parts
    ) -> Test:
        values = self.lowerer.read_fields(subject, parts)
        tests = tuple(
            self.pattern(written_pattern(f), value)
            for f, value in zip(pattern.fields, values, strict=True)
        )
        return self.lowerer.visit_fields_pattern(subject, parts, tests)

    def bind_pattern_names(
        self,
        bindings: tuple[tuple[ast.BindPattern, Typed], ...],
        body: ast.Expr,
        moving: bool = False,
        unique: lir.Local | None = None,
    ) -> tuple[Body, tuple[tuple[lir.Local, lir.Expr], ...]]:
        """A body with each name of a pattern bound to its part of the
        subject, and what binds them. A name the body uses owns its part, so
        the subject can be released before the body. A part of a lent subject
        is lent. With `moving`, the parts are moved out of a subject the call
        owns: always, or where `unique` says a counted box has one owner."""
        require_unique_names(tuple((b.name, b.loc) for b, _ in bindings), "binding")
        unused = self.uses.unused.get(id(body), frozenset())
        inner, held = self, list[tuple[lir.Local, lir.Expr]]()
        for b, value in bindings:
            local = self.lowerer.local_for_binding(b, value.type)
            if b.name in unused or value.lent:
                kept = value.ir
            elif moving:
                kept = self.lowerer.moved_or_retained(value, unique)
            else:
                kept = self.lowerer.owned_stable_value(value)
            held.append((local, kept))
            bound = Typed(local, value.type, lent=value.lent, view=value.view)
            inner = inner.with_value(b.name, bound)
        return inner, tuple(held)

    #
    # Aggregates
    #

    def array_expr(self, node: ast.ArrayExpr, expected: t.Type | None) -> Typed:
        hint = element_hint(expected)
        elements: list[Typed] = []
        for element in node.elements:
            elements.append(self.expr(element, hint))
            hint = hint or elements[0].type
        type_ = self.typer.visit_array_expr(node, types_of(tuple(elements)), expected)
        return self.lowerer.visit_array_expr(type_, tuple(elements))

    def record_expr(self, node: ast.RecordExpr, expected: t.Type | None) -> Typed:
        hints = record_hints(node, expected)
        values = tuple(self.expr(f.value, hints.get(f.name)) for f in node.fields)
        type_ = self.typer.visit_record_expr(node, types_of(values), expected)
        return self.lowerer.build_fields(type_, node.fields, values)

    def construction_expr(
        self, node: ast.ConstructionExpr, expected: t.Type | None
    ) -> Typed:
        signature = self.typer.construction_signature(node, expected, self.scope)
        written = tuple(f.value for f in node.fields)
        values, signature = self.arguments_in_turn(signature, written)
        type_ = self.typer.visit_construction_expr(node, signature, types_of(values))
        return self.lowerer.build_fields(type_, node.fields, values)

    def case_expr(self, node: ast.CaseExpr, expected: t.Type | None) -> Typed:
        signature = self.typer.case_signature(node, expected, self.scope)
        written = tuple(f.value for f in node.fields)
        values, signature = self.arguments_in_turn(signature, written)
        case = self.typer.visit_case_expr(node, signature, types_of(values))
        return self.lowerer.visit_case_expr(case, values)

    def dot_expr(self, node: ast.DotExpr) -> Typed:
        receiver = self.lowerer.unbox_fully(self.expr(node.receiver))
        index = self.typer.visit_dot_expr(node, receiver.type)
        return self.lowerer.visit_dot_expr(receiver, index)

    def index_expr(self, node: ast.IndexExpr) -> Typed:
        receiver = self.lowerer.unbox_fully(self.expr(node.receiver))
        index = self.expr(node.index, t.USIZE)
        element = self.typer.visit_index_expr(node, receiver.type, index.type)
        return self.lowerer.visit_index_expr(node, element, receiver, index)

    #
    # Closures and calls
    #

    def lambda_expr(self, node: ast.LambdaExpr, expected: t.Type | None) -> Typed:
        hint = lambda_hint(node, expected)
        parameters = self.typer.lambda_parameters(node, hint, self.scope)
        closure = self.lowerer.begin_closure(node, parameters, self.values)
        inner = Body(self.typer, closure.lowerer, self.scope, closure.values)
        body = inner.result_for_caller(node.body, hint.result if hint else None)
        type_ = self.typer.visit_lambda_expr(node, parameters, body.type)
        return self.lowerer.visit_lambda_expr(node, type_, closure, body)

    def call_expr(self, node: ast.CallExpr) -> Typed:
        callee = self.expr(node.callee)
        closure = self.typer.called_closure_type(node, callee.type)
        arguments = tuple(
            self.expr(a, parameter)
            for a, parameter in zip(node.arguments, closure.params, strict=True)
        )
        result = self.typer.visit_call_expr(node, closure, types_of(arguments))
        return self.lowerer.visit_call_expr(node, result, callee, arguments)

    def method_call_expr(
        self, node: ast.MethodCallExpr, expected: t.Type | None
    ) -> Typed:
        receiver = self.expr(node.receiver)
        owner = self.typer.method_receiver_type(node, receiver.type)
        receiver = self.lowerer.unbox_to(receiver, owner)
        return self.method_call(owner, receiver, node, expected)

    def static_method_call_expr(
        self, node: ast.StaticMethodCallExpr, expected: t.Type | None
    ) -> Typed:
        trait = self.typer.trait_named_as_receiver(node, self.scope)
        if trait is None:
            owner = resolve_type(node.receiver, self.scope)
            return self.method_call(owner, None, node, expected)
        receiver = self.expr(node.arguments[0])
        call = ast.MethodCallExpr(
            loc=node.loc,
            receiver=node.arguments[0],
            method=node.method,
            arguments=node.arguments[1:],
            type_arguments=node.type_arguments,
        )
        return self.method_call(receiver.type, receiver, call, expected, trait)

    def method_call(
        self,
        owner: t.Type,
        receiver: Typed | None,
        node: ast.MethodCallExpr | ast.StaticMethodCallExpr,
        expected: t.Type | None,
        trait: t.TraitDecl | None = None,
    ) -> Typed:
        typer, lowerer = self.typer, self.lowerer
        callee = typer.resolve_callee(
            owner, node, receiver is not None, self.scope, trait
        )
        if isinstance(callee, Builtin):
            arguments = tuple(
                self.expr(a, parameter)
                for a, parameter in zip(node.arguments, callee.params, strict=True)
            )
            typer.visit_builtin_call(node, callee, types_of(arguments))
            return lowerer.visit_builtin_call(node, callee, receiver, arguments)
        signature = typer.method_signature(callee, node, expected, self.scope)
        arguments, signature = self.arguments_in_turn(signature, node.arguments)
        call = typer.visit_method_call(node, callee, signature, types_of(arguments))
        return lowerer.visit_method_call(node, call, receiver, arguments)

    def arguments_in_turn(
        self, signature: Signature, nodes: tuple[ast.Expr, ...]
    ) -> tuple[tuple[Typed, ...], Signature]:
        values: list[Typed] = []
        for index, node in enumerate(nodes):
            values.append(self.expr(node, signature.expected_argument_type(index)))
            signature = signature.with_argument_type(index, values[-1].type)
        return tuple(values), signature

    #
    # Names
    #

    @property
    def uses(self) -> Uses:
        return self.lowerer.program.uses

    def resolve_type(self, node: ast.Type) -> t.Type:
        return self.typer.context.resolve_bounded_type(node, self.scope)

    def with_value(self, name: str, value: Typed) -> Body:
        return replace(self, values={**self.values, name: value})

    def values_named(self, names: tuple[str, ...]) -> tuple[Typed, ...]:
        return tuple(self.values[name] for name in names)

    def values_unused_from(self, node: ast.Expr) -> tuple[Typed, ...]:
        return self.values_named(self.uses.dead.get(id(node), ()))


@dataclass(frozen=True)
class Branch:
    """One of several branches: its value, where what it owns begins, and
    what it does on entry."""

    value: Typed
    mark: int
    entry: tuple[lir.Expr, ...]

    def entered_with(self, first: tuple[lir.Expr, ...]) -> Branch:
        return replace(self, entry=(*first, *self.entry))


@dataclass(frozen=True)
class Test:
    """The condition under which a pattern matches, if it tests anything, and
    the part of the value each of its names is bound to."""

    condition: lir.Expr | None
    bindings: tuple[tuple[ast.BindPattern, Typed], ...]


@dataclass(frozen=True)
class Binding:
    """What a `let` binds: the value to a local, then each name of a pattern
    to its part of it."""

    local: lir.Local
    value: lir.Expr
    parts: tuple[tuple[lir.Local, lir.Expr], ...]
    # What lets go of a value the pattern took apart, once its parts are bound.
    after: tuple[lir.Expr, ...] = ()


@dataclass(frozen=True)
class Arm:
    branch: Branch
    parts: tuple[tuple[lir.Local, lir.Expr], ...]

    def entered_with(self, first: tuple[lir.Expr, ...]) -> Arm:
        return replace(self, branch=self.branch.entered_with(first))


@dataclass(frozen=True)
class Closure:
    """A lambda while its body is lowered: its code's name and parameters,
    the body's lowerer, what the body's names read, and what it captures."""

    name: str
    lowerer: Lowerer
    values: Mapping[str, Typed]
    taken: tuple[lir.Local, ...]
    captures: tuple[Typed, ...]


@dataclass(frozen=True)
class Lowerer:
    """Lower each expression of one body from its lowered parts. `function`
    names the function being lowered; its closures are named after it.

    A variable owns its value, and so does the call for a value it just made.
    The last use of a value hands it on: to a callee, into a new value, to the
    caller. A use before the last counts one more owner of each block the
    value holds, and reading counts nothing. What is handed to nobody is
    released where it is used no more. This is the counting of Perceus
    (Reinking, Xie, de Moura and Leijen, 2021), without its reuse.
    """

    program: Program
    function: str
    slots: Slots

    @property
    def context(self) -> Context:
        return self.program.context

    #
    # Literals, names and operators
    #

    def visit_bool_expr(self, node: ast.BoolExpr) -> Typed:
        return Typed(lir.Const(I32, int(node.value)), t.BOOL)

    def visit_number(self, value: int | float, type_: t.PrimitiveType) -> Typed:
        valtype = builtins.valtype(type_.name, self.program.pointer.valtype)
        return Typed(lir.Const(lir.Scalar(valtype), value), type_)

    def visit_string_expr(self, node: ast.StringExpr) -> Typed:
        return Typed(self.program.text_literal(node.value.encode("utf-8")), t.TEXT)

    def visit_const_parameter(self, parameter: t.ParamType) -> Typed:
        count = lir.Const(self.program.pointer, t.number(parameter))
        return Typed(count, t.USIZE)

    def visit_lid_expr(
        self, node: ast.LidExpr, value: Typed, dying: Typed | None
    ) -> Typed:
        """A variable's value where it is mentioned. `dying` is the variable
        used last there: this one, or `self` when a field of it is read by
        its name. The call then owns it as it owns a value it just made. A
        lent variable is nobody's here to own."""
        program = self.program
        copied = id(node) in program.uses.copied and not value.lent
        if copied and program.holds_counted_block(value.type):
            # A later operand hands the variable away: this is a copy of the
            # call's own. As an argument of a call that is over by then, it
            # needs no copy: it is lent.
            if id(node) in program.uses.lendable:
                return value
            self.require_copyable(value)
            kept = program.retain_value(value.type, value.ir)
            return Typed(lir.Seq(kept, value.ir), value.type, self.own_value(value))
        if id(node) in program.uses.also_handed and not value.lent:
            # Read through, so that it does not look like a variable to lend.
            return Typed(lir.Builtin("{0}", (value.ir,), value.ir.type), value.type)
        if dying is None or dying.lent:
            return value
        owned = self.own_value(dying)
        return replace(value, owned=owned) if dying is value else value

    def require_copyable(self, value: Typed) -> None:
        """A value that holds a box with one owner is moved by its owner, or
        lent with `ref`; it is never copied."""
        assert self.slots.at is not None
        if value.view:
            raise_view_handed_on(self.slots.at)
        if self.context.is_affine(value.type):
            raise TypeCheckError(
                self.slots.at,
                "not-owned",
                f"a {t.describe(value.type)} has one owner: it is moved once, or"
                " lent to a `ref` parameter; here it would be copied",
            )

    def visit_box_expr(self, type_: t.BoxType, value: Typed) -> Typed:
        """`&e`: a new box. A counted box's block is a count of 1, then the
        value; an array's length comes between the two. A box with one owner
        is the value alone. A block kept for reuse is taken when it is the
        right size."""
        program = self.program
        erased = t.erase(value.type)
        header = program.header_of(type_)
        box = self.slots.local(program.pointer)
        taken = self.owned_value(value)
        counts = () if type_.unique else self.new_box_counts(box, erased)
        fill = (*counts, program.store_value(value.type, box, header, taken))
        made, _ = self.new_or_kept_block(header + self.context.size(erased))
        owned = program.own_place(self.slots, type_, box)
        boxed = lir.Let(box.name, made, effects_then_value(fill, box))
        return Typed(boxed, type_, owned)

    def visit_boxed_fields(
        self,
        type_: t.BoxType,
        struct: t.StructType,
        fields: tuple[ast.RecordField, ...],
        values: tuple[Typed, ...],
    ) -> Typed:
        program, context = self.program, self.context
        header = program.header_of(type_)
        taken = tuple(map(self.owned_value, values))
        declared = context.fields(struct)
        offsets, _ = context.layout_in_sequence(tuple(f.type for f in declared))
        places = {f.name: (f.type, header + offsets[i]) for i, f in enumerate(declared)}
        box = self.slots.local(program.pointer)
        counts = () if type_.unique else (program.write_word(box, 0, 1),)
        made, known = self.new_or_kept_block(header + context.size(struct))
        stores = tuple(
            program.store_value(places[f.name][0], box, places[f.name][1], v)
            for f, v in zip(fields, taken, strict=True)
        )
        owned = program.own_place(self.slots, type_, box)
        fill = (*counts, *stores_to_make(stores, known))
        boxed = lir.Let(box.name, made, effects_then_value(fill, box))
        return Typed(boxed, type_, owned)

    def visit_boxed_case_expr(
        self, type_: t.BoxType, case: Parts, values: tuple[Typed, ...]
    ) -> Typed:
        program, context, enum = self.program, self.context, case.type
        assert isinstance(enum, t.EnumType) and case.tag is not None
        if context.nullable_box(enum) is not None:
            return self.visit_box_expr(type_, self.visit_case_expr(case, values))
        header = program.header_of(type_)
        if not case.fields and not type_.unique:
            # A counted case with no fields is one block in the module's data,
            # which is never counted or freed.
            block = program.word_bytes(-1).ljust(header, b"\0")
            tagged = case.tag.to_bytes(4, "little").ljust(context.size(enum), b"\0")
            address = program.static_block(block + tagged, context.layout(enum).align)
            return Typed(lir.Const(program.pointer, address), type_)
        payload = header + context.payload_offset(enum)
        taken = tuple(map(self.owned_value, values))
        offsets, _ = context.layout_in_sequence(tuple(f.type for f in case.fields))
        box = self.slots.local(program.pointer)
        counts = () if type_.unique else (program.write_word(box, 0, 1),)
        made, known = self.new_or_kept_block(header + context.size(enum))
        stores = (
            lir.Store(box, header, lir.Const(I32, case.tag), 32),
            *(
                program.store_value(case.fields[i].type, box, payload + offsets[i], v)
                for i, v in zip(case.chosen, taken, strict=True)
            ),
        )
        fill = (*counts, *stores_to_make(stores, known))
        owned = program.own_place(self.slots, type_, box)
        boxed = lir.Let(box.name, made, effects_then_value(fill, box))
        return Typed(boxed, type_, owned)

    def new_or_kept_block(
        self, size: int
    ) -> tuple[lir.Expr, Mapping[tuple[int, int], lir.Expr]]:
        """A block of a size: one kept for reuse when there is one, which is
        then taken; and what is known to be in it already."""
        program = self.program
        made = lir.Call("@alloc", (lir.Const(program.pointer, size),), program.pointer)
        kept = self.kept_block(size)
        if kept is None:
            return made, {}
        kept.taken = True
        if kept.certain:
            return kept.place, kept.unchanged
        return lir.If(program.compare("ne", kept.place, 0), kept.place, made), {}

    def owns_whole(self, subject: Typed) -> bool:
        """Whether the call owns a value it can take apart: a box of one
        value, or a struct, a record or an enum in memory."""
        erased, owned = t.erase(subject.type), subject.owned
        if owned is None or all(o is not owned for o in self.slots.pending):
            return False
        if isinstance(erased, t.BoxType):
            return not isinstance(erased.element, t.ArrayType | t.BoxType)
        return isinstance(erased, t.StructType | t.RecordType | t.EnumType)

    def shared_test(self, subject: Typed) -> tuple[lir.Local, lir.Expr] | None:
        """A local that says whether a counted box has one owner, and what it
        is. None for a box with one owner and for a value in memory, which
        the call that owns them owns alone."""
        program, owned = self.program, subject.owned
        erased = t.erase(subject.type)
        assert owned is not None
        if not isinstance(erased, t.BoxType) or erased.unique:
            return None
        alone = program.compare("eq", program.read_word(owned.place, 0), 1)
        return self.slots.local(I32), alone

    def moved_or_retained(self, value: Typed, unique: lir.Local | None) -> lir.Expr:
        """A part of a value for a name to own. The one owner of the value
        moves the part out, and lets go of the value without releasing it. A
        counted box may have several owners, and then one of them counts the
        part: `unique` says which it is."""
        program = self.program
        if not program.holds_counted_block(value.type):
            return self.owned_stable_value(value)
        if unique is not None:
            self.require_copyable(value)
        if program.in_memory(value.type):
            layout = self.context.layout(value.type)
            slot = self.slots.take(layout)
            copied = lir.Copy(slot, value.ir, layout.size)
            if unique is None:
                return lir.Seq(copied, slot)
            kept = lir.If(unique, lir.Nothing(), program.retain_value(value.type, slot))
            return effects_then_value((copied, kept), slot)
        if unique is None:
            return value.ir
        held = self.slots.local(program.ir_type(value.type))
        kept = lir.If(unique, lir.Nothing(), program.retain_value(value.type, held))
        return lir.Let(held.name, value.ir, lir.Seq(kept, held))

    def taken_apart(
        self,
        subject: Typed,
        fields: tuple[tuple[Typed, bool], ...],
        unique: lir.Local | None,
        reuse: bool,
    ) -> tuple[Reusable | None, lir.Expr]:
        """Let go of a value whose parts a pattern took. Its one owner
        releases the parts no name took; of a box it then has the block, to
        keep for reuse or to free. One owner among several of a counted box
        gives up its count: `unique` says which it is. With `reuse`, the
        answer is the block kept, or zero, and where it is noted."""
        program, owned = self.program, subject.owned
        erased = t.erase(subject.type)
        assert owned is not None
        self.claim_pending(subject)
        untaken = self.release_each(
            tuple(Owned(value.ir, value.type) for value, moved in fields if not moved)
        )
        if not isinstance(erased, t.BoxType):
            return None, effects_in_turn(untaken)
        box, element = owned.place, erased.element
        size = program.header_of(erased) + self.context.size(element)
        shared = lir.Call("@last", (box,), I32)
        if not reuse:
            bytes_ = lir.Const(program.pointer, size)
            freed = lir.Call("@free", (box, bytes_), lir.Empty())
            alone = effects_in_turn((*untaken, freed))
            if unique is None:
                return None, alone
            return None, lir.If(unique, alone, lir.Seq(shared, lir.Nothing()))
        kept = Reusable(self.slots.local(program.pointer), subject.type, size)
        block = effects_then_value(untaken, box)
        if unique is None:
            return kept, block
        none = lir.Seq(shared, lir.Const(program.pointer, 0))
        return kept, lir.If(unique, block, none)

    def kept_block(self, size: int) -> Reusable | None:
        """The newest block of a size still kept on this path."""
        for kept, taken in reversed(self.blocks_kept()):
            if kept.size == size and not taken:
                return kept
        return None

    def blocks_kept(
        self, left: tuple[Owned, ...] = ()
    ) -> tuple[tuple[Reusable, bool], ...]:
        """The blocks kept for reuse that this path sees, and whether each
        is taken; `left` is what a match has yet to give back to its arms."""
        owned = (*self.slots.pending, *left)
        return tuple(
            (o, o.taken) for o in owned if isinstance(o, Reusable) and not o.closed
        )

    def branch_left(
        self, before: tuple[tuple[Reusable, bool], ...]
    ) -> tuple[bool, ...]:
        """Which of the blocks kept before a branch it took. They are set back
        as they were for the next branch, and those kept inside it closed."""
        took = tuple(kept.taken for kept, _ in before)
        known = {id(kept) for kept, _ in before}
        for kept, _ in self.blocks_kept():
            kept.closed = id(kept) not in known
        for kept, taken in before:
            kept.taken = taken
        return took

    def join_kept(
        self,
        before: tuple[tuple[Reusable, bool], ...],
        took: tuple[tuple[bool, ...], ...],
    ) -> tuple[tuple[lir.Expr, ...], ...]:
        """What each branch frees on entry: the blocks it leaves that another
        branch takes. Each block is then taken on every path or on none."""
        anywhere = tuple(map(any, zip(*took, strict=True)))
        frees = tuple(
            tuple(
                self.program.free_kept_block(kept)
                for (kept, _), mine, any_ in zip(before, left, anywhere, strict=True)
                if any_ and not mine
            )
            for left in took
        )
        for (kept, _), any_ in zip(before, anywhere, strict=True):
            kept.taken = any_
        return frees

    def parts_in_place(
        self,
        subject: Typed,
        held: tuple[tuple[lir.Local, lir.Expr], ...],
        tag: int | None,
    ) -> dict[tuple[int, int], lir.Expr]:
        """Each part bound to a local as it was read out of a box, by where
        it is in the block, and the tag of its case."""
        erased = t.erase(subject.type)
        assert isinstance(erased, t.BoxType)
        header = self.program.header_of(erased)
        at = self.unbox(subject).ir
        known: dict[tuple[int, int], lir.Expr] = {
            (header + value.offset, value.width): local
            for local, value in held
            if isinstance(value, lir.Load) and value.address == at
        }
        if tag is not None:
            known[(header, 32)] = lir.Const(I32, tag)
        return known

    def set_element(
        self,
        node: ast.MethodCallExpr | ast.StaticMethodCallExpr,
        method: Builtin,
        receiver: Typed,
        arguments: tuple[Typed, ...],
    ) -> Typed:
        assert isinstance(method.receiver, t.SpanType)
        site = binding_site("set", node.loc)
        mine = self.claim_pending(receiver)
        value = self.owned_value(arguments[1])
        mark = self.pending_mark()
        made = self.program.span_set(
            self.slots, method.receiver, receiver.ir, arguments[0].ir, value, mine, site
        )
        return Typed(made, method.result, self.slots.pending[mark])

    def new_box_counts(self, box: lir.Local, held: t.Type) -> tuple[lir.Expr, ...]:
        if isinstance(held, t.ArrayType):
            return self.program.new_boxed_array(box, held.count)
        return (self.program.write_word(box, 0, 1),)

    def unbox(self, boxed: Typed) -> Typed:
        assert isinstance(boxed.type, t.BoxType)
        element = boxed.type.element
        header = self.program.header_of(boxed.type)
        held = self.program.load_value(element, boxed.ir, header)
        return Typed(held, element, lent=boxed.lent)

    def unbox_fully(self, value: Typed) -> Typed:
        while isinstance(value.type, t.BoxType):
            value = self.unbox(value)
        return value

    def unbox_to(self, value: Typed, to: t.Type) -> Typed:
        while value.type != to:
            value = self.unbox(value)
        return value

    def visit_operation(
        self, operation: Operation, operands: tuple[Typed, ...]
    ) -> Typed:
        assert operation.template is not None
        type_ = self.program.ir_type(operation.type)
        made = lir.Builtin(operation.template, tuple(o.ir for o in operands), type_)
        return Typed(made, operation.type)

    def visit_conversion_expr(self, conversion: Operation, value: Typed) -> Typed:
        if conversion.template is None:
            return Typed(value.ir, conversion.type)
        return self.visit_operation(conversion, (value,))

    def visit_binary_expr(
        self, node: ast.BinaryExpr, operation: Operation, left: Typed, right: Typed
    ) -> Typed:
        made = self.visit_operation(operation, (left, right))
        assert isinstance(operation.type, t.PrimitiveType)
        overflowed = builtins.overflow(node.operator, operation.type.name)
        if overflowed is None:
            return made
        held = lir.Local(binding_site("result", node.loc), made.ir.type)
        test = lir.Builtin(overflowed, (held,), I32)
        checked = lir.If(test, lir.Unreachable(held.type), held)
        return Typed(lir.Let(held.name, made.ir, checked), operation.type)

    def visit_logical_expr(
        self,
        node: ast.BinaryExpr,
        left: Typed,
        right: Typed,
        skipped: tuple[Typed, ...],
        frees: tuple[lir.Expr, ...],
    ) -> Typed:
        """`skipped` is what only the right side uses, and `frees` the blocks
        kept for reuse that it takes: both are let go of when the right side
        does not run."""
        answer = lir.Const(I32, int(node.operator == "or"))
        released = (*frees, *self.release_variables(skipped))
        short = effects_then_value(released, answer)
        if node.operator == "and":
            return Typed(lir.If(left.ir, right.ir, short), t.BOOL)
        return Typed(lir.If(left.ir, short, right.ir), t.BOOL)

    def visit_fmt_expr(
        self,
        node: ast.FmtExpr,
        displays: tuple[Method, ...],
        arguments: tuple[Typed, ...],
    ) -> Typed:
        """`fmt("a{}b", x)`: the format with each value's text in place of
        its `{}`, built in one new array. Every value is worked out before
        any is handed or lent to its `display`."""
        program = self.program
        site = binding_site("fmt", node.loc)
        locals_ = tuple(
            lir.Local(f"{site}.value{i}", program.ir_type(a.type))
            for i, a in enumerate(arguments)
        )
        lent = tuple(map(self.lends, arguments))
        passed = tuple(
            self.passed(a, to) for a, to in zip(arguments, lent, strict=True)
        )
        held = tuple(zip(locals_, (a.ir for a in passed), strict=True))
        mark = self.pending_mark()
        texts = tuple(
            self.call_display(method, Typed(local, a.type), to, written.loc)
            for method, local, a, to, written in zip(
                displays, locals_, arguments, lent, node.arguments, strict=True
            )
        )
        literals = tuple(piece.encode("utf-8") for piece in node.pieces)
        joined = program.join_texts(self.slots, literals, texts, site)
        made = self.slots.pending[mark:]
        return Typed(let_each(held, joined), t.TEXT, made[-1] if made else None)

    def call_display(
        self, method: Method, value: Typed, lent: bool, loc: Loc
    ) -> lir.Expr:
        specialization = Specialization.at(method, (), (lent,), loc)
        self.program.request_specialization(specialization)
        site = binding_site("display", loc)
        return self.call_function(specialization.name, False, (value,), t.TEXT, site).ir

    #
    # Control
    #

    def visit_sequence_expr(self, type_: t.Type, left: Typed, right: Typed) -> Typed:
        return Typed(lir.Seq(left.ir, right.ir), type_, right.owned)

    def visit_if_expr(
        self, type_: t.Type, condition: Typed, consequence: Branch, alternative: Branch
    ) -> Typed:
        (then, otherwise), owned = self.join_branches(type_, (consequence, alternative))
        return self.joined_value(lir.If(condition.ir, then, otherwise), type_, owned)

    def visit_let_expr(
        self, binding: Binding, left: tuple[lir.Expr, ...], body: Typed
    ) -> Typed:
        """`left` releases what the init left owned and no name took."""
        effects = (*binding.after, *left)
        inside = let_each(binding.parts, effects_then_value(effects, body.ir))
        made = lir.Let(binding.local.name, binding.value, inside)
        return Typed(made, body.type, body.owned)

    def visit_match_expr(
        self,
        type_: t.Type,
        local: lir.Local,
        value: Typed,
        tests: tuple[Test, ...],
        arms: tuple[Arm, ...],
    ) -> Typed:
        ended, owned = self.join_branches(type_, tuple(arm.branch for arm in arms))
        chain: lir.Expr = lir.Unreachable(self.program.ir_type(type_))
        for test, arm, end in reversed(tuple(zip(tests, arms, ended, strict=True))):
            body = let_each(arm.parts, end)
            if test.condition is None:
                chain = body
            else:
                chain = lir.If(test.condition, body, chain)
        return self.joined_value(lir.Let(local.name, value.ir, chain), type_, owned)

    #
    # Patterns
    #

    def visit_literal_pattern(
        self,
        pattern: ast.LiteralPattern,
        test: Method | Operation,
        subject: Typed,
        literal: Typed,
    ) -> Test:
        if isinstance(test, Operation):
            return Test(self.visit_operation(test, (subject, literal)).ir, ())
        specialization = Specialization.at(test, (), (True, True), pattern.loc)
        self.program.request_specialization(specialization)
        site = binding_site("eq", pattern.loc)
        operands = (replace(subject, owned=None), replace(literal, owned=None))
        equal = self.call_function(specialization.name, False, operands, t.BOOL, site)
        return Test(equal.ir, ())

    def passed(self, argument: Typed, lent: bool) -> Typed:
        """An argument as the callee gets it: as it is when it is lent, and
        the callee's to own otherwise."""
        if lent:
            return argument
        return Typed(self.owned_stable_value(argument), argument.type)

    def as_argument(self, argument: Typed, parameter: ast.Param, loc: Loc) -> Typed:
        """An argument as its parameter takes it. A Vec or an array lent to a
        `ref` span is a view of its values."""
        if argument.view and not parameter.ref:
            raise_view_handed_on(loc)
        passed = lent_as_span(parameter.type, argument.type) if parameter.ref else None
        if passed is None or passed == argument.type:
            return argument
        assert isinstance(argument.type, t.VecType | t.ArrayType)
        view = self.program.span_view(self.slots, argument.ir, argument.type)
        return Typed(view, passed, lent=True, view=True)

    def lends(self, argument: Typed) -> bool:
        """Whether an argument is lent to its callee and not handed over. A
        call hands over what it owns: a value it made, or a variable at its
        last use. It lends what is lent to it, and a variable it reads where
        the variable stands, which is used again later. A part read out of
        something is handed over as a copy: what it is read out of may be
        released first."""
        if not self.program.holds_counted_block(argument.type):
            return False
        if argument.lent:
            return True
        if isinstance(argument.ir, lir.Const):
            return False
        return not self.owns(argument) and is_stable_place(argument.ir)

    def owns(self, value: Typed) -> bool:
        """Whether this call owns a value and has yet to hand it on."""
        owned = value.owned
        return owned is not None and any(o is owned for o in self.slots.pending)

    def read_fields(self, subject: Typed, parts: Parts) -> tuple[Typed, ...]:
        context, fields = self.context, parts.fields
        if context.nullable_box(parts.type) is not None:
            return tuple(
                Typed(subject.ir, fields[i].type, lent=subject.lent)
                for i in parts.chosen
            )
        offsets, _ = context.layout_in_sequence(tuple(f.type for f in fields))
        base = 0
        if parts.tag is not None:
            assert isinstance(parts.type, t.EnumType)
            base = context.payload_offset(parts.type)
        return tuple(
            Typed(
                self.program.load_value(fields[i].type, subject.ir, base + offsets[i]),
                fields[i].type,
                lent=subject.lent,
            )
            for i in parts.chosen
        )

    def visit_fields_pattern(
        self, subject: Typed, parts: Parts, tests: tuple[Test, ...]
    ) -> Test:
        conditions = tuple(test.condition for test in tests)
        if parts.tag is not None:
            conditions = (self.is_case(subject, parts), *conditions)
        bindings = tuple(b for test in tests for b in test.bindings)
        return Test(all_conditions(conditions), bindings)

    def is_case(self, subject: Typed, parts: Parts) -> lir.Expr:
        nullable = self.context.nullable_box(parts.type)
        if nullable is None or parts.tag is None:
            assert parts.tag is not None
            return tag_equals(subject.ir, parts.tag)
        how = "eq" if parts.tag == nullable[1] else "ne"
        return self.program.compare(how, subject.ir, 0)

    #
    # Aggregates
    #

    def visit_array_expr(self, type_: t.ArrayType, values: tuple[Typed, ...]) -> Typed:
        program, context = self.program, self.context
        elements = tuple(map(self.owned_value, values))
        if context.is_zero_size(type_):
            return Typed(effects_then_value(elements, lir.Nothing()), type_)
        stride = context.layout(type_.element).stride
        slot = self.slots.take(context.layout(type_))
        stores = tuple(
            program.store_value(type_.element, slot, i * stride, e)
            for i, e in enumerate(elements)
        )
        owned = program.own_place(self.slots, type_, slot)
        return Typed(effects_then_value(stores, slot), type_, owned)

    def build_fields(
        self,
        type_: t.StructType | t.RecordType,
        fields: tuple[ast.RecordField, ...],
        values: tuple[Typed, ...],
    ) -> Typed:
        """Write the fields into a new slot, each where the layout keeps it,
        in the order the source gives them. A struct of size zero is not
        built: its fields are evaluated, in order."""
        program, context = self.program, self.context
        taken = tuple(map(self.owned_value, values))
        if context.is_zero_size(type_):
            return Typed(effects_then_value(taken, lir.Nothing()), type_)
        declared = context.fields(type_)
        offsets, layout = context.layout_in_sequence(tuple(f.type for f in declared))
        places = {f.name: (f.type, offsets[i]) for i, f in enumerate(declared)}
        slot = self.slots.take(layout)
        stores = tuple(
            program.store_value(places[f.name][0], slot, places[f.name][1], v)
            for f, v in zip(fields, taken, strict=True)
        )
        owned = program.own_place(self.slots, type_, slot)
        return Typed(effects_then_value(stores, slot), type_, owned)

    def visit_case_expr(self, case: Parts, values: tuple[Typed, ...]) -> Typed:
        """An enum's case: its tag, then each field where the case keeps it."""
        program, context, type_ = self.program, self.context, case.type
        assert isinstance(type_, t.EnumType) and case.tag is not None
        if context.nullable_box(type_) is not None:
            return self.nullable_case(type_, values)
        taken = tuple(map(self.owned_value, values))
        offsets, _ = context.layout_in_sequence(tuple(f.type for f in case.fields))
        payload = context.payload_offset(type_)
        slot = self.slots.take(context.layout(type_))
        stores = (
            lir.Store(slot, 0, lir.Const(I32, case.tag), 32),
            *(
                program.store_value(case.fields[i].type, slot, payload + offsets[i], v)
                for i, v in zip(case.chosen, taken, strict=True)
            ),
        )
        owned = program.own_place(self.slots, type_, slot)
        return Typed(effects_then_value(stores, slot), type_, owned)

    def nullable_case(self, type_: t.EnumType, values: tuple[Typed, ...]) -> Typed:
        """A case of an enum that is a box's pointer or zero."""
        program = self.program
        if not values:
            return Typed(lir.Const(program.pointer, 0), type_)
        taken = self.owned_value(values[0])
        held = self.slots.local(program.pointer)
        owned = program.own_place(self.slots, type_, held)
        return Typed(lir.Let(held.name, taken, held), type_, owned)

    def visit_dot_expr(self, receiver: Typed, index: int) -> Typed:
        field_type = self.context.fields(receiver.type)[index].type
        got = self.program.read_field(receiver.type, index, receiver.ir)
        return Typed(got, field_type, lent=receiver.lent)

    def visit_index_expr(
        self, node: ast.IndexExpr, element: t.Type, receiver: Typed, index: Typed
    ) -> Typed:
        program = self.program
        site = binding_site("span", node.loc)
        at = lir.Local(site + ".index", program.pointer)
        if self.context.is_zero_size(receiver.type):
            return self.index_nothing(element, receiver, index, at)
        held = lir.Local(site, program.pointer)
        count, where = self.count_and_element_address(receiver.type, held, at)
        trap = lir.Unreachable(program.ir_type(element))
        got = program.load_value(element, where)
        checked = lir.If(program.compare("ge_u", at, count), trap, got)
        read = lir.Let(held.name, receiver.ir, lir.Let(at.name, index.ir, checked))
        return Typed(read, element)

    def index_nothing(
        self, element: t.Type, receiver: Typed, index: Typed, at: lir.Local
    ) -> Typed:
        """An array whose values take no room: nothing is stored, but the
        index is still checked."""
        assert isinstance(receiver.type, t.ArrayType)
        stored = self.program.ir_type(element)
        trap = lir.Unreachable(stored)
        inside = lir.Nothing() if isinstance(stored, lir.Empty) else trap
        outside = self.program.compare("ge_u", at, receiver.type.count)
        read = lir.Let(at.name, index.ir, lir.If(outside, trap, inside))
        return Typed(lir.Seq(receiver.ir, read), element)

    def count_and_element_address(
        self, type_: t.Type, held: lir.Local, at: lir.Local
    ) -> tuple[lir.Expr, lir.Expr]:
        program = self.program
        assert isinstance(type_, t.ArrayType | t.SpanType | t.VecType)
        stride = self.context.stride(type_.element)
        if isinstance(type_, t.VecType):
            first = program.offset_address(held, program.vec_header(type_.element))
            past = program.arithmetic("mul", at, stride)
            return program.read_word(held, 0), program.arithmetic("add", first, past)
        if isinstance(type_, t.ArrayType):
            past = program.arithmetic("mul", at, stride)
            count = lir.Const(program.pointer, type_.count)
            return count, program.arithmetic("add", held, past)
        # A span's elements follow its box's two words; its offset counts them.
        first = program.offset_address(program.read_word(held, 0), 2 * program.word)
        index = program.arithmetic("add", program.read_word(held, 1), at)
        past = program.arithmetic("mul", index, stride)
        return program.read_word(held, 2), program.arithmetic("add", first, past)

    #
    # Closures
    #

    def begin_closure(
        self,
        node: ast.LambdaExpr,
        parameters: tuple[t.Type, ...],
        values: Mapping[str, Typed],
    ) -> Closure:
        """Start a lambda's code: a function of its own, which is handed the
        closure's environment first and reads its captures out of it."""
        program = self.program
        name = f"{self.function}.closure@{binding_site('', node.loc)[1:]}"
        names = tuple(n for n in sorted(free_names(node)) if n in values)
        captures = self.capture_values(node, names, values)
        slots = Slots(program.pointer)
        named = tuple(
            (p.name, type_) for p, type_ in zip(node.params, parameters, strict=True)
        )
        taken, given = program.function_parameters(named, slots, False)
        inside = {**self.captured_values_in_code(names, captures), **dict(given)}
        return Closure(name, Lowerer(program, name, slots), inside, taken, captures)

    def capture_values(
        self, node: ast.LambdaExpr, names: tuple[str, ...], values: Mapping[str, Typed]
    ) -> tuple[Typed, ...]:
        """What a closure captures. A variable used last there is the
        closure's to own from then on, unless it is lent. A field of `self`
        read by its name is read out of `self`, which then is used last
        there, and is released once its field is captured."""
        moved = self.program.uses.moved.get(id(node), frozenset())
        mine = {n for n in moved if not values[n].lent}
        captures = tuple(
            replace(values[n], owned=self.own_value(values[n]))
            if n in mine
            else values[n]
            for n in names
        )
        for other in sorted(mine - frozenset(names)):
            self.own_value(values[other])
        return captures

    def captured_values_in_code(
        self, names: tuple[str, ...], captures: tuple[Typed, ...]
    ) -> dict[str, Typed]:
        program = self.program
        env = lir.Local(ENV, program.pointer)
        offsets, _ = self.environment_layout(captures)
        return {
            name: Typed(program.load_value(c.type, env, offset), c.type)
            for name, c, offset in zip(names, captures, offsets, strict=True)
        }

    def environment_layout(
        self, captures: tuple[Typed, ...]
    ) -> tuple[tuple[int, ...], int]:
        """A closure's environment is a block: a count, a word for its glue,
        then a copy of each captured value. Where each copy is, and the size
        of the block."""
        offsets, layout = self.context.layout_in_sequence(
            tuple(c.type for c in captures)
        )
        header = 2 * self.program.word
        return tuple(header + offset for offset in offsets), header + layout.size

    def visit_lambda_expr(
        self, node: ast.LambdaExpr, type_: t.FnType, closure: Closure, body: Typed
    ) -> Typed:
        """The closure: its code's index in the table, then its environment."""
        program = self.program
        self.define_closure_code(closure, type_.result, body)
        slot = self.slots.take(self.context.layout(type_))
        code = lir.Store(slot, 0, program.table_index(closure.name), 32)
        if closure.captures:
            made = self.with_new_environment(node, closure, code, slot)
        else:
            made = effects_then_value((code, program.write_word(slot, 1, 0)), slot)
        return Typed(made, type_, program.own_place(self.slots, type_, slot))

    def with_new_environment(
        self, node: ast.LambdaExpr, closure: Closure, code: lir.Expr, slot: lir.Frame
    ) -> lir.Expr:
        program = self.program
        box = lir.Local(binding_site("env", node.loc), program.pointer)
        fill = self.fill_environment(closure, box)
        _, size = self.environment_layout(closure.captures)
        bytes_ = lir.Const(program.pointer, size)
        allocated = lir.Call("@alloc", (bytes_,), program.pointer)
        written = (*fill, code, program.write_word(slot, 1, box))
        return lir.Let(box.name, allocated, effects_then_value(written, slot))

    def define_closure_code(
        self, closure: Closure, result: t.Type, body: Typed
    ) -> None:
        """A closure's code. It owns the environment it is called with, as
        any parameter, and releases it last."""
        program, slots = self.program, closure.lowerer.slots
        env = lir.Local(ENV, program.pointer)
        taken, returned = program.with_result_parameter((env, *closure.taken), result)
        slots.cleanup.append(lir.Call(RELEASE_ENV, (env,), lir.Empty()))
        finished = FunctionEnd(program, result, slots).end(body.ir)
        program.functions[closure.name] = lir.Function(
            closure.name, taken, returned, finished, frame=slots.frame
        )

    def fill_environment(
        self, closure: Closure, box: lir.Local
    ) -> tuple[lir.Expr, ...]:
        program = self.program
        offsets, _ = self.environment_layout(closure.captures)
        glue = program.table_index(self.environment_drop_function(closure))
        return (
            program.write_word(box, 0, 1),
            lir.Store(box, program.word, glue, 32),
            *(
                program.store_value(c.type, box, offset, self.owned_value(c))
                for c, offset in zip(closure.captures, offsets, strict=True)
            ),
        )

    def environment_drop_function(self, closure: Closure) -> str:
        """The function that frees an environment when its last owner goes,
        and drops each capture. The block is freed first, as a box is."""
        program = self.program
        name = closure.name + ".env"
        env = lir.Local(ENV, program.pointer)
        offsets, size = self.environment_layout(closure.captures)
        freed = lir.Call("@free", (env, lir.Const(program.pointer, size)), lir.Empty())
        drops = tuple(
            program.release_at(c.type, program.offset_address(env, offset))
            for c, offset in zip(closure.captures, offsets, strict=True)
        )
        body = effects_in_turn((freed, *drops))
        program.functions[name] = lir.Function(name, (env,), lir.Empty(), body)
        return name

    def visit_call_expr(
        self,
        node: ast.CallExpr,
        result: t.Type,
        callee: Typed,
        arguments: tuple[Typed, ...],
    ) -> Typed:
        """Call the code a closure holds. The code takes the environment
        first, and owns it as it owns any argument: taking the closure hands
        it over, or counts it."""
        program, mark = self.program, self.slots.mark
        site = binding_site("closure", node.loc)
        held = lir.Local(site, program.pointer)
        closure = self.owned_value(callee)
        given = tuple(Typed(self.owned_stable_value(a), a.type) for a in arguments)
        env = program.read_word(held, 1)
        code = lir.Load(I32, held, 0, 32)
        call = self.call_function(code, False, given, result, site, env, mark)
        return replace(call, ir=lir.Let(held.name, closure, call.ir))

    #
    # Calls
    #

    def visit_builtin_call(
        self,
        node: ast.MethodCallExpr | ast.StaticMethodCallExpr,
        method: Builtin,
        receiver: Typed | None,
        arguments: tuple[Typed, ...],
    ) -> Typed:
        if method.name == "set" and isinstance(method.receiver, t.VecType):
            assert receiver is not None
            return self.set_in_vec(node, receiver, arguments[0], arguments[1])
        if method.name == "set" and receiver is not None:
            return self.set_element(node, method, receiver, arguments)
        site = binding_site(node.method, node.loc)
        if method.name == "subspan" and receiver is not None and receiver.view:
            given = tuple(a.ir for a in arguments)
            program, span = self.program, method.receiver
            made = program.subspan(self.slots, span, receiver.ir, given, site, True)
            return Typed(made, span, lent=True, view=True)
        mark = self.pending_mark()
        on = receiver.ir if receiver is not None else lir.Nothing()
        given = tuple(a.ir for a in arguments)
        made = self.program.lower_builtin(method, self.slots, on, given, site)
        # What the method made, if anything, is this call's to own.
        new = self.slots.pending[mark:]
        return Typed(made, method.result, new[-1] if new else None)

    def set_in_vec(
        self,
        node: ast.MethodCallExpr | ast.StaticMethodCallExpr,
        vec: Typed,
        index: Typed,
        value: Typed,
    ) -> Typed:
        """`v.set(i, x)`: the Vec with `x` written at `i`, where it is."""
        program = self.program
        assert isinstance(vec.type, t.VecType)
        element = vec.type.element
        if not self.claim_pending(vec):
            raise TypeCheckError(
                node.loc, "not-owned", "`set` takes its Vec, and this one is used again"
            )
        held = self.slots.local(program.pointer)
        at = lir.Local(binding_site("set", node.loc) + ".index", program.pointer)
        count, where = self.count_and_element_address(vec.type, held, at)
        old = program.release_at(element, where)
        stored = program.store_value(element, where, 0, self.owned_value(value))
        trap = lir.Unreachable(lir.Empty())
        written = lir.If(program.compare("ge_u", at, count), trap, lir.Seq(old, stored))
        made = lir.Let(at.name, index.ir, effects_then_value((written,), held))
        owned = program.own_place(self.slots, vec.type, held)
        return Typed(lir.Let(held.name, vec.ir, made), vec.type, owned)

    def visit_method_call(
        self,
        node: ast.MethodCallExpr | ast.StaticMethodCallExpr,
        call: Call,
        receiver: Typed | None,
        arguments: tuple[Typed, ...],
    ) -> Typed:
        """Each argument is handed over when this call owns it, and lent
        otherwise; the callee is lowered for the way it is passed them. A
        `ref` parameter is always lent. Pending values are released after a
        call that was lent a part of one."""
        program = self.program
        extern = call.method.node.link_name is not None
        site = binding_site(node.method, node.loc)
        declared = self.context.caller_declaration(call.method)
        asked = ((False,) if receiver else ()) + tuple(p.ref for p in declared.params)
        given = ((receiver,) if receiver else ()) + arguments
        lent = tuple(
            not extern and (ref or self.lends(a))
            for a, ref in zip(given, asked, strict=True)
        )
        specialization = Specialization.at(
            call.method, call.type_arguments, lent, node.loc
        )
        program.request_specialization(specialization)
        ours = any(
            to and not a.lent and (self.owns(a) or not is_stable_place(a.ir))
            for a, to in zip(given, lent, strict=True)
        )
        if not extern:
            given = tuple(self.passed(a, to) for a, to in zip(given, lent, strict=True))
            mine = len(given) - len(declared.params)
            given = given[:mine] + tuple(
                self.as_argument(a, p, node.loc)
                for a, p in zip(given[mine:], declared.params, strict=True)
            )
        mark = None if ours else self.slots.mark
        return self.call_function(
            specialization.name, extern, given, call.result, site, None, mark
        )

    def call_function(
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
        environment, are handed to it as `owned_stable_value` gives them,
        which is also what makes an address good for as long as the callee
        runs. An extern only borrows. This call owns the result. With `mark`,
        what was owned since then and handed to nobody is released before the
        call, so that a call in tail position stays one.
        """
        program = self.program
        left = () if mark is None or extern else self.release_pending_since(mark)
        memory = program.in_memory(result)
        into = self.slots.take(self.context.layout(result)) if memory else None
        homes = () if extern else self.argument_homes(arguments, env is not None)
        binds = env is not None or bool(left)
        bound = self.operands_in_order(arguments, site, env) if binds else ()
        passed = tuple(local for local, _ in bound) or tuple(a.ir for a in arguments)
        type_ = program.ir_type(result)
        made: lir.Expr
        if isinstance(callee, str):
            made = lir.Call(callee, passed, type_, into, homes)
        else:
            made = lir.CallIndirect(callee, passed, type_, into, homes)
        value = self.owned_result(made, result, into)
        return replace(value, ir=let_each(bound, effects_then_value(left, value.ir)))

    def argument_homes(
        self, arguments: tuple[Typed, ...], after_env: bool
    ) -> tuple[lir.Home, ...]:
        """Where each memory argument sits in the callee's frame, which is
        where a tail call moves it."""
        homes: list[lir.Home] = []
        room = 0
        for index, argument in enumerate(arguments):
            if self.program.in_memory(argument.type):
                layout = self.context.layout(argument.type)
                offset = round_up(room, layout.align)
                room = offset + layout.size
                kept = self.is_own_parameter_in_place(argument, offset)
                homes.append(lir.Home(index + after_env, offset, layout.size, kept))
        return tuple(homes)

    def operands_in_order(
        self, arguments: tuple[Typed, ...], site: str, env: lir.Expr | None
    ) -> tuple[tuple[lir.Local, lir.Expr], ...]:
        """A local for the environment and for each argument, so that they
        are worked out first, in order, then the releases, then the call."""
        program = self.program
        first = (
            () if env is None else ((lir.Local(f"{site}.env", program.pointer), env),)
        )
        rest = tuple(
            (lir.Local(f"{site}.{index}", program.ir_type(a.type)), a.ir)
            for index, a in enumerate(arguments)
        )
        return (*first, *rest)

    def owned_result(
        self, made: lir.Expr, result: t.Type, into: lir.Frame | None
    ) -> Typed:
        """A call's result, which the call owns: a memory value where it was
        written, and a box in a local."""
        program = self.program
        if into is not None:
            return Typed(made, result, program.own_place(self.slots, result, into))
        if not program.holds_counted_block(result):
            return Typed(made, result)
        answer = self.slots.local(made.type)
        owned = program.own_place(self.slots, result, answer)
        return Typed(lir.Let(answer.name, made, answer), result, owned)

    def is_own_parameter_in_place(self, argument: Typed, offset: int) -> bool:
        """Whether an argument is one of this function's own memory
        parameters, for the same room in the callee's frame as it has in this
        one: a tail call leaves it where it is."""
        at = argument.ir
        if not isinstance(at, lir.Local):
            return False
        return self.slots.given.get(at.name) == (offset, t.erase(argument.type))

    #
    # Ownership
    #

    def pending_mark(self) -> int:
        return len(self.slots.pending)

    def own_value(self, value: Typed) -> Owned | None:
        return self.program.own_place(self.slots, value.type, value.ir)

    def claim_pending(self, value: Typed) -> bool:
        pending = self.slots.pending
        if value.owned is None or all(o is not value.owned for o in pending):
            return False
        pending[:] = [o for o in pending if o is not value.owned]
        return True

    def owned_value(self, value: Typed) -> lir.Expr:
        """A value for a new owner, which stores it or passes it on. One this
        call owns is handed over; of any other, each block it holds counts
        one more owner."""
        if self.claim_pending(value) or not self.program.holds_counted_block(
            value.type
        ):
            return value.ir
        if isinstance(value.ir, lir.Const):
            # The module's data, or no box at all: nothing counts it.
            return value.ir
        self.require_copyable(value)
        held = self.slots.local(self.program.ir_type(value.type))
        kept = self.program.retain_value(value.type, held)
        return lir.Let(held.name, value.ir, lir.Seq(kept, held))

    def owned_stable_value(self, value: Typed) -> lir.Expr:
        """A value for a variable or a callee to own, and to read where it is.
        One this call owns is theirs as it is. A variable read where it stands
        counts one more owner and stays there: a frame's bytes outlive every
        use of them. Anything else is read out of something that may be freed
        first, so a memory value is copied into a slot."""
        program = self.program
        if self.claim_pending(value):
            return value.ir
        if not program.in_memory(value.type) or is_stable_place(value.ir):
            return self.owned_value(value)
        self.require_copyable(value)
        layout = self.context.layout(value.type)
        slot = self.slots.take(layout)
        copied = lir.Copy(slot, value.ir, layout.size)
        kept = (
            program.retain_value(value.type, slot)
            if program.holds_counted_block(value.type)
            else lir.Nothing()
        )
        return effects_then_value((copied, kept), slot)

    def bind_match_subject(
        self, name: str, loc: Loc, value: Typed
    ) -> tuple[lir.Local, Typed]:
        """The local a matched value is bound to, and the value read from it.
        A value that may be inside a block is read through the local without
        looking like a variable, so that a name bound to all of it copies it."""
        local = lir.Local(binding_site(name, loc), self.program.ir_type(value.type))
        fixed = value.owned is not None or is_stable_place(value.ir) or value.lent
        if fixed or not self.program.in_memory(value.type):
            return local, Typed(local, value.type, value.owned, value.lent)
        return local, Typed(lir.Builtin("{0}", (local,), local.type), value.type)

    def local_for_binding(self, pattern: ast.BindPattern, type_: t.Type) -> lir.Local:
        """The local a name is bound to: one of the function's own when its
        value is ever released, which can come after the binding's scope."""
        program = self.program
        if program.holds_counted_block(type_) or program.in_memory(type_):
            return self.slots.local(program.ir_type(type_))
        return lir.Local(
            binding_site(pattern.name, pattern.loc), program.ir_type(type_)
        )

    def release_pending_since(self, mark: int) -> tuple[lir.Expr, ...]:
        return self.release_each(self.take_pending_since(mark))

    def take_pending_since(self, mark: int) -> tuple[Owned, ...]:
        pending = self.slots.pending
        rest = tuple(pending[mark:])
        del pending[mark:]
        return rest

    def restore_pending(self, owned: tuple[Owned, ...]) -> int:
        mark = self.pending_mark()
        self.slots.pending.extend(owned)
        return mark

    def release_each(self, owned: tuple[Owned, ...]) -> tuple[lir.Expr, ...]:
        made = (self.program.release_owned(o) for o in owned)
        return tuple(r for r in made if not isinstance(r, lir.Nothing))

    def release_variables(self, values: tuple[Typed, ...]) -> tuple[lir.Expr, ...]:
        mine = tuple(Owned(v.ir, v.type) for v in values if not v.lent)
        return self.release_each(mine)

    def value_then_effects(
        self, ir: lir.Expr, type_: t.Type, effects: tuple[lir.Expr, ...]
    ) -> lir.Expr:
        if not effects:
            return ir
        if self.context.is_zero_size(type_):
            return effects_then_value((ir, *effects), lir.Nothing())
        held = self.slots.local(self.program.ir_type(type_))
        return lir.Let(held.name, ir, effects_then_value(effects, held))

    def release_temporaries(self, value: Typed, mark: int) -> Typed:
        """Release what was owned since a mark and handed to nobody, after a
        value is worked out. A value this call does not own may be read out
        of one of those, unless it is a number: then they are left for
        whoever takes the value, or for an expression around this one."""
        pending, program = self.slots.pending, self.program
        if all(o is value.owned for o in pending[mark:]):
            return value
        reads = program.holds_counted_block(value.type) or program.in_memory(value.type)
        if value.owned is None and reads:
            return value
        mine = self.claim_pending(value)
        releases = self.release_pending_since(mark)
        if mine and value.owned is not None:
            pending.append(value.owned)
        return replace(
            value, ir=self.value_then_effects(value.ir, value.type, releases)
        )

    def value_for_caller(
        self, value: Typed, mark: int, entry: tuple[lir.Expr, ...]
    ) -> Typed:
        """A body's value for its caller to own. `entry` releases the
        parameters the body never uses; what the body left owned is released
        after."""
        taken = self.owned_value(value)
        ir = self.value_then_effects(
            taken, value.type, self.release_pending_since(mark)
        )
        return Typed(effects_then_value(entry, ir), value.type)

    def join_branches(
        self, type_: t.Type, branches: tuple[Branch, ...]
    ) -> tuple[tuple[lir.Expr, ...], Owned | None]:
        """End branches alike, so that their one value is owned or not
        whichever ran. When any of them owns its value, or owns something
        else still, each hands its value over for the call to own, and
        releases the rest inside itself. The last is given as the local the
        value is then bound to; `answer` binds it."""
        if self.pending_mark() == branches[0].mark:
            return tuple(
                effects_then_value(b.entry, b.value.ir) for b in branches
            ), None
        ended: list[lir.Expr] = []
        for branch in reversed(branches):
            held = self.owned_stable_value(branch.value)
            kept = self.value_then_effects(
                held, type_, self.release_pending_since(branch.mark)
            )
            ended.append(effects_then_value(branch.entry, kept))
        place = self.slots.local(self.program.ir_type(type_))
        owned = self.program.own_place(self.slots, type_, place)
        return tuple(reversed(ended)), owned

    def joined_value(self, ir: lir.Expr, type_: t.Type, owned: Owned | None) -> Typed:
        if owned is None:
            return Typed(ir, type_)
        assert isinstance(owned.place, lir.Local)
        return Typed(lir.Let(owned.place.name, ir, owned.place), type_, owned)


#
# Free names
#


def free_names(node: ast.BaseNode) -> frozenset[str]:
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


@dataclass(frozen=True)
class LastUses:
    """Find where each variable of a body is used last, noting it in `uses`.

    `before` answers the variables that are live before an expression, from
    those live after it. It goes backward through the expression, against the
    order of evaluation: a mention of a variable that is not live after it is
    its last. A variable one branch uses and another does not is released on
    entry to the other.

    `held` are the variables that a later operand of some expression around
    this one uses last. What an earlier operand reads out of one of them may
    be held unread while the later operand hands the variable away, so such
    a mention takes a counted copy.
    """

    uses: Uses
    scope: Mapping[str, Var]
    held: frozenset[Var] = frozenset()

    def before(self, node: ast.BaseNode, live: frozenset[Var]) -> frozenset[Var]:
        match node:
            case ast.LidExpr(name=name) if name in self.scope:
                return self.before_mention(node, live)
            case ast.LetExpr(pattern=pattern, init=init, body=body):
                return self.before(init, self.before_bound(pattern, body, live))
            case ast.IfExpr():
                return self.before_if(node, live)
            case ast.BinaryExpr(operator="and" | "or"):
                return self.before_logical(node, live)
            case ast.MatchExpr():
                return self.before_match(node, live)
            case ast.LambdaExpr():
                return self.before_lambda(node, live)
            case _:
                return self.before_operands(node, live)

    def before_mention(self, node: ast.LidExpr, live: frozenset[Var]) -> frozenset[Var]:
        variable = self.scope[node.name]
        if variable not in live:
            self.uses.last[id(node)] = variable.name
        elif variable in self.held:
            self.uses.copied.add(id(node))
        return live | {variable}

    def before_bound(
        self, pattern: ast.Pattern, body: ast.Expr, live: frozenset[Var]
    ) -> frozenset[Var]:
        """What is live before a body, outside the names bound for it."""
        own = {n: Var(n) for n in bound_names(pattern)}
        inside = replace(self, scope={**self.scope, **own}).before(body, live)
        unused = frozenset(n for n, v in own.items() if v not in inside)
        self.uses.unused[id(body)] = unused
        return inside - frozenset(own.values())

    def before_if(self, node: ast.IfExpr, live: frozenset[Var]) -> frozenset[Var]:
        first = self.before(node.consequence, live)
        second = self.before(node.alternative, live)
        self.uses.dead[id(node.consequence)] = names_of(second - first)
        self.uses.dead[id(node.alternative)] = names_of(first - second)
        return self.before(node.condition, first | second)

    def before_logical(
        self, node: ast.BinaryExpr, live: frozenset[Var]
    ) -> frozenset[Var]:
        inside = self.before(node.right, live)
        self.uses.skipped[id(node)] = names_of(inside - live)
        return self.before(node.left, inside)

    def before_match(self, node: ast.MatchExpr, live: frozenset[Var]) -> frozenset[Var]:
        befores = tuple(
            self.before_bound(arm.pattern, arm.body, live) for arm in node.arms
        )
        every = live.union(*befores)
        for arm, before in zip(node.arms, befores, strict=True):
            self.uses.dead[id(arm.body)] = names_of(every - before)
        return self.before(node.value, every)

    def before_lambda(
        self, node: ast.LambdaExpr, live: frozenset[Var]
    ) -> frozenset[Var]:
        scope = self.scope
        captured = frozenset(scope[n] for n in free_names(node) if n in scope)
        self.uses.moved[id(node)] = frozenset(v.name for v in captured - live)
        own = {p.name: Var(p.name) for p in node.params}
        inside = LastUses(self.uses, own).before(node.body, frozenset())
        self.uses.dead[id(node.body)] = names_of(frozenset(own.values()) - inside)
        return live | captured

    def before_operands(
        self, node: ast.BaseNode, live: frozenset[Var]
    ) -> frozenset[Var]:
        """Operands, last first. Whatever a later one uses and nothing after
        the whole does, it uses last; unless an earlier operand is the
        variable itself. That one hands it on, and the later ones only read
        it or count it: every operand is evaluated before the expression
        takes any, so the reading comes first."""
        operands = operands_of(node)
        after, handed_on = live, self.handed_on(operands, live)
        for index, operand in reversed(tuple(enumerate(operands))):
            handed = frozenset(v for v, at in handed_on.items() if at < index)
            mine = next((v for v, at in handed_on.items() if at == index), None)
            if mine is not None and mine in live:
                self.uses.last[id(operand)] = mine.name
                continue
            later = (live - after) - handed
            inner = replace(self, held=self.held | later)
            live = inner.before(operand, live | handed)
            if is_call(node) and self.lends(operand, later | handed):
                self.uses.lendable.add(id(operand))
            if self.is_variable(operand) and self.scope[operand.name] in handed:
                self.uses.also_handed.add(id(operand))
        return live

    def lends(self, operand: ast.BaseNode, later: frozenset[Var]) -> bool:
        """Whether an argument is a variable that is copied here only because
        something after the call it is passed to hands it away."""
        if not self.is_variable(operand):
            return False
        return id(operand) in self.uses.copied and self.scope[operand.name] not in later

    def is_variable(self, operand: ast.BaseNode) -> TypeIs[ast.LidExpr]:
        return isinstance(operand, ast.LidExpr) and operand.name in self.scope

    def handed_on(
        self, operands: tuple[ast.BaseNode, ...], after: frozenset[Var]
    ) -> dict[Var, int]:
        """Each variable that is itself an operand and is not used after the
        whole, to the first operand that is it."""
        first: dict[Var, int] = {}
        for index, operand in enumerate(operands):
            if isinstance(operand, ast.LidExpr) and operand.name in self.scope:
                first.setdefault(self.scope[operand.name], index)
        return {v: at for v, at in first.items() if v not in after}


def is_span(type_: t.Type) -> bool:
    return isinstance(type_, t.SpanType)


def raise_view_handed_on(loc: Loc) -> None:
    raise TypeCheckError(
        loc,
        "not-owned",
        "a `ref` span may be a Vec's or an array's values: it is read where it"
        " is, and lent on only to another `ref` parameter",
    )


def is_call(node: ast.BaseNode) -> bool:
    return isinstance(node, ast.MethodCallExpr | ast.StaticMethodCallExpr)


def names_of(variables: frozenset[Var]) -> tuple[str, ...]:
    return tuple(sorted(v.name for v in variables))


def operands_of(node: ast.BaseNode) -> tuple[ast.BaseNode, ...]:
    return tuple(
        child.value if isinstance(child, ast.RecordField) else child
        for child in subexpressions(node)
    )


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
    found: list[ast.BaseNode] = []
    for f in dataclasses.fields(node):
        value = cast(object, getattr(node, f.name))
        items = cast(
            tuple[object, ...], value if isinstance(value, tuple) else (value,)
        )
        found.extend(i for i in items if isinstance(i, ast.Expr | ast.RecordField))
    return tuple(found)


def builds_box(node: object) -> bool:
    """Whether an expression builds a box somewhere outside a closure."""
    if isinstance(node, ast.LambdaExpr) or not isinstance(node, ast.BaseNode):
        return False
    if isinstance(node, ast.UnaryExpr) and node.operator == "&":
        return True
    for f in dataclasses.fields(node):
        value = cast(object, getattr(node, f.name))
        items = cast(
            tuple[object, ...], value if isinstance(value, tuple) else (value,)
        )
        if any(builds_box(item) for item in items):
            return True
    return False


def stores_to_make(
    stores: tuple[lir.Expr, ...], known: Mapping[tuple[int, int], lir.Expr]
) -> tuple[lir.Expr, ...]:
    """The stores that fill a block, without those that would write what is
    there already, and with the one that waits on a call last when nothing
    after it does: the call is then the last thing the box waits on."""
    needed = [
        s
        for s in stores
        if not (isinstance(s, lir.Store) and known.get((s.offset, s.width)) == s.value)
    ]
    waiting = [i for i, s in enumerate(needed) if not is_trivial_store(s)]
    if waiting:
        needed.append(needed.pop(waiting[-1]))
    return tuple(needed)


def is_trivial_store(store: lir.Expr) -> bool:
    """A store of a value that takes no work to have: moving it changes
    nothing."""
    if not isinstance(store, lir.Store):
        return False
    return isinstance(store.value, lir.Local | lir.Const)


def is_stable_place(ir: lir.Expr) -> bool:
    """Whether a value is read where a variable or a constant stands: a
    parameter, a name bound in the function, a slot of the frame, or the
    module's data. Its bytes stay as they are for as long as the call runs."""
    return isinstance(ir, lir.Local | lir.Frame | lir.Const)


def let_each(held: tuple[tuple[lir.Local, lir.Expr], ...], body: lir.Expr) -> lir.Expr:
    for local, value in reversed(held):
        body = lir.Let(local.name, value, body)
    return body


def types_of(values: tuple[Typed, ...]) -> tuple[t.Type, ...]:
    return tuple(value.type for value in values)


def tag_equals(enum: lir.Expr, tag: int) -> lir.Expr:
    return lir.Builtin(
        f"(i32.eq {{0}} (i32.const {tag}))", (lir.Load(I32, enum, 0, 32),), I32
    )


#
# Pieces of lowered code, and literals
#


def all_conditions(conditions: tuple[lir.Expr | None, ...]) -> lir.Expr | None:
    present = tuple(c for c in conditions if c is not None)
    if not present:
        return None
    return reduce(
        lambda acc, c: lir.If(acc, c, lir.Const(I32, 0)), present[1:], present[0]
    )


def effects_in_turn(effects: tuple[lir.Expr, ...]) -> lir.Expr:
    """Evaluate each expression for its effects, in order. The last is the
    whole's last, so a call there is in tail position."""
    if not effects:
        return lir.Nothing()
    return effects_then_value(effects[:-1], effects[-1])


def effects_then_value(effects: tuple[lir.Expr, ...], value: lir.Expr) -> lir.Expr:
    return reduce(lambda acc, e: lir.Seq(e, acc), reversed(effects), value)


#
# Patterns
#


#
# Types from syntax
#


#
# Shared helpers
#


SPECIALIZATION_LIMIT = 512

# Nothing is stored in the first bytes of memory, so no address is 0.
NULL_BYTES = 16
# A frame starts at a multiple of this, which every alignment divides.
FRAME_ALIGN = 16
# The parameter through which a function writes a memory result, and the one
# through which a closure's code reads what it captured. No source name has `@`.
OUT = "@out"
# Where a function that writes its answer writes it.
INTO = "@into"
# What begins the name of a local that is a function's own, not a `let`'s.
OWN = "@own."
ENV = "@env"
# The emitter's function that gives up one owner of a closure's environment.
RELEASE_ENV = "@release.env"


I32 = lir.Scalar("i32")


def binding_site(name: str, loc: Loc) -> str:
    """Name a local by where it is bound, which is unique within a function."""
    return f"{name}@{loc.span.beg.line + 1}:{loc.span.beg.column + 1}"


def undefined_operator_error(operator: str, type_: t.Type, loc: Loc) -> TypeCheckError:
    return TypeCheckError(
        loc,
        "undefined-operator",
        f"operator {operator} is not defined for {t.describe(type_)}",
    )
