"""Reachability-based monomorphization into immutable, typed SSA blocks."""

import re
from dataclasses import dataclass, field
from functools import reduce
from hashlib import sha256

from . import ast, lir, typer
from . import types as t
from .excepts import UserError
from .source import Loc

__all__ = ["lower"]


#
# Public API
#


def lower(program: typer.Program, entry_class: str) -> lir.Module:
    loc = program.files[0].loc
    definition = program.context.lookup(entry_class, loc)
    owner = definition.scheme.body
    if not isinstance(owner, t.ClassType) or owner.is_interface or owner.arguments:
        raise UserError(loc, "entry point must be a non-generic class")
    method = typer.find_method(owner, "main", program.context, loc)
    signature = method.scheme.body
    assert isinstance(signature, t.MethodType)
    if method.has_self or method.scheme.formals or signature.arguments:
        raise UserError(
            method.loc, "entry main must be static, non-generic, and take no arguments"
        )
    request = Request(owner, "main", (), signature)
    functions = compile_requests(program, (request,), ())
    source_types = tuple(type_ for f in functions for type_ in f.source_types)
    layouts = reduce(lambda acc, typ: add_layout(typ, program, acc), source_types, ())
    return lir.Module(tuple(f.function for f in functions), layouts, request.name, loc)


#
# lir.Function specialization worklist
#


@dataclass(frozen=True)
class Request:
    owner: t.ClassType
    method: str
    arguments: tuple[t.Type, ...]
    signature: t.MethodType

    @property
    def name(self) -> str:
        return symbol(
            self.owner.name
            + "."
            + self.method
            + ":"
            + t.describe(self.owner)
            + ":"
            + t.describe(self.signature)
        )


@dataclass(frozen=True)
class Compiled:
    function: lir.Function
    source_types: tuple[t.Type, ...]


def compile_requests(
    program: typer.Program,
    pending: tuple[Request, ...],
    compiled: tuple[Compiled, ...],
) -> tuple[Compiled, ...]:
    if not pending:
        return compiled
    request, rest = pending[0], pending[1:]
    if any(f.function.name == request.name for f in compiled):
        return compile_requests(program, rest, compiled)
    if len(compiled) >= 512:
        raise UserError(
            program.files[0].loc, "monomorphization exceeded 512 specializations"
        )
    result, requests = compile_function(program, request)
    return compile_requests(program, rest + requests, (*compiled, result))


def compile_function(
    program: typer.Program,
    request: Request,
) -> tuple[Compiled, tuple[Request, ...]]:
    definition = program.context.lookup(request.owner.name, program.files[0].loc)
    body = definition.scheme.body
    assert isinstance(body, t.ClassType)
    method = next(m for m in body.methods if m.name == request.method)
    checked = next(
        m
        for m in program.methods
        if m.owner == request.owner.name and m.definition.name == request.method
    )
    node = checked.definition
    pairs = tuple(
        zip(definition.scheme.formals, request.owner.arguments, strict=True)
    ) + tuple(zip(method.scheme.formals, request.arguments, strict=True))
    sub = t.Substitution(pairs)
    context = program.context
    formals = tuple(
        typer.mono(node.loc, name, typ, "typevar")
        for name, typ in zip(
            (*definition.type_parameters, *node.formals),
            tuple(v for _, v in pairs),
            strict=True,
        )
    )
    self_types = (request.owner,) if node.has_self else ()
    source_types = self_types + request.signature.arguments
    names = (("self",) if node.has_self else ()) + tuple(p.name for p in node.params)
    parameters = tuple(
        lir.Value("arg" + str(i), ir_type(typ)) for i, typ in enumerate(source_types)
    )
    bindings = tuple(
        Binding(name, value, typ)
        for name, value, typ in zip(names, parameters, source_types, strict=True)
    )
    local = t.Context(
        formals + tuple(typer.mono(node.loc, b.name, b.type) for b in bindings), context
    )
    builder = Builder(program, Environment(local, bindings))
    builder.state.source_types.extend((*source_types, request.signature.result))
    if node.has_self:
        fields, _ = typer.members(request.owner, context, node.loc)
        for index, field in enumerate(fields):
            value = builder.emit(field.type, "get", (parameters[0],), index)
            builder.environment = builder.environment.bind(
                field.name, value, field.type, node.loc
            )
    for binding in bindings:
        assert binding.value is not None
        builder.environment = builder.environment.bind(
            binding.name, binding.value, binding.type, node.loc
        )
    if node.link_name is not None:
        function = lir.Function(
            request.name,
            parameters,
            ir_type(request.signature.result),
            (),
            node.link_name,
        )
        return Compiled(function, tuple(builder.finish().source_types)), ()
    if node.body is None:
        raise UserError(node.loc, "cannot emit a method without a body")
    # Resolve the signature before lowering; formal variables are already concrete.
    value = builder.visit_expr(node.body, sub.rewrite(request.signature.result))
    builder.end_block(lir.Return(value))
    state = builder.finish()
    function = lir.Function(
        request.name, parameters, ir_type(request.signature.result), tuple(state.blocks)
    )
    return Compiled(function, tuple(state.source_types)), tuple(state.requests)


