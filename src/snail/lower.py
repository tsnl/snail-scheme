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
from collections.abc import Mapping
from dataclasses import dataclass, field, replace
from functools import reduce
from typing import cast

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
    resolve,
    round_up,
    unique,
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
    expect,
    irrefutable,
    is_constant,
    is_literal,
    lambda_hint,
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
    """Lower everything reachable from `main` of the entry struct, in the
    first module, for addresses of the width the architecture has."""
    program = Program(Context(declare(sources), pointer_type(arch)))
    program.lower_declarations()
    module = program.context.declarations.modules[sources[0].name]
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
    main = program.context.lookup(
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
    result = (
        t.UNIT
        if returned is None
        else resolve(
            returned, program.context.method_scope(root.method, root.arguments)
        )
    )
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


#
# Derived impls
#


#
# Methods and their lookup
#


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

    context: Context
    functions: dict[str, lir.Function] = field(default_factory=dict)
    started: set[str] = field(default_factory=set)
    counts: dict[str, bool] = field(default_factory=dict)
    # The module's data: each text literal's address, and the bytes so far.
    texts: dict[bytes, int] = field(default_factory=dict)
    statics: list[lir.Data] = field(default_factory=list)
    data_end: int = field(default_factory=lambda: NULL_BYTES)
    # The functions closures name by index, in index order.
    table: dict[str, int] = field(default_factory=dict)
    pending: list[Specialization] = field(default_factory=list)
    constants: dict[t.ConstDecl, Typed] = field(default_factory=dict)
    uses: Uses = field(default_factory=lambda: Uses())

    @property
    def pointer(self) -> lir.Scalar:
        return self.context.pointer

    @property
    def word(self) -> int:
        return self.context.word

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
            self.context.method_scope(method, specialization.arguments),
            specialization.name,
            self.context.home(method, method.node),
        )

    def lower_method(
        self, node: ast.Def, types: Scope, name: str, module: t.Module
    ) -> lir.Function:
        """Check and lower a method's body in a scope of types.

        The scope says what `Self` and each type parameter are: what a
        specialization makes them, or parameters that stand for nothing when
        the method is checked where it is declared.
        """
        self_type = types["Self"]
        assert not isinstance(self_type, t.StructDecl | t.EnumDecl | t.TraitDecl)
        receiver = (("self", self_type),) if node.has_self else ()
        parameters = receiver + tuple(
            (p.name, self.context.resolve(p.type, types)) for p in node.params
        )
        result = (
            t.UNIT
            if node.return_type is None
            else self.context.resolve(node.return_type, types)
        )
        slots = Slots(self.pointer)
        taken, values = self.take_parameters(parameters, slots, node.body is None)
        returned = self.ir_type(result)
        if self.in_memory(result):
            taken, returned = (*taken, lir.Local(OUT, self.pointer)), lir.Empty()
        if node.body is None:
            return lir.Function(name, taken, returned, None, node.link_name)
        values = self.body_values(node, self_type, values)
        names = tuple(name for name, _ in parameters)
        self.trace(node.body, names, frozenset(values) - frozenset(names))
        typer, lowerer = Typer(self.context, module), Lowerer(self, name, slots)
        made = Body(typer, lowerer, types, values).returned(node.body, result)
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
        variables = {n: Var(n) for n in parameters}
        fields = dict.fromkeys(aliases, variables["self"]) if aliases else {}
        scope = {**fields, **variables}
        before = trace(body, scope, frozenset(), self.uses)
        unused = frozenset(variables.values()) - before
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
            if self.context.zero_size(type_):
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
                    handed = lir.Copy(out, value, self.context.layout(result).size)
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
                return any(self.counted(f.type) for f in self.context.fields(type_))
            case t.EnumType():
                return any(
                    self.counted(f.type)
                    for _, fields in self.context.cases(type_)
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
                return self.release_array(t.UINT8), self.read(address, 0)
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
            offsets, _ = self.context.arrange(tuple(f.type for f in fields))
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
                cases = tuple(enumerate(self.context.cases(type_)))
                for tag, (_, fields) in reversed(cases):
                    if any(self.counted(f.type) for f in fields):
                        is_case = lir.Builtin(
                            f"(i32.eq {{0}} (i32.const {tag}))",
                            (lir.Load(I32, at, 0, 32),),
                            I32,
                        )
                        body = lir.If(
                            is_case, over(fields, self.context.payload(type_)), body
                        )
            case _:
                body = over(self.context.fields(type_), 0)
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
        stride = self.context.layout(erased).stride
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
        size = 0 if self.context.zero_size(erased) else self.context.layout(erased).size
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
        stride = (
            0 if self.context.zero_size(erased) else self.context.layout(erased).stride
        )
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

    def body_values(
        self,
        node: ast.Def,
        self_type: t.Type,
        parameters: tuple[tuple[str, Typed], ...],
    ) -> dict[str, Typed]:
        """What a body's names read: in an instance method the fields of
        `self`, then the parameters."""
        values: dict[str, Typed] = {}
        if node.has_self and isinstance(self_type, t.StructType):
            receiver = parameters[0][1].ir
            for index, f in enumerate(self.context.fields(self_type)):
                get = self.get_field(self_type, index, receiver)
                values[f.name] = Typed(get, f.type)
        return {**values, **dict(parameters)}

    def apply(
        self,
        method: Builtin,
        slots: Slots,
        receiver: lir.Expr,
        arguments: tuple[lir.Expr, ...],
        site: str,
    ) -> lir.Expr:
        match method.name, method.receiver:
            case "utf8", _:
                # A text is laid out as the span of its bytes.
                return receiver
            case "concat", _:
                return self.concat(slots, receiver, arguments[0], site)
            case "len", t.ArrayType() as array:
                return lir.Seq(receiver, lir.Const(self.pointer, array.count))
            case "len", _:
                return self.read(receiver, 2)
            case "span", t.ArrayType() as array:
                return self.span(slots, receiver, array, site)
            case "span", t.BoxType(element=t.ArrayType() as array):
                return self.share(slots, receiver, array)
            case "make", t.SpanType(element=element):
                return self.make(slots, element, arguments[0], arguments[1], site)
            case "subspan", _:
                return self.subspan(slots, method.receiver, receiver, arguments, site)
            case "cast", _:
                return self.cast(slots, method.receiver, method.result, receiver)
            case _:
                raise AssertionError(method.name)

    def cast(
        self, slots: Slots, source: t.Type, target: t.Type, ir: lir.Expr
    ) -> lir.Expr:
        """The bytes of a value as a value of another type of the same size.
        A value in memory is cast where it is: nothing is mutated, so it and
        the cast can share their bytes."""
        if t.is_rigid(source) or t.is_rigid(target):
            return lir.Seq(ir, lir.Unreachable(self.ir_type(target)))
        source, to = t.erase(source), t.erase(target)
        if self.context.zero_size(source):
            return lir.Seq(ir, lir.Nothing())
        was, now = self.scalar(source), self.scalar(to)
        if was is None and now is None:
            return ir
        if was is None:
            return self.load(to, ir)
        if now is None:
            slot = slots.take(self.context.layout(to))
            return lir.Seq(self.store(source, slot, 0, ir), slot)
        assert isinstance(source, t.PrimitiveType)
        assert isinstance(to, t.PrimitiveType)
        template = builtins.reinterpret(source.name, to.name, self.pointer.valtype)
        return lir.Builtin(template, (ir,), now)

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
        type_ = self.context.resolve(node.type, module.visible)
        if not self.context.implements(type_, self.context.prelude_trait("Pod")):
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
        lowerer = Lowerer(self, name, Slots(self.pointer))
        body = Body(Typer(self.context, module), lowerer, module.visible, {})
        checked = body.checked(node.value, type_).ir
        if self.context.zero_size(type_):
            return Typed(lir.Nothing(), type_)
        if self.scalar(type_) is not None:
            return Typed(checked, type_)
        address = self.static(
            self.encode(node.value, type_), self.context.layout(type_).align
        )
        return Typed(lir.Const(self.pointer, address), type_)

    def encode(self, node: ast.Expr, type_: t.Type) -> bytes:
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
                return b"".join(self.encode(e, element) for e in elements)
            case t.RecordType(fields=fields), ast.RecordExpr(fields=written):
                values = {f.name: f.value for f in written}
                return b"".join(self.encode(values[f.name], f.type) for f in fields)
            case _:
                raise AssertionError(f"not a literal of {t.describe(type_)}")

    def lower_declarations(self) -> None:
        """Lower each declaration once, whether `main` reaches it or not, with
        its type parameters standing for nothing. What is lowered is thrown
        away: the errors are what it is for."""
        scratch = Program(self.context)
        for module in self.context.declarations.modules.values():
            for constant in module.constants.values():
                scratch.constant(constant)
        for module, node in self.context.declarations.definitions:
            scratch.lower_declaration(module, node)

    def lower_declaration(
        self, module: t.Module, node: ast.Struct | ast.Enum | ast.Trait | ast.Impl
    ) -> None:
        match node:
            case ast.Struct() | ast.Enum():
                self.context.layout(self.context.declared_type(module, node))
            case ast.Trait():
                trait = module.visible[node.name]
                assert isinstance(trait, t.TraitDecl)
                self_type = t.ParamType("Self", self.context.required(trait), None)
                self.lower_defs(node.body, module.visible, self_type, module)
            case ast.Impl():
                types = self.context.rigid(module.visible, module, node.formals)
                self_type = self.context.resolve(node.type, types)
                impl = self.context.impl_of(node)
                Typer(self.context, module).visit_impl(impl, self_type, types)
                self.lower_defs(node.def_list, types, self_type, module)

    def lower_defs(
        self,
        defs: tuple[ast.Def, ...],
        types: Scope,
        self_type: t.Type,
        module: t.Module,
    ) -> None:
        for d in defs:
            scope = self.context.rigid({**types, "Self": self_type}, module, d.formals)
            name = f"{t.describe(self_type, qualified=True)}.{d.name}"
            self.lower_method(d, scope, name, module)

    #
    # Representations
    #

    def ir_type(self, type_: t.Type) -> lir.Type:
        """What stands for a value of the type in Wasm: nothing for a type of
        size zero, a scalar for itself, and for a memory value its address."""
        if self.context.zero_size(type_):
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
        if self.context.zero_size(type_):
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
        if self.context.zero_size(type_):
            return value
        if self.scalar(type_) is None:
            return lir.Copy(
                self.add(address, offset), value, self.context.layout(type_).size
            )
        return lir.Store(address, offset, value, self.bits(type_)[0])

    def bits(self, type_: t.Type) -> tuple[lir.Width, bool]:
        """How wide a scalar is in memory, and whether reading it extends its sign."""
        erased = t.erase(type_)
        if isinstance(erased, t.BoxType) or erased == t.USIZE:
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
        align = (
            1 if self.context.zero_size(erased) else self.context.layout(erased).align
        )
        return round_up(words * self.word, align)

    def get_field(self, type_: t.Type, index: int, receiver: lir.Expr) -> lir.Expr:
        """Read a struct's or a record's field from the struct's address."""
        fields = self.context.fields(type_)
        offsets, _ = self.context.arrange(tuple(f.type for f in fields))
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
            into = slots.take(self.context.layout(result))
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
        return not self.context.zero_size(type_) and self.scalar(type_) is None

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
        slot = slots.take(self.context.layout(builtins.BYTES))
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
        size = 0 if self.context.zero_size(type_) else self.context.layout(type_).size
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
        stride = (
            0
            if self.context.zero_size(element)
            else self.context.layout(element).stride
        )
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
        slots = Slots(self.pointer)
        body = Lowerer(self, name, slots)
        # The code owns the environment it is called with, and this loop
        # only reads the closure: one more owner for each call.
        kept = lir.Call("@retain", (env,), lir.Empty())
        value = body.invoke(code, False, (Typed(index, t.USIZE),), element, "each", env)
        stored = self.store(element, at, 0, body.take(value))
        stride = (
            0
            if self.context.zero_size(element)
            else self.context.layout(element).stride
        )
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
            self.finish(loop, t.UNIT, slots),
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
        self.own(slots, t.TEXT, slot)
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

    def returned(self, node: ast.Expr, expected: t.Type | None) -> Typed:
        lowerer = self.lowerer
        entry = lowerer.dead(self.unused(node))
        mark = lowerer.mark()
        return lowerer.give(self.checked(node, expected), mark, entry)

    def checked(self, node: ast.Expr, required: t.Type | None) -> Typed:
        value = self.expr(node, required)
        if required is not None:
            expect(required, value.type, node.loc)
        return value

    def expr(self, node: ast.Expr, expected: t.Type | None = None) -> Typed:
        """An expression's value. `expected` is only a hint: a literal takes
        its type from it."""
        slots = self.lowerer.slots
        outer, slots.mark = slots.mark, len(slots.pending)
        value = self.form(node, expected)
        mark, slots.mark = slots.mark, outer
        return self.lowerer.settle(value, mark)

    def form(self, node: ast.Expr, expected: t.Type | None) -> Typed:
        match node:
            case ast.BoolExpr():
                return self.lowerer.visit_bool_expr(node)
            case ast.IntExpr() | ast.FloatExpr() | ast.UnaryExpr() if is_literal(node):
                return self.number(node, expected)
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

    def number(self, node: ast.Expr, expected: t.Type | None) -> Typed:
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
            return self.lowerer.program.constant(module.constants[name])
        raise TypeCheckError(node.loc, "missing-symbol", f"unknown name {name!r}")

    def box_expr(self, node: ast.UnaryExpr, expected: t.Type | None) -> Typed:
        operand = self.expr(node.operand, boxed_hint(expected))
        type_ = self.typer.visit_box_expr(node, operand.type)
        return self.lowerer.visit_box_expr(type_, operand)

    def unary_expr(self, node: ast.UnaryExpr) -> Typed:
        operand = self.expr(node.operand)
        operation = self.typer.visit_unary_expr(node, operand.type)
        return self.lowerer.visit_operation(operation, (operand,))

    def deref_expr(self, node: ast.DerefExpr) -> Typed:
        receiver = self.expr(node.receiver)
        self.typer.visit_deref_expr(node, receiver.type)
        return self.lowerer.deref(receiver)

    def logical_expr(self, node: ast.BinaryExpr) -> Typed:
        left, right = self.expr(node.left, t.BOOL), self.expr(node.right, t.BOOL)
        self.typer.visit_logical_expr(node, left.type, right.type)
        skipped = self.named(self.uses.skipped.get(id(node), ()))
        return self.lowerer.visit_logical_expr(node, left, right, skipped)

    def binary_expr(self, node: ast.BinaryExpr) -> Typed:
        if literal_first(node):
            right = self.expr(node.right)
            left = self.expr(node.left, right.type)
        else:
            left = self.expr(node.left)
            call = self.typer.operator_call(node, left.type)
            if call is not None:
                return self.call(left.type, left, call, t.BOOL)
            right = self.expr(node.right, left.type)
        operation = self.typer.visit_binary_expr(node, left.type, right.type)
        return self.lowerer.visit_binary_expr(node, operation, left, right)

    def conversion_expr(self, node: ast.ConversionExpr) -> Typed:
        value = self.expr(node.value)
        conversion = self.typer.visit_conversion_expr(node, value.type)
        return self.lowerer.visit_conversion_expr(conversion, value)

    def fmt_expr(self, node: ast.FmtExpr) -> Typed:
        arguments = tuple(self.expr(a) for a in node.arguments)
        displays = self.typer.visit_fmt_expr(node, types(arguments))
        return self.lowerer.visit_fmt_expr(node, displays, arguments)

    #
    # Control
    #

    def sequence_expr(self, node: ast.SequenceExpr, expected: t.Type | None) -> Typed:
        left, right = self.expr(node.left, t.UNIT), self.expr(node.right, expected)
        type_ = self.typer.visit_sequence_expr(node, left.type, right.type)
        return self.lowerer.visit_sequence_expr(type_, left, right)

    def if_expr(self, node: ast.IfExpr, expected: t.Type | None) -> Typed:
        condition = self.expr(node.condition, t.BOOL)
        consequence = self.branch(node.consequence, expected)
        alternative = self.branch(node.alternative, expected)
        type_ = self.typer.visit_if_expr(
            node,
            condition.type,
            consequence.value.type,
            alternative.value.type,
            expected,
        )
        return self.lowerer.visit_if_expr(type_, condition, consequence, alternative)

    def branch(self, node: ast.Expr, expected: t.Type | None) -> Branch:
        mark = self.lowerer.mark()
        entry = self.lowerer.dead(self.unused(node))
        return Branch(self.expr(node, expected), mark, entry)

    def let_expr(self, node: ast.LetExpr, expected: t.Type | None) -> Typed:
        lowerer = self.lowerer
        mark = lowerer.mark()
        annotation = None if node.type is None else self.resolve(node.type)
        init = self.checked(node.init, annotation)
        body, binding = self.bound(node.pattern, init, node.body)
        left = lowerer.released(mark)
        return lowerer.visit_let_expr(binding, left, body.expr(node.body, expected))

    def bound(
        self, pattern: ast.Pattern, value: Typed, body: ast.Expr
    ) -> tuple[Body, Binding]:
        """A `let`'s body with the pattern's names, and what binds them."""
        lowerer = self.lowerer
        if isinstance(pattern, ast.BindPattern):
            unused = pattern.name in self.uses.unused.get(id(body), frozenset())
            local = lowerer.variable(pattern, value.type)
            held = value.ir if unused else lowerer.hold(value)
            inner = self.bind(pattern.name, Typed(local, value.type))
            return inner, Binding(local, held, ())
        local, subject = lowerer.subject("let", pattern.loc, value)
        test = self.pattern(pattern, subject)
        self.typer.visit_let_pattern(pattern, value.type)
        inner, parts = self.bind_all(test.bindings, body)
        return inner, Binding(local, value.ir, parts)

    def match_expr(self, node: ast.MatchExpr, expected: t.Type | None) -> Typed:
        lowerer = self.lowerer
        mark = lowerer.mark()
        value = self.expr(node.value)
        local, subject = lowerer.subject("match", node.loc, value)
        left = lowerer.set_aside(mark)
        tests = tuple(self.pattern(arm.pattern, subject) for arm in node.arms)
        self.typer.visit_match_patterns(node, value.type)
        arms: list[Arm] = []
        for arm, test in zip(node.arms, tests, strict=True):
            first = arms[0].branch.value.type if arms else None
            hint = first if expected is None else expected
            arms.append(self.arm(arm, test, left, hint))
        found = tuple(arm.branch.value.type for arm in arms)
        type_ = self.typer.visit_match_expr(node, found, expected)
        return lowerer.visit_match_expr(type_, local, value, tests, tuple(arms))

    def arm(
        self,
        arm: ast.MatchArm,
        test: Test,
        left: tuple[Owned, ...],
        expected: t.Type | None,
    ) -> Arm:
        """One arm of a match. What the matched value left owned, itself
        perhaps, is released as the arm is entered, once each name the arm
        uses owns its part. What the other arms use and this one does not is
        named as it was before the pattern's names."""
        lowerer = self.lowerer
        dead = lowerer.dead(self.unused(arm.body))
        start = lowerer.restore(left)
        body, held = self.bind_all(test.bindings, arm.body)
        entry = (*dead, *lowerer.released(start))
        mark = lowerer.mark()
        return Arm(Branch(body.expr(arm.body, expected), mark, entry), held)

    #
    # Patterns
    #

    def pattern(self, pattern: ast.Pattern, subject: Typed) -> Test:
        """A pattern that tests something meets what a box holds, not the box."""
        if not irrefutable(pattern):
            subject = self.lowerer.through(subject)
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
        values = self.lowerer.parts(subject, parts)
        tests = tuple(
            self.pattern(written_pattern(f), value)
            for f, value in zip(pattern.fields, values, strict=True)
        )
        return self.lowerer.visit_fields_pattern(subject, parts, tests)

    def bind_all(
        self, bindings: tuple[tuple[ast.BindPattern, Typed], ...], body: ast.Expr
    ) -> tuple[Body, tuple[tuple[lir.Local, lir.Expr], ...]]:
        """A body with each name of a pattern bound to its part of the
        subject, and what binds them. A name the body uses owns its part, so
        the subject can be released before the body."""
        unique(tuple((b.name, b.loc) for b, _ in bindings), "binding")
        unused = self.uses.unused.get(id(body), frozenset())
        inner, held = self, list[tuple[lir.Local, lir.Expr]]()
        for b, value in bindings:
            local = self.lowerer.variable(b, value.type)
            kept = value.ir if b.name in unused else self.lowerer.hold(value)
            held.append((local, kept))
            inner = inner.bind(b.name, Typed(local, value.type))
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
        type_ = self.typer.visit_array_expr(node, types(tuple(elements)), expected)
        return self.lowerer.visit_array_expr(type_, tuple(elements))

    def record_expr(self, node: ast.RecordExpr, expected: t.Type | None) -> Typed:
        hints = record_hints(node, expected)
        values = tuple(self.expr(f.value, hints.get(f.name)) for f in node.fields)
        type_ = self.typer.visit_record_expr(node, types(values), expected)
        return self.lowerer.build(type_, node.fields, values)

    def construction_expr(
        self, node: ast.ConstructionExpr, expected: t.Type | None
    ) -> Typed:
        signature = self.typer.construction_signature(node, expected, self.scope)
        written = tuple(f.value for f in node.fields)
        values, signature = self.arguments(signature, written)
        type_ = self.typer.visit_construction_expr(node, signature, types(values))
        return self.lowerer.build(type_, node.fields, values)

    def case_expr(self, node: ast.CaseExpr, expected: t.Type | None) -> Typed:
        signature = self.typer.case_signature(node, expected, self.scope)
        written = tuple(f.value for f in node.fields)
        values, signature = self.arguments(signature, written)
        case = self.typer.visit_case_expr(node, signature, types(values))
        return self.lowerer.visit_case_expr(case, values)

    def dot_expr(self, node: ast.DotExpr) -> Typed:
        receiver = self.lowerer.through(self.expr(node.receiver))
        index = self.typer.visit_dot_expr(node, receiver.type)
        return self.lowerer.visit_dot_expr(receiver, index)

    def index_expr(self, node: ast.IndexExpr) -> Typed:
        receiver = self.lowerer.through(self.expr(node.receiver))
        index = self.expr(node.index, t.USIZE)
        element = self.typer.visit_index_expr(node, receiver.type, index.type)
        return self.lowerer.visit_index_expr(node, element, receiver, index)

    #
    # Closures and calls
    #

    def lambda_expr(self, node: ast.LambdaExpr, expected: t.Type | None) -> Typed:
        hint = lambda_hint(node, expected)
        parameters = self.typer.lambda_parameters(node, hint, self.scope)
        closure = self.lowerer.closure(node, parameters, self.values)
        inner = Body(self.typer, closure.lowerer, self.scope, closure.values)
        body = inner.returned(node.body, hint.result if hint else None)
        type_ = self.typer.visit_lambda_expr(node, parameters, body.type)
        return self.lowerer.visit_lambda_expr(node, type_, closure, body)

    def call_expr(self, node: ast.CallExpr) -> Typed:
        callee = self.expr(node.callee)
        closure = self.typer.closure_called(node, callee.type)
        arguments = tuple(
            self.expr(a, parameter)
            for a, parameter in zip(node.arguments, closure.params, strict=True)
        )
        result = self.typer.visit_call_expr(node, closure, types(arguments))
        return self.lowerer.visit_call_expr(node, result, callee, arguments)

    def method_call_expr(
        self, node: ast.MethodCallExpr, expected: t.Type | None
    ) -> Typed:
        receiver = self.expr(node.receiver)
        owner = self.typer.receiver_type(node, receiver.type)
        receiver = self.lowerer.unboxed(receiver, owner)
        return self.call(owner, receiver, node, expected)

    def static_method_call_expr(
        self, node: ast.StaticMethodCallExpr, expected: t.Type | None
    ) -> Typed:
        trait = self.typer.trait_called(node, self.scope)
        if trait is None:
            owner = resolve(node.receiver, self.scope)
            return self.call(owner, None, node, expected)
        receiver = self.expr(node.arguments[0])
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
        typer, lowerer = self.typer, self.lowerer
        callee = typer.callee(owner, node, receiver is not None, self.scope, trait)
        if isinstance(callee, Builtin):
            arguments = tuple(
                self.expr(a, parameter)
                for a, parameter in zip(node.arguments, callee.params, strict=True)
            )
            typer.visit_builtin_call(node, callee, types(arguments))
            return lowerer.visit_builtin_call(node, callee, receiver, arguments)
        signature = typer.method_signature(callee, node, expected, self.scope)
        arguments, signature = self.arguments(signature, node.arguments)
        call = typer.visit_method_call(node, callee, signature, types(arguments))
        return lowerer.visit_method_call(node, call, receiver, arguments)

    def arguments(
        self, signature: Signature, nodes: tuple[ast.Expr, ...]
    ) -> tuple[tuple[Typed, ...], Signature]:
        """Each argument in turn, hinted by what the ones before it taught."""
        values: list[Typed] = []
        for index, node in enumerate(nodes):
            values.append(self.expr(node, signature.hint(index)))
            signature = signature.learn(index, values[-1].type)
        return tuple(values), signature

    #
    # Names
    #

    @property
    def uses(self) -> Uses:
        return self.lowerer.program.uses

    def resolve(self, node: ast.Type) -> t.Type:
        return self.typer.context.resolve(node, self.scope)

    def bind(self, name: str, value: Typed) -> Body:
        return replace(self, values={**self.values, name: value})

    def named(self, names: tuple[str, ...]) -> tuple[Typed, ...]:
        return tuple(self.values[name] for name in names)

    def unused(self, node: ast.Expr) -> tuple[Typed, ...]:
        """The variables that neither a branch nor what follows it uses."""
        return self.named(self.uses.dead.get(id(node), ()))


@dataclass(frozen=True)
class Branch:
    """One of several branches: its value, where what it owns begins, and
    what it does on entry."""

    value: Typed
    mark: int
    entry: tuple[lir.Expr, ...]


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


@dataclass(frozen=True)
class Arm:
    branch: Branch
    parts: tuple[tuple[lir.Local, lir.Expr], ...]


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
        return Typed(self.program.text(node.value.encode("utf-8")), t.TEXT)

    def visit_const_parameter(self, parameter: t.ParamType) -> Typed:
        count = lir.Const(self.program.pointer, t.number(parameter))
        return Typed(count, t.USIZE)

    def visit_lid_expr(
        self, node: ast.LidExpr, value: Typed, dying: Typed | None
    ) -> Typed:
        """A variable's value where it is mentioned. `dying` is the variable
        used last there: this one, or `self` when a field of it is read by
        its name. The call then owns it as it owns a value it just made."""
        program = self.program
        if id(node) in program.uses.copied and program.counted(value.type):
            # A later operand hands the variable away: this is a copy of the
            # call's own.
            kept = program.retain(value.type, value.ir)
            return Typed(lir.Seq(kept, value.ir), value.type, self.own(value))
        if dying is None:
            return value
        owned = self.own(dying)
        return replace(value, owned=owned) if dying is value else value

    def visit_box_expr(self, type_: t.BoxType, value: Typed) -> Typed:
        """`&e`: a new box. The block is a count of 1, then the value; an
        array's length comes between the two."""
        program, context = self.program, self.context
        erased = t.erase(value.type)
        header = program.before(value.type)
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
        size = lir.Const(program.pointer, header + context.size(erased))
        made = lir.Call("@alloc", (size,), program.pointer)
        owned = program.own(self.slots, type_, box)
        return Typed(lir.Let(box.name, made, run_then(fill, box)), type_, owned)

    def deref(self, boxed: Typed) -> Typed:
        assert isinstance(boxed.type, t.BoxType)
        element = boxed.type.element
        held = self.program.load(element, boxed.ir, self.program.before(element))
        return Typed(held, element)

    def through(self, value: Typed) -> Typed:
        """A value, or what it holds if it is a box, however many boxes deep."""
        while isinstance(value.type, t.BoxType):
            value = self.deref(value)
        return value

    def unboxed(self, value: Typed, to: t.Type) -> Typed:
        while value.type != to:
            value = self.deref(value)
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
    ) -> Typed:
        """`skipped` is what only the right side uses: it is released when
        the right side does not run."""
        answer = lir.Const(I32, int(node.operator == "or"))
        short = run_then(self.dead(skipped), answer)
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
        any is handed to its `display`, which may release it."""
        program = self.program
        site = binding_site("fmt", node.loc)
        held = tuple(
            (lir.Local(f"{site}.value{i}", program.ir_type(a.type)), self.hold(a))
            for i, a in enumerate(arguments)
        )
        texts = tuple(
            self.displayed(method, Typed(local, a.type), written.loc)
            for method, a, (local, _), written in zip(
                displays, arguments, held, node.arguments, strict=True
            )
        )
        literals = tuple(piece.encode("utf-8") for piece in node.pieces)
        joined = program.join(self.slots, literals, texts, site)
        return Typed(with_bindings(held, joined), t.TEXT)

    def displayed(self, method: Method, value: Typed, loc: Loc) -> lir.Expr:
        specialization = Specialization.at(method, ())
        self.program.request(specialization)
        site = binding_site("display", loc)
        return self.invoke(specialization.name, False, (value,), t.TEXT, site).ir

    #
    # Control
    #

    def visit_sequence_expr(self, type_: t.Type, left: Typed, right: Typed) -> Typed:
        return Typed(lir.Seq(left.ir, right.ir), type_, right.owned)

    def visit_if_expr(
        self, type_: t.Type, condition: Typed, consequence: Branch, alternative: Branch
    ) -> Typed:
        (then, otherwise), owned = self.joined(type_, (consequence, alternative))
        return self.answer(lir.If(condition.ir, then, otherwise), type_, owned)

    def visit_let_expr(
        self, binding: Binding, left: tuple[lir.Expr, ...], body: Typed
    ) -> Typed:
        """`left` releases what the init left owned and no name took."""
        inside = with_bindings(binding.parts, run_then(left, body.ir))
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
        """Each arm's pattern is tested in turn; typing proved one matches."""
        ended, owned = self.joined(type_, tuple(arm.branch for arm in arms))
        chain: lir.Expr = lir.Unreachable(self.program.ir_type(type_))
        for test, arm, end in reversed(tuple(zip(tests, arms, ended, strict=True))):
            body = with_bindings(arm.parts, end)
            if test.condition is None:
                chain = body
            else:
                chain = lir.If(test.condition, body, chain)
        return self.answer(lir.Let(local.name, value.ir, chain), type_, owned)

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
        specialization = Specialization.at(test, ())
        self.program.request(specialization)
        site = binding_site("eq", pattern.loc)
        operands = tuple(
            Typed(self.hold(replace(v, owned=None)), v.type) for v in (subject, literal)
        )
        equal = self.invoke(specialization.name, False, operands, t.BOOL, site)
        return Test(equal.ir, ())

    def parts(self, subject: Typed, parts: Parts) -> tuple[Typed, ...]:
        """The fields a pattern reads, each from where the layout keeps it."""
        context, fields = self.context, parts.fields
        offsets, _ = context.arrange(tuple(f.type for f in fields))
        base = 0
        if parts.tag is not None:
            assert isinstance(parts.type, t.EnumType)
            base = context.payload(parts.type)
        return tuple(
            Typed(
                self.program.load(fields[i].type, subject.ir, base + offsets[i]),
                fields[i].type,
            )
            for i in parts.chosen
        )

    def visit_fields_pattern(
        self, subject: Typed, parts: Parts, tests: tuple[Test, ...]
    ) -> Test:
        conditions = tuple(test.condition for test in tests)
        if parts.tag is not None:
            conditions = (is_case(subject.ir, parts.tag), *conditions)
        bindings = tuple(b for test in tests for b in test.bindings)
        return Test(conjunction(conditions), bindings)

    #
    # Aggregates
    #

    def visit_array_expr(self, type_: t.ArrayType, values: tuple[Typed, ...]) -> Typed:
        program, context = self.program, self.context
        elements = tuple(map(self.take, values))
        if context.zero_size(type_):
            return Typed(run_then(elements, lir.Nothing()), type_)
        stride = context.layout(type_.element).stride
        slot = self.slots.take(context.layout(type_))
        stores = tuple(
            program.store(type_.element, slot, i * stride, e)
            for i, e in enumerate(elements)
        )
        owned = program.own(self.slots, type_, slot)
        return Typed(run_then(stores, slot), type_, owned)

    def build(
        self,
        type_: t.StructType | t.RecordType,
        fields: tuple[ast.RecordField, ...],
        values: tuple[Typed, ...],
    ) -> Typed:
        """Write the fields into a new slot, each where the layout keeps it,
        in the order the source gives them. A struct of size zero is not
        built: its fields are evaluated, in order."""
        program, context = self.program, self.context
        taken = tuple(map(self.take, values))
        if context.zero_size(type_):
            return Typed(run_then(taken, lir.Nothing()), type_)
        declared = context.fields(type_)
        offsets, layout = context.arrange(tuple(f.type for f in declared))
        places = {f.name: (f.type, offsets[i]) for i, f in enumerate(declared)}
        slot = self.slots.take(layout)
        stores = tuple(
            program.store(places[f.name][0], slot, places[f.name][1], v)
            for f, v in zip(fields, taken, strict=True)
        )
        owned = program.own(self.slots, type_, slot)
        return Typed(run_then(stores, slot), type_, owned)

    def visit_case_expr(self, case: Parts, values: tuple[Typed, ...]) -> Typed:
        """An enum's case: its tag, then each field where the case keeps it."""
        program, context, type_ = self.program, self.context, case.type
        assert isinstance(type_, t.EnumType) and case.tag is not None
        taken = tuple(map(self.take, values))
        offsets, _ = context.arrange(tuple(f.type for f in case.fields))
        payload = context.payload(type_)
        slot = self.slots.take(context.layout(type_))
        stores = (
            lir.Store(slot, 0, lir.Const(I32, case.tag), 32),
            *(
                program.store(case.fields[i].type, slot, payload + offsets[i], v)
                for i, v in zip(case.chosen, taken, strict=True)
            ),
        )
        owned = program.own(self.slots, type_, slot)
        return Typed(run_then(stores, slot), type_, owned)

    def visit_dot_expr(self, receiver: Typed, index: int) -> Typed:
        field_type = self.context.fields(receiver.type)[index].type
        got = self.program.get_field(receiver.type, index, receiver.ir)
        return Typed(got, field_type)

    def visit_index_expr(
        self, node: ast.IndexExpr, element: t.Type, receiver: Typed, index: Typed
    ) -> Typed:
        """An array's element, or a span's, with the index checked against
        the length or the count."""
        program = self.program
        site = binding_site("span", node.loc)
        at = lir.Local(site + ".index", program.pointer)
        stored = program.ir_type(element)
        if self.context.zero_size(receiver.type):
            # Nothing is stored, but the index is still checked.
            assert isinstance(receiver.type, t.ArrayType)
            inside = (
                lir.Nothing()
                if isinstance(stored, lir.Empty)
                else lir.Unreachable(stored)
            )
            outside = self.past(at, lir.Const(program.pointer, receiver.type.count))
            checked = lir.If(outside, lir.Unreachable(stored), inside)
            read = lir.Let(at.name, index.ir, checked)
            return Typed(lir.Seq(receiver.ir, read), element)
        held = lir.Local(site, program.pointer)
        count, where = self.indexed(receiver.type, held, at)
        got = program.load(element, where)
        checked = lir.If(self.past(at, count), lir.Unreachable(stored), got)
        read = lir.Let(held.name, receiver.ir, lir.Let(at.name, index.ir, checked))
        return Typed(read, element)

    def past(self, index: lir.Expr, count: lir.Expr) -> lir.Expr:
        p = self.program.pointer.valtype
        return lir.Builtin(f"({p}.ge_u {{0}} {{1}})", (index, count), I32)

    def indexed(
        self, type_: t.Type, held: lir.Local, at: lir.Local
    ) -> tuple[lir.Expr, lir.Expr]:
        """How many values an array or a span holds, and where one is."""
        program = self.program
        p = program.pointer.valtype
        assert isinstance(type_, t.ArrayType | t.SpanType)
        stride = self.context.stride(type_.element)
        if isinstance(type_, t.ArrayType):
            where = lir.Builtin(
                f"({p}.add {{0}} ({p}.mul {{1}} ({p}.const {stride})))",
                (held, at),
                program.pointer,
            )
            return lir.Const(program.pointer, type_.count), where
        # A span's elements follow its box's two words, from its offset.
        where = lir.Builtin(
            f"({p}.add ({p}.add {{0}} ({p}.const {2 * program.word}))"
            f" ({p}.mul ({p}.add {{1}} {{2}}) ({p}.const {stride})))",
            (program.read(held, 0), program.read(held, 1), at),
            program.pointer,
        )
        return program.read(held, 2), where

    #
    # Closures
    #

    def closure(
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
        captures = self.captures(node, names, values)
        slots = Slots(program.pointer)
        named = tuple(
            (p.name, type_) for p, type_ in zip(node.params, parameters, strict=True)
        )
        taken, given = program.take_parameters(named, slots, False)
        inside = {**self.captured(names, captures), **dict(given)}
        return Closure(name, Lowerer(program, name, slots), inside, taken, captures)

    def captures(
        self, node: ast.LambdaExpr, names: tuple[str, ...], values: Mapping[str, Typed]
    ) -> tuple[Typed, ...]:
        """What a closure captures. A variable used last there is the
        closure's to own from then on. A field of `self` read by its name is
        read out of `self`, which then is used last there, and is released
        once its field is captured."""
        moved = self.program.uses.moved.get(id(node), frozenset())
        captures = tuple(
            replace(values[n], owned=self.own(values[n])) if n in moved else values[n]
            for n in names
        )
        for other in sorted(moved - frozenset(names)):
            self.own(values[other])
        return captures

    def captured(
        self, names: tuple[str, ...], captures: tuple[Typed, ...]
    ) -> dict[str, Typed]:
        """What each captured name reads inside the closure's code."""
        program = self.program
        env = lir.Local(ENV, program.pointer)
        offsets, _ = self.environment(captures)
        return {
            name: Typed(program.load(c.type, env, offset), c.type)
            for name, c, offset in zip(names, captures, offsets, strict=True)
        }

    def environment(self, captures: tuple[Typed, ...]) -> tuple[tuple[int, ...], int]:
        """A closure's environment is a block: a count, a word for its glue,
        then a copy of each captured value. Where each copy is, and the size
        of the block."""
        offsets, layout = self.context.arrange(tuple(c.type for c in captures))
        header = 2 * self.program.word
        return tuple(header + offset for offset in offsets), header + layout.size

    def visit_lambda_expr(
        self, node: ast.LambdaExpr, type_: t.FnType, closure: Closure, body: Typed
    ) -> Typed:
        """The closure: its code's index in the table, then its environment."""
        program = self.program
        self.define(closure, type_.result, body)
        slot = self.slots.take(self.context.layout(type_))
        code = lir.Store(slot, 0, program.index_in_table(closure.name), 32)
        if not closure.captures:
            made = run_then((code, program.write(slot, 1, 0)), slot)
            return Typed(made, type_, program.own(self.slots, type_, slot))
        box = lir.Local(binding_site("env", node.loc), program.pointer)
        fill = self.fill(closure, box)
        _, size = self.environment(closure.captures)
        allocated = lir.Call(
            "@alloc", (lir.Const(program.pointer, size),), program.pointer
        )
        filled = run_then((*fill, code, program.write(slot, 1, box)), slot)
        owned = program.own(self.slots, type_, slot)
        return Typed(lir.Let(box.name, allocated, filled), type_, owned)

    def define(self, closure: Closure, result: t.Type, body: Typed) -> None:
        """A closure's code. It owns the environment it is called with, as
        any parameter, and releases it last."""
        program, slots = self.program, closure.lowerer.slots
        env = lir.Local(ENV, program.pointer)
        taken, returned = (env, *closure.taken), program.ir_type(result)
        if program.in_memory(result):
            taken, returned = (*taken, lir.Local(OUT, program.pointer)), lir.Empty()
        slots.cleanup.append(lir.Call(RELEASE_ENV, (env,), lir.Empty()))
        finished = program.finish(body.ir, result, slots)
        program.functions[closure.name] = lir.Function(
            closure.name, taken, returned, finished, frame=slots.frame
        )

    def fill(self, closure: Closure, box: lir.Local) -> tuple[lir.Expr, ...]:
        """Write a new environment: a count of 1, its glue, the captures."""
        program = self.program
        offsets, _ = self.environment(closure.captures)
        glue = program.index_in_table(self.glue(closure))
        return (
            program.write(box, 0, 1),
            lir.Store(box, program.word, glue, 32),
            *(
                program.store(c.type, box, offset, self.take(c))
                for c, offset in zip(closure.captures, offsets, strict=True)
            ),
        )

    def glue(self, closure: Closure) -> str:
        """The function that frees an environment when its last owner goes,
        and drops each capture. The block is freed first, as a box is."""
        program = self.program
        name = closure.name + ".env"
        env = lir.Local(ENV, program.pointer)
        offsets, size = self.environment(closure.captures)
        freed = lir.Call("@free", (env, lir.Const(program.pointer, size)), lir.Empty())
        drops = tuple(
            program.drop(c.type, program.add(env, offset))
            for c, offset in zip(closure.captures, offsets, strict=True)
        )
        body = in_turn((freed, *drops))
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
        closure = self.take(callee)
        given = tuple(Typed(self.hold(a), a.type) for a in arguments)
        env = program.read(held, 1)
        code = lir.Load(I32, held, 0, 32)
        call = self.invoke(code, False, given, result, site, env, mark)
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
        site = binding_site(node.method, node.loc)
        mark = self.mark()
        on = receiver.ir if receiver is not None else lir.Nothing()
        given = tuple(a.ir for a in arguments)
        made = self.program.apply(method, self.slots, on, given, site)
        # What the method made, if anything, is this call's to own.
        new = self.slots.pending[mark:]
        return Typed(made, method.result, new[-1] if new else None)

    def visit_method_call(
        self,
        node: ast.MethodCallExpr | ast.StaticMethodCallExpr,
        call: Call,
        receiver: Typed | None,
        arguments: tuple[Typed, ...],
    ) -> Typed:
        specialization = Specialization.at(call.method, call.type_arguments)
        self.program.request(specialization)
        extern = call.method.node.link_name is not None
        site = binding_site(node.method, node.loc)
        given = ((receiver,) if receiver else ()) + arguments
        if not extern:
            # The callee owns what it is passed.
            given = tuple(Typed(self.hold(a), a.type) for a in given)
        mark = self.slots.mark
        return self.invoke(
            specialization.name, extern, given, call.result, site, None, mark
        )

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
            into = self.slots.take(program.context.layout(result))
            owned = program.own(self.slots, result, into)
        type_ = program.ir_type(result)
        homes: list[lir.Home] = []
        room = 0
        for index, argument in enumerate(arguments):
            if program.in_memory(argument.type) and not extern:
                layout = program.context.layout(argument.type)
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
    # Ownership
    #

    def mark(self) -> int:
        return len(self.slots.pending)

    def own(self, value: Typed) -> Owned | None:
        return self.program.own(self.slots, value.type, value.ir)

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
        layout = self.context.layout(value.type)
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

    def variable(self, pattern: ast.BindPattern, type_: t.Type) -> lir.Local:
        """The local a name is bound to: one of the function's own when its
        value is ever released, which can come after the binding's scope."""
        program = self.program
        if program.counted(type_) or program.in_memory(type_):
            return self.slots.local(program.ir_type(type_))
        return lir.Local(
            binding_site(pattern.name, pattern.loc), program.ir_type(type_)
        )

    def released(self, mark: int) -> tuple[lir.Expr, ...]:
        """The release of everything this call has come to own since a mark
        and handed to nobody."""
        return self.releases(self.set_aside(mark))

    def set_aside(self, mark: int) -> tuple[Owned, ...]:
        pending = self.slots.pending
        rest = tuple(pending[mark:])
        del pending[mark:]
        return rest

    def restore(self, owned: tuple[Owned, ...]) -> int:
        """Own again what was set aside; the mark it then starts at."""
        mark = self.mark()
        self.slots.pending.extend(owned)
        return mark

    def releases(self, owned: tuple[Owned, ...]) -> tuple[lir.Expr, ...]:
        made = (self.program.release(o) for o in owned)
        return tuple(r for r in made if not isinstance(r, lir.Nothing))

    def dead(self, values: tuple[Typed, ...]) -> tuple[lir.Expr, ...]:
        """The release of variables that are used no more."""
        return self.releases(tuple(Owned(v.ir, v.type) for v in values))

    def then(
        self, ir: lir.Expr, type_: t.Type, effects: tuple[lir.Expr, ...]
    ) -> lir.Expr:
        """A value, then some effects: the value is worked out first."""
        if not effects:
            return ir
        if self.context.zero_size(type_):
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

    def give(self, value: Typed, mark: int, entry: tuple[lir.Expr, ...]) -> Typed:
        """A body's value for its caller to own. `entry` releases the
        parameters the body never uses; what the body left owned is released
        after."""
        taken = self.take(value)
        ir = self.then(taken, value.type, self.released(mark))
        return Typed(run_then(entry, ir), value.type)

    def joined(
        self, type_: t.Type, branches: tuple[Branch, ...]
    ) -> tuple[tuple[lir.Expr, ...], Owned | None]:
        """End branches alike, so that their one value is owned or not
        whichever ran. When any of them owns its value, or owns something
        else still, each hands its value over for the call to own, and
        releases the rest inside itself. The last is given as the local the
        value is then bound to; `answer` binds it."""
        if self.mark() == branches[0].mark:
            return tuple(run_then(b.entry, b.value.ir) for b in branches), None
        ended: list[lir.Expr] = []
        for branch in reversed(branches):
            held = self.hold(branch.value)
            kept = self.then(held, type_, self.released(branch.mark))
            ended.append(run_then(branch.entry, kept))
        place = self.slots.local(self.program.ir_type(type_))
        owned = self.program.own(self.slots, type_, place)
        return tuple(reversed(ended)), owned

    def answer(self, ir: lir.Expr, type_: t.Type, owned: Owned | None) -> Typed:
        """The value of joined branches: bound where `joined` said, when the
        call owns it."""
        if owned is None:
            return Typed(ir, type_)
        assert isinstance(owned.place, lir.Local)
        return Typed(lir.Let(owned.place.name, ir, owned.place), type_, owned)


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


def with_bindings(
    held: tuple[tuple[lir.Local, lir.Expr], ...], body: lir.Expr
) -> lir.Expr:
    for local, value in reversed(held):
        body = lir.Let(local.name, value, body)
    return body


def types(values: tuple[Typed, ...]) -> tuple[t.Type, ...]:
    return tuple(value.type for value in values)


def is_case(enum: lir.Expr, tag: int) -> lir.Expr:
    return lir.Builtin(
        f"(i32.eq {{0}} (i32.const {tag}))", (lir.Load(I32, enum, 0, 32),), I32
    )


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
# What begins the name of a local that is a function's own, not a `let`'s.
OWN = "@own."
ENV = "@env"
# The emitter's function that gives up one owner of a closure's environment.
RELEASE_ENV = "@release.env"


I32 = lir.Scalar("i32")


def binding_site(name: str, loc: Loc) -> str:
    """Name a local by where it is bound, which is unique within a function."""
    return f"{name}@{loc.span.beg.line + 1}:{loc.span.beg.column + 1}"


def undefined(operator: str, type_: t.Type, loc: Loc) -> TypeCheckError:
    return TypeCheckError(
        loc,
        "undefined-operator",
        f"operator {operator} is not defined for {t.describe(type_)}",
    )