#
# Mutable block builder and expression visitor
#


@dataclass(frozen=True)
class Binding:
    name: str
    value: lir.Value | None
    type: t.Type
    expression: ast.Expr | None = None
    environment: Environment | None = None


@dataclass
class State:
    blocks: list[lir.Block] = field(default_factory=list)
    label: str = "entry"
    parameters: tuple[lir.Value, ...] = ()
    instructions: list[lir.Instruction] = field(default_factory=list)
    counter: int = 0
    requests: list[Request] = field(default_factory=list)
    source_types: list[t.Type] = field(default_factory=list)


@dataclass
class Builder:
    program: typer.Program
    environment: Environment
    state: State = field(default_factory=State)

    def finish(self) -> State:
        return self.state

    def visit_expr(
        self,
        node: ast.Expr,
        expected: t.Type | None = None,
    ) -> lir.Value:
        match node:
            case ast.BoolExpr():
                return self.emit(
                    t.PrimitiveType(name="Bool"), "const", immediate=int(node.value)
                )
            case ast.IntExpr():
                return self.emit(
                    t.PrimitiveType(name="Int32"), "const", immediate=node.value
                )
            case ast.FloatExpr():
                return self.emit(
                    t.PrimitiveType(name="Float64"), "const", immediate=node.value
                )
            case ast.StringExpr():
                return self.visit_string_expr(node)
            case ast.LidExpr():
                binding = next(
                    b for b in self.environment.bindings if b.name == node.name
                )
                if binding.value is not None:
                    return binding.value
                assert (
                    binding.expression is not None and binding.environment is not None
                )
                return self.visit_in(binding.expression, binding.environment, expected)
            case ast.ParenExpr():
                return (
                    self.visit_expr(node.value, expected)
                    if node.value
                    else self.emit(t.PrimitiveType(name="Unit"), "const", immediate=0)
                )
            case ast.LetExpr():
                annotation = (
                    typer.TypeVisitor(self.environment.context).visit(node.bind.type)
                    if node.bind.type
                    else None
                )
                type_ = self.infer(node.init, annotation)
                if type_.free_vars():
                    if not constant_value(node.init):
                        raise UserError(
                            node.init.loc,
                            "polymorphic computed values need a concrete annotation before emission",
                        )
                    definition = t.Definition(
                        node.bind.loc,
                        node.bind.name,
                        typer.generalize(type_, self.environment.context),
                    )
                    binding = Binding(
                        node.bind.name, None, type_, node.init, self.environment
                    )
                    environment = Environment(
                        t.Context((definition,), self.environment.context),
                        (binding, *self.environment.bindings),
                    )
                    return self.visit_in(node.body, environment, expected)
                value = self.visit_expr(node.init, annotation)
                environment = self.environment.bind(
                    node.bind.name, value, type_, node.bind.loc
                )
                return self.visit_in(node.body, environment, expected)
            case ast.SequenceExpr():
                _ = self.visit_expr(node.left)
                return self.visit_expr(node.right, expected)
            case ast.IfExpr():
                return self.visit_if_expr(node, expected)
            case ast.BinaryExpr():
                return self.visit_binary_expr(node)
            case ast.UnaryExpr():
                value = self.visit_expr(node.operand)
                return self.emit(self.infer(node), "unary", (value,), node.operator)
            case ast.ArrayExpr():
                type_ = self.infer(node, expected)
                assert isinstance(type_, t.ArrayType)
                values = self.visit_many(
                    node.elements, (type_.element,) * len(node.elements)
                )
                return self.emit(type_, "array", values)
            case ast.RecordExpr() | ast.ConstructionExpr():
                return self.visit_record_expr(node, expected)
            case ast.DotExpr():
                receiver = self.visit_expr(node.receiver)
                type_ = self.infer(node.receiver)
                fields, _ = typer.members(type_, self.environment.context, node.loc)
                fields = ordered_fields(type_, fields)
                index = next(i for i, f in enumerate(fields) if f.name == node.member)
                return self.emit(fields[index].type, "get", (receiver,), index)
            case ast.IndexExpr():
                values = self.visit_many((node.receiver, node.index))
                return self.emit(self.infer(node), "index", values)
            case ast.MethodCallExpr() | ast.StaticMethodCallExpr():
                return self.visit_call(node, expected)
            case _:
                raise NotImplementedError()

    def visit_string_expr(self, node: ast.StringExpr) -> lir.Value:
        values = tuple(
            self.emit(t.PrimitiveType(name="UInt8"), "const", immediate=byte)
            for byte in node.value.encode("utf-8")
        )
        return self.emit(t.PrimitiveType(name="Text"), "array", values)

    def visit_record_expr(
        self,
        node: ast.RecordExpr | ast.ConstructionExpr,
        expected: t.Type | None,
    ) -> lir.Value:
        type_ = self.infer(node, expected)
        fields, _ = typer.members(type_, self.environment.context, node.loc)
        fields = ordered_fields(type_, fields)
        # Evaluate in source order, then put operands in layout order.
        wanted = tuple(
            next(f.type for f in fields if f.name == n.name) for n in node.fields
        )
        values = self.visit_many(tuple(f.value for f in node.fields), wanted)
        operands = tuple(
            values[next(i for i, n in enumerate(node.fields) if n.name == f.name)]
            for f in fields
        )
        return self.emit(type_, "record", operands)

    def visit_binary_expr(
        self,
        node: ast.BinaryExpr,
    ) -> lir.Value:
        if node.operator in ("&&", "||"):
            boolean = t.PrimitiveType(name="Bool")
            left = self.visit_expr(node.left)
            condition = self.emit(boolean, "unary", (left,), "truth")
            suffix = str(self.state.counter)
            evaluate, skip, join = "eval" + suffix, "skip" + suffix, "join" + suffix
            yes, no = (evaluate, skip) if node.operator == "&&" else (skip, evaluate)
            self.end_block(lir.Branch(condition, yes, no))
            self.begin(evaluate, advance=1)
            right = self.visit_expr(node.right)
            result = self.emit(boolean, "unary", (right,), "truth")
            self.end_block(lir.Jump(join, (result,)))
            self.begin(skip)
            result = self.emit(boolean, "const", immediate=int(node.operator == "||"))
            self.end_block(lir.Jump(join, (result,)))
            value = lir.Value("v" + str(self.state.counter), lir.Scalar("Bool"))
            self.begin(join, (value,), advance=1)
            return value
        values = self.visit_many((node.left, node.right))
        return self.emit(self.infer(node), "binary", values, node.operator)

    def visit_if_expr(
        self,
        node: ast.IfExpr,
        expected: t.Type | None,
    ) -> lir.Value:
        result_type = self.infer(node, expected)
        yes_environment = self.environment
        cast_value: lir.Value | None = None
        cast_type: t.Type | None = None
        if isinstance(node.condition, ast.ExprCondition):
            condition = self.visit_expr(node.condition.expr_condition)
        else:
            assert isinstance(node.condition, ast.CastCondition)
            binding = node.condition.cast_condition
            cast_type = typer.TypeVisitor(self.environment.context).visit(binding.type)
            cast_value = self.visit_expr(binding.value)
            condition = self.emit(
                t.PrimitiveType(name="Bool"),
                "test",
                (cast_value,),
                type_name(cast_type),
            )
            self.state.source_types.append(cast_type)
        suffix = str(self.state.counter)
        yes, no, join = "yes" + suffix, "no" + suffix, "join" + suffix
        self.end_block(lir.Branch(condition, yes, no))
        self.begin(yes, advance=1)
        if isinstance(node.condition, ast.CastCondition):
            assert cast_value is not None and cast_type is not None
            narrowed = self.emit(cast_type, "cast", (cast_value,))
            yes_environment = self.environment.bind(
                node.condition.cast_condition.name, narrowed, cast_type, node.loc
            )
        left = self.visit_in(node.consequence, yes_environment, result_type)
        self.end_block(lir.Jump(join, (left,)))
        self.begin(no)
        right = self.visit_expr(node.alternative, result_type)
        self.end_block(lir.Jump(join, (right,)))
        value = lir.Value("v" + str(self.state.counter), ir_type(result_type))
        self.state.source_types.append(result_type)
        self.begin(join, (value,), advance=1)
        return value

    def visit_call(
        self,
        node: ast.MethodCallExpr | ast.StaticMethodCallExpr,
        expected: t.Type | None,
    ) -> lir.Value:
        if isinstance(node, ast.StaticMethodCallExpr):
            receiver_type = typer.TypeVisitor(self.environment.context).visit(
                node.receiver
            )
            receiver_values: tuple[lir.Value, ...] = ()
        else:
            receiver_type = self.infer(node.receiver)
            receiver = self.visit_expr(node.receiver)
            receiver_values = (receiver,)
            if (
                isinstance(receiver_type, t.PrimitiveType)
                and receiver_type.name == "Text"
                and node.method == "utf8"
            ):
                return self.emit(
                    t.ArrayType(element=t.PrimitiveType(name="UInt8")),
                    "identity",
                    receiver_values,
                )
        method = typer.find_method(
            receiver_type, node.method, self.environment.context, node.loc
        )
        explicit = (
            tuple(
                typer.TypeVisitor(self.environment.context).visit(a)
                for a in node.type_arguments
            )
            if node.type_arguments
            else None
        )
        signature = method.scheme.instantiate(explicit, loc=node.loc)
        assert isinstance(signature, t.MethodType)
        actual = tuple(self.infer(a) for a in node.arguments)
        sub = typer.unify(
            t.MethodType(arguments=actual, result=self.infer(node, expected)),
            signature,
            node.loc,
        )
        signature = sub.rewrite(signature)
        assert isinstance(signature, t.MethodType)
        receiver_type = sub.rewrite(receiver_type)
        if not isinstance(receiver_type, t.ClassType):
            raise UserError(
                node.loc, "only class methods and Text.utf8 are implemented"
            )
        owner, original = method_owner(
            receiver_type, node.method, self.program, node.loc
        )
        original_signature = original.scheme.body
        assert isinstance(original_signature, t.MethodType)
        # Match rigid declaration formals structurally to the concrete call signature.
        formals = tuple(
            match_formal(v, original_signature, signature, node.loc)
            for v in original.scheme.formals
        )
        request = Request(owner, node.method, formals, signature)
        values = self.visit_many(node.arguments, signature.arguments)
        if receiver_values and type_name(owner) != type_name(receiver_type):
            fields, _ = typer.members(owner, self.environment.context, node.loc)
            receiver_fields, _ = typer.members(
                receiver_type, self.environment.context, node.loc
            )
            extracted: tuple[lir.Value, ...] = ()
            for field in fields:
                index = next(
                    i for i, f in enumerate(receiver_fields) if f.name == field.name
                )
                value = self.emit(field.type, "get", receiver_values, index)
                extracted = (*extracted, value)
            receiver = self.emit(owner, "record", extracted)
            receiver_values = (receiver,)
        self.state.requests.append(request)
        return self.emit(
            signature.result, "call", receiver_values + values, request.name
        )

    def visit_many(
        self, nodes: tuple[ast.Expr, ...], expected: tuple[t.Type, ...] = ()
    ) -> tuple[lir.Value, ...]:
        return tuple(
            self.visit_expr(node, expected[index] if expected else None)
            for index, node in enumerate(nodes)
        )

    def visit_in(
        self, node: ast.Expr, environment: Environment, expected: t.Type | None = None
    ) -> lir.Value:
        previous = self.environment
        self.environment = environment
        try:
            return self.visit_expr(node, expected)
        finally:
            self.environment = previous

    def infer(self, node: ast.Expr, expected: t.Type | None = None) -> t.Type:
        type_, sub = typer.ExprVisitor(self.environment.context).visit_expr(node)
        type_ = sub.rewrite(type_)
        return (
            typer.unify(type_, expected, node.loc).rewrite(type_)
            if expected is not None
            else type_
        )

    def emit(
        self,
        type_: t.Type,
        opcode: lir.Opcode,
        operands: tuple[lir.Value, ...] = (),
        immediate: str | int | float = "",
    ) -> lir.Value:
        value = lir.Value("v" + str(self.state.counter), ir_type(type_))
        self.state.counter += 1
        self.state.instructions.append(
            lir.Instruction(value, opcode, operands, immediate)
        )
        self.state.source_types.append(type_)
        return value

    def end_block(self, terminator: lir.Return | lir.Jump | lir.Branch) -> None:
        self.state.blocks.append(
            lir.Block(
                self.state.label,
                self.state.parameters,
                tuple(self.state.instructions),
                terminator,
            )
        )
        self.state.instructions.clear()
        self.state.parameters = ()

    def begin(
        self,
        label: str,
        parameters: tuple[lir.Value, ...] = (),
        advance: int = 0,
    ) -> None:
        self.state.label = label
        self.state.parameters = parameters
        self.state.counter += advance


@dataclass(frozen=True)
class Environment:
    context: t.Context
    bindings: tuple[Binding, ...]

    def bind(self, name: str, value: lir.Value, type_: t.Type, loc: Loc) -> Environment:
        return Environment(
            t.Context((typer.mono(loc, name, type_),), self.context),
            (Binding(name, value, type_), *self.bindings),
        )


#
# Concrete layouts and signature matching
#


def constant_value(node: ast.Expr) -> bool:
    if isinstance(node, ast.IntExpr | ast.FloatExpr | ast.BoolExpr | ast.StringExpr):
        return True
    if isinstance(node, ast.ParenExpr):
        return node.value is None or constant_value(node.value)
    if isinstance(node, ast.ArrayExpr):
        return all(map(constant_value, node.elements))
    if isinstance(node, ast.RecordExpr | ast.ConstructionExpr):
        return all(constant_value(field.value) for field in node.fields)
    return False


def add_layout(
    type_: t.Type,
    program: typer.Program,
    layouts: tuple[lir.Layout, ...],
) -> tuple[lir.Layout, ...]:
    lowered = ir_type(type_)
    if isinstance(lowered, lir.Scalar) or any(
        layout_.name == lowered.name for layout_ in layouts
    ):
        return layouts
    if isinstance(type_, t.PrimitiveType):
        fields = (t.PrimitiveType(name="UInt8"),)
        array = True
    elif isinstance(type_, t.ArrayType):
        fields, array = (type_.element,), True
    else:
        members, _ = typer.members(type_, program.context, program.files[0].loc)
        fields = tuple(f.type for f in ordered_fields(type_, members))
        array = False
    layout = lir.Layout(
        lowered.name,
        tuple(map(ir_type, fields)),
        array,
        1 + sum(layout.tag != 0 for layout in layouts)
        if isinstance(type_, t.ClassType)
        else 0,
    )
    return reduce(
        lambda acc, typ: add_layout(typ, program, acc), fields, (*layouts, layout)
    )


def ir_type(type_: t.Type) -> lir.Type:
    if isinstance(type_, t.PrimitiveType) and type_.name != "Text":
        return lir.Scalar(type_.name)
    if isinstance(type_, t.VarType):
        raise UserError(
            type_.loc, "cannot emit an unresolved type; add a type annotation"
        )
    return lir.Ref(type_name(type_))


def type_name(type_: t.Type) -> str:
    if isinstance(type_, t.PrimitiveType) and type_.name == "Text":
        return type_name(t.ArrayType(element=t.PrimitiveType(name="UInt8")))
    return symbol(type_key(type_))


def type_key(type_: t.Type) -> str:
    match type_:
        case t.ClassType():
            return type_.name + "<" + ",".join(map(type_key, type_.arguments)) + ">"
        case t.RecordType():
            return (
                "{"
                + ",".join(
                    f.name + ":" + type_key(f.type)
                    for f in sorted(type_.fields, key=lambda f: f.name)
                )
                + "}"
            )
        case t.ArrayType():
            return "Array(" + type_key(type_.element) + ")"
        case t.PrimitiveType():
            return type_.name
        case t.VarType():
            raise UserError(
                type_.loc, "cannot emit an unresolved type; add a type annotation"
            )
        case _:
            raise NotImplementedError()


def symbol(text: str) -> str:
    label = re.sub(r"[^a-zA-Z0-9_]", "_", text)[:48]
    return label + "_" + sha256(text.encode()).hexdigest()[:20]


def ordered_fields(type_: t.Type, fields: tuple[t.Field, ...]) -> tuple[t.Field, ...]:
    return (
        tuple(sorted(fields, key=lambda f: f.name))
        if isinstance(type_, t.RecordType)
        else fields
    )


def method_owner(
    owner: t.ClassType,
    name: str,
    program: typer.Program,
    loc: Loc,
) -> tuple[t.ClassType, t.Method]:
    body = typer.class_body(owner, program.context, loc)
    method = next((m for m in body.methods if m.name == name), None)
    if method is not None:
        return owner, method
    for parent in body.parents:
        assert isinstance(parent, t.ClassType)
        if any(m.name == name for m in typer.members(parent, program.context, loc)[1]):
            return method_owner(parent, name, program, loc)
    raise NotImplementedError()


def match_formal(
    variable: t.VarType,
    pattern: t.Type,
    actual: t.Type,
    loc: Loc,
) -> t.Type:
    if pattern == variable:
        return actual
    pairs: tuple[tuple[t.Type, t.Type], ...]
    match pattern, actual:
        case t.MethodType(), t.MethodType():
            pairs = tuple(
                zip(
                    (*pattern.arguments, pattern.result),
                    (*actual.arguments, actual.result),
                    strict=True,
                )
            )
        case t.ClassType(), t.ClassType():
            pairs = tuple(zip(pattern.arguments, actual.arguments, strict=True))
        case t.ArrayType(), t.ArrayType():
            pairs = ((pattern.element, actual.element),)
        case t.RecordType(), t.RecordType():
            pairs = tuple(
                (f.type, next(a.type for a in actual.fields if a.name == f.name))
                for f in pattern.fields
            )
        case _:
            pairs = ()
    for left, right in pairs:
        if variable in left.free_vars():
            return match_formal(variable, left, right, loc)
    raise UserError(loc, "cannot infer a formal type argument")
