"""Three immutable passes: names, signatures, then expression inference."""

from dataclasses import dataclass, replace
from functools import reduce

from . import ast
from . import types as t
from .excepts import TypeCheckError
from .source import Loc
from .types import Context, Definition, DefinitionKind

__all__ = [
    "CheckedMethod",
    "Declaration",
    "DeclarationPass",
    "ExprResult",
    "ExprVisitor",
    "ManyResult",
    "MethodPass",
    "MethodResult",
    "Program",
    "SignaturePass",
    "TypeCheckError",
    "TypeVisitor",
    "check",
]


#
# Public API
#


@dataclass(frozen=True)
class Program:
    files: tuple[ast.File, ...]
    context: Context
    substitution: t.Substitution
    methods: tuple[CheckedMethod, ...]


def check(files: tuple[ast.File, ...]) -> Program:
    declarations = tuple(d for file in files for d in file.definitions)
    names = reduce(
        lambda context, file: DeclarationPass().visit_file(file, context),
        files,
        Context(),
    )

    signatures = reduce(
        lambda sub, node: t.Substitution.compose(
            SignaturePass().visit(node, names), sub
        ),
        declarations,
        t.Substitution(),
    )
    context = SignaturePass().resolve(names, signatures)
    # Validate inheritance even when a declaration has no method bodies.
    for definition in context.definitions:
        members(definition.scheme.body, context, definition.loc)

    def method_step(state: MethodResult, node: Declaration) -> MethodResult:
        sub, methods = state
        more, checked = MethodPass().visit(node, context.rewrite(sub))
        return t.Substitution.compose(more, sub), methods + checked

    inferred, methods = reduce(method_step, declarations, (t.Substitution(), ()))

    def rewrite_method(method: CheckedMethod) -> CheckedMethod:
        signature = inferred.rewrite(method.signature)
        assert isinstance(signature, t.MethodType)
        return replace(method, signature=signature)

    final_context = context.rewrite(inferred)
    for definition in final_context.definitions:
        if any(v.is_strong for v in definition.scheme.free_vars()):
            raise TypeCheckError(
                definition.loc,
                "a formal type variable escapes its declaration; annotate the polymorphic callee",
            )
    return Program(
        files,
        final_context,
        t.Substitution.compose(inferred, signatures),
        tuple(map(rewrite_method, methods)),
    )


@dataclass(frozen=True)
class CheckedMethod:
    owner: str
    definition: ast.Def
    signature: t.MethodType


type Declaration = ast.Class | ast.Interface


type ExprResult = tuple[t.Type, t.Substitution]


type MethodResult = tuple[t.Substitution, tuple[CheckedMethod, ...]]


type ManyResult = tuple[tuple[t.Type, ...], t.Substitution]


#
# Pass one: declaration names and free placeholders
#


@dataclass(frozen=True)
class DeclarationPass:
    def visit_file(self, node: ast.File, context: Context) -> Context:
        return reduce(self.visit_definition, node.definitions, context)

    def visit_definition(self, context: Context, node: ast.BaseNode) -> Context:
        match node:
            case ast.Class():
                return self.visit_class(node, context)
            case ast.Interface():
                return self.visit_interface(node, context)
            case _:
                raise NotImplementedError()

    def visit_class(self, node: ast.Class, context: Context) -> Context:
        return self.declare(node, context, "class", node.formals)

    def visit_interface(self, node: ast.Interface, context: Context) -> Context:
        return self.declare(node, context, "interface", ())

    def declare(
        self,
        node: Declaration,
        context: Context,
        kind: DefinitionKind,
        formals: tuple[str, ...],
    ) -> Context:
        unique(formals, node.loc)
        placeholder = t.VarType(loc=node.loc)
        return context.define(
            Definition(node.loc, node.name, t.Scheme((), placeholder), kind, formals)
        )


#
# Pass two: class, field, and method signatures
#


@dataclass(frozen=True)
class SignaturePass:
    def visit(self, node: ast.BaseNode, context: Context) -> t.Substitution:
        match node:
            case ast.Class():
                return self.visit_class(node, context)
            case ast.Interface():
                return self.visit_interface(node, context)
            case _:
                raise NotImplementedError()

    def visit_class(self, node: ast.Class, context: Context) -> t.Substitution:
        parents = ((node.super,) if node.super else ()) + node.with_list
        return self.build(
            node, context, node.formals, node.field_list, node.def_list, parents
        )

    def visit_interface(self, node: ast.Interface, context: Context) -> t.Substitution:
        fields = tuple(n for n in node.body if isinstance(n, ast.Field))
        methods = tuple(n for n in node.body if isinstance(n, ast.Def))
        return self.build(node, context, (), fields, methods, node.super)

    def build(
        self,
        node: Declaration,
        context: Context,
        names: tuple[str, ...],
        fields: tuple[ast.Field, ...],
        methods: tuple[ast.Def, ...],
        parents: tuple[ast.Type, ...],
    ) -> t.Substitution:
        formals, local = bind_formals(names, context, node.loc)
        unique(
            tuple(f.declaration.name for f in fields) + tuple(m.name for m in methods),
            node.loc,
        )
        visitor = TypeVisitor(local)
        type_ = t.ClassType(
            name=node.name,
            arguments=formals,
            fields=tuple(self.visit_field(f, visitor) for f in fields),
            methods=tuple(self.visit_def(m, local) for m in methods),
            parents=tuple(visitor.visit(p) for p in parents),
            is_interface=isinstance(node, ast.Interface),
        )
        previous = context.lookup(node.name, node.loc)
        assert isinstance(previous.scheme.body, t.VarType)
        return t.Substitution(((previous.scheme.body, type_),))

    def resolve(self, context: Context, sub: t.Substitution) -> Context:
        rewritten = sub.rewrite_context(context)

        def bind_definition(definition: Definition) -> Definition:
            body = definition.scheme.body
            assert isinstance(body, t.ClassType)
            assert all(isinstance(v, t.VarType) and v.is_strong for v in body.arguments)
            formals = tuple(v for v in body.arguments if isinstance(v, t.VarType))
            return replace(
                definition, scheme=t.Scheme.create(formals, body, definition.loc)
            )

        return replace(
            rewritten, definitions=tuple(map(bind_definition, rewritten.definitions))
        )

    def visit_field(self, node: ast.Field, visitor: TypeVisitor) -> t.Field:
        p = node.declaration
        return t.Field(
            node.loc, p.name, visitor.visit(p.type) if p.type else t.VarType(loc=p.loc)
        )

    def visit_def(self, node: ast.Def, context: Context) -> t.Method:
        if node.link_name is not None:
            if node.has_self:
                raise TypeCheckError(node.loc, "extern methods cannot declare self")
            if not node.link_name or any(p.type is None for p in node.params):
                raise TypeCheckError(
                    node.loc, "extern methods require a link name and parameter types"
                )
        formals, local = bind_formals(node.formals, context, node.loc)
        unique(tuple(p.name for p in node.params), node.loc)
        visitor = TypeVisitor(local)
        signature = t.MethodType(
            arguments=tuple(
                visitor.visit(p.type) if p.type else t.VarType(loc=p.loc)
                for p in node.params
            ),
            result=visitor.visit(node.return_type)
            if node.return_type
            else t.PrimitiveType(name="Unit")
            if node.link_name is not None
            else t.VarType(loc=node.loc),
        )
        return t.Method(
            node.loc,
            node.name,
            t.Scheme.create(formals, signature, node.loc),
            node.has_self,
        )


#
# Pass three: method bodies
#


@dataclass(frozen=True)
class MethodPass:
    def visit(self, node: ast.BaseNode, context: Context) -> MethodResult:
        match node:
            case ast.Class():
                return self.visit_class(node, context)
            case ast.Interface():
                return self.visit_interface(node, context)
            case _:
                raise NotImplementedError()

    def visit_class(self, node: ast.Class, context: Context) -> MethodResult:
        return self.check(node, node.def_list, context)

    def visit_interface(self, node: ast.Interface, context: Context) -> MethodResult:
        return self.check(
            node, tuple(m for m in node.body if isinstance(m, ast.Def)), context
        )

    def check(
        self,
        node: Declaration,
        methods: tuple[ast.Def, ...],
        context: Context,
    ) -> MethodResult:
        def step(state: MethodResult, method: ast.Def) -> MethodResult:
            sub, checked = state
            more, result = self.visit_def(node, method, context.rewrite(sub))
            return t.Substitution.compose(more, sub), (*checked, result)

        return reduce(step, methods, (t.Substitution(), ()))

    def visit_def(
        self,
        owner: Declaration,
        node: ast.Def,
        context: Context,
    ) -> tuple[t.Substitution, CheckedMethod]:
        definition = context.lookup(owner.name, owner.loc)
        body = definition.scheme.body
        assert isinstance(body, t.ClassType)
        own_method = next(m for m in body.methods if m.name == node.name)
        signature = own_method.scheme.body
        assert isinstance(signature, t.MethodType)
        class_formals = tuple(
            mono(owner.loc, name, v, "typevar")
            for name, v in zip(
                definition.type_parameters, definition.scheme.formals, strict=True
            )
        )
        self_type = t.ClassType(name=body.name, arguments=body.arguments)
        fields, _ = (
            members(self_type, context, owner.loc) if node.has_self else ((), ())
        )
        class_context = Context(
            class_formals + tuple(mono(f.loc, f.name, f.type) for f in fields), context
        )
        method_formals = tuple(
            mono(node.loc, name, v, "typevar")
            for name, v in zip(node.formals, own_method.scheme.formals, strict=True)
        )
        local = Context(method_formals, class_context)
        if node.has_self:
            local = local.define(mono(node.loc, "self", self_type))
        local = reduce(
            lambda ctx, pair: ctx.define(mono(pair[0].loc, pair[0].name, pair[1])),
            zip(node.params, signature.arguments, strict=True),
            local,
        )
        if node.body is None:
            return t.Substitution(), CheckedMethod(owner.name, node, signature)
        result, sub = ExprVisitor(local).visit_expr(node.body)
        more = unify(sub.rewrite(signature.result), result, node.body.loc)
        sub = t.Substitution.compose(more, sub)
        resolved = sub.rewrite(signature)
        assert isinstance(resolved, t.MethodType)
        return sub, CheckedMethod(owner.name, node, resolved)


#
# Type syntax visitor
#


@dataclass(frozen=True)
class TypeVisitor:
    context: Context

    def visit(self, node: ast.Type) -> t.Type:
        match node:
            case ast.PrimitiveType():
                return self.visit_primitive_type(node)
            case ast.IdType():
                return self.visit_id_type(node)
            case ast.ArrayType():
                return self.visit_array_type(node)
            case ast.RecordType():
                return self.visit_record_type(node)
            case _:
                raise NotImplementedError()

    def visit_primitive_type(self, node: ast.PrimitiveType) -> t.Type:
        return t.PrimitiveType(name=node.name)

    def visit_id_type(self, node: ast.IdType) -> t.Type:
        definition = self.context.lookup(node.name, node.loc)
        if definition.kind == "typevar":
            if node.arguments:
                raise TypeCheckError(
                    node.loc, "type variables cannot take type arguments"
                )
            return definition.scheme.body
        if definition.kind not in ("class", "interface"):
            raise TypeCheckError(node.loc, f"{node.name} is not a type")
        arguments = (
            tuple(map(self.visit, node.arguments))
            if node.arguments
            else tuple(t.VarType(loc=node.loc) for _ in definition.type_parameters)
        )
        if len(arguments) != len(definition.type_parameters):
            raise TypeCheckError(
                node.loc,
                f"{node.name} expects {len(definition.type_parameters)} type arguments",
            )
        return t.ClassType(
            name=node.name,
            arguments=arguments,
            is_interface=definition.kind == "interface",
        )

    def visit_array_type(self, node: ast.ArrayType) -> t.Type:
        return t.ArrayType(element=self.visit(node.element))

    def visit_record_type(self, node: ast.RecordType) -> t.Type:
        fields = tuple(
            t.Field(
                p.loc, p.name, self.visit(p.type) if p.type else t.VarType(loc=p.loc)
            )
            for p in node.fields
        )
        unique(tuple(f.name for f in fields), node.loc)
        return t.RecordType(fields=fields)


#
# Expression visitor
#


@dataclass(frozen=True)
class ExprVisitor:
    context: Context

    def visit_expr(self, node: ast.Expr) -> ExprResult:
        match node:
            case ast.BoolExpr():
                return self.visit_bool_expr(node)
            case ast.IntExpr():
                return self.visit_int_expr(node)
            case ast.FloatExpr():
                return self.visit_float_expr(node)
            case ast.StringExpr():
                return self.visit_string_expr(node)
            case ast.LidExpr():
                return self.visit_lid_expr(node)
            case ast.ParenExpr():
                return self.visit_paren_expr(node)
            case ast.ArrayExpr():
                return self.visit_array_expr(node)
            case ast.RecordExpr():
                return self.visit_record_expr(node)
            case ast.LetExpr():
                return self.visit_let_expr(node)
            case ast.SequenceExpr():
                return self.visit_sequence_expr(node)
            case ast.IfExpr():
                return self.visit_if_expr(node)
            case ast.UnaryExpr():
                return self.visit_unary_expr(node)
            case ast.BinaryExpr():
                return self.visit_binary_expr(node)
            case ast.ConstructionExpr():
                return self.visit_construction_expr(node)
            case ast.DotExpr():
                return self.visit_dot_expr(node)
            case ast.IndexExpr():
                return self.visit_index_expr(node)
            case ast.StaticMethodCallExpr():
                return self.visit_static_method_call_expr(node)
            case ast.MethodCallExpr():
                return self.visit_method_call_expr(node)
            case _:
                raise NotImplementedError()

    def visit_bool_expr(self, node: ast.BoolExpr) -> ExprResult:
        return t.PrimitiveType(name="Bool"), t.Substitution()

    def visit_int_expr(self, node: ast.IntExpr) -> ExprResult:
        return t.PrimitiveType(name="Int32"), t.Substitution()

    def visit_float_expr(self, node: ast.FloatExpr) -> ExprResult:
        return t.PrimitiveType(name="Float64"), t.Substitution()

    def visit_string_expr(self, node: ast.StringExpr) -> ExprResult:
        return t.PrimitiveType(name="Text"), t.Substitution()

    def visit_lid_expr(self, node: ast.LidExpr) -> ExprResult:
        definition = self.context.lookup(node.name, node.loc)
        if definition.kind != "value":
            raise TypeCheckError(node.loc, f"{node.name} is not a value")
        return definition.scheme.instantiate(loc=node.loc), t.Substitution()

    def visit_paren_expr(self, node: ast.ParenExpr) -> ExprResult:
        return (
            self.visit_expr(node.value)
            if node.value
            else (t.PrimitiveType(name="Unit"), t.Substitution())
        )

    def visit_array_expr(self, node: ast.ArrayExpr) -> ExprResult:
        values, sub = self.visit_many(node.elements)
        element = t.VarType(loc=node.loc)

        def step(current: t.Substitution, value: t.Type) -> t.Substitution:
            more = unify(current.rewrite(element), current.rewrite(value), node.loc)
            return t.Substitution.compose(more, current)

        result = reduce(step, values, sub)
        return t.ArrayType(element=result.rewrite(element)), result

    def visit_record_expr(self, node: ast.RecordExpr) -> ExprResult:
        unique(tuple(f.name for f in node.fields), node.loc)
        values, sub = self.visit_many(tuple(f.value for f in node.fields))
        return t.RecordType(
            fields=tuple(
                t.Field(f.loc, f.name, v)
                for f, v in zip(node.fields, values, strict=True)
            )
        ), sub

    #
    # Bindings, conditionals, sequencing, and operators
    #

    def visit_let_expr(self, node: ast.LetExpr) -> ExprResult:
        value, sub = self.visit_expr(node.init)
        context = self.context.rewrite(sub)
        if node.bind.type:
            more = unify(
                value, TypeVisitor(context).visit(node.bind.type), node.bind.loc
            )
            sub = t.Substitution.compose(more, sub)
            value, context = more.rewrite(value), context.rewrite(more)
        definition = Definition(
            node.bind.loc, node.bind.name, generalize(value, context)
        )
        body, more = ExprVisitor(Context((definition,), context)).visit_expr(node.body)
        return body, t.Substitution.compose(more, sub)

    def visit_sequence_expr(self, node: ast.SequenceExpr) -> ExprResult:
        _, sub = self.visit_expr(node.left)
        result, more = ExprVisitor(self.context.rewrite(sub)).visit_expr(node.right)
        return result, t.Substitution.compose(more, sub)

    def visit_if_expr(self, node: ast.IfExpr) -> ExprResult:
        if isinstance(node.condition, ast.ExprCondition):
            condition, sub = self.visit_expr(node.condition.expr_condition)
            more = unify(condition, t.PrimitiveType(name="Bool"), node.condition.loc)
            sub = t.Substitution.compose(more, sub)
            context = self.context.rewrite(sub)
            consequent_context = context
        else:
            assert isinstance(node.condition, ast.CastCondition)
            binding = node.condition.cast_condition
            _, sub = self.visit_expr(binding.value)
            context = self.context.rewrite(sub)
            target = TypeVisitor(context).visit(binding.type)
            consequent_context = Context(
                (mono(binding.loc, binding.name, target),), context
            )
        left, left_sub = ExprVisitor(consequent_context).visit_expr(node.consequence)
        sub = t.Substitution.compose(left_sub, sub)
        right, right_sub = ExprVisitor(self.context.rewrite(sub)).visit_expr(
            node.alternative
        )
        sub = t.Substitution.compose(right_sub, sub)
        merged = unify(right_sub.rewrite(left), right, node.loc)
        return merged.rewrite(right), t.Substitution.compose(merged, sub)

    def visit_unary_expr(self, node: ast.UnaryExpr) -> ExprResult:
        operand, sub = self.visit_expr(node.operand)
        return (t.PrimitiveType(name="Bool") if node.operator == "!" else operand), sub

    def visit_binary_expr(self, node: ast.BinaryExpr) -> ExprResult:
        (left, right), sub = self.visit_many((node.left, node.right))
        more = unify(left, right, node.loc)
        result = (
            t.PrimitiveType(name="Bool")
            if node.operator in ("==", "!=", "<", "<=", ">", ">=", "&&", "||")
            else more.rewrite(left)
        )
        return result, t.Substitution.compose(more, sub)

    #
    # Construction, member access, and invocation
    #

    def visit_construction_expr(self, node: ast.ConstructionExpr) -> ExprResult:
        type_ = TypeVisitor(self.context).visit(node.type)
        if not isinstance(type_, t.ClassType) or type_.is_interface:
            raise TypeCheckError(node.loc, "construction requires a class")
        unique(tuple(f.name for f in node.fields), node.loc)
        expected, _ = members(type_, self.context, node.loc)
        if {f.name for f in expected} != {f.name for f in node.fields}:
            raise TypeCheckError(
                node.loc, "constructor fields must match declared fields exactly"
            )
        values, sub = self.visit_many(tuple(f.value for f in node.fields))

        def step(
            current: t.Substitution,
            pair: tuple[ast.RecordField, t.Type],
        ) -> t.Substitution:
            field, value = pair
            wanted = next(f.type for f in expected if f.name == field.name)
            more = unify(current.rewrite(wanted), current.rewrite(value), field.loc)
            return t.Substitution.compose(more, current)

        sub = reduce(step, zip(node.fields, values, strict=True), sub)
        return sub.rewrite(type_), sub

    def visit_dot_expr(self, node: ast.DotExpr) -> ExprResult:
        receiver, sub = self.visit_expr(node.receiver)
        field = find_field(receiver, node.member, self.context.rewrite(sub), node.loc)
        return field.type, sub

    def visit_index_expr(self, node: ast.IndexExpr) -> ExprResult:
        (receiver, index), sub = self.visit_many((node.receiver, node.index))
        element = t.VarType(loc=node.loc)
        more = unify(receiver, t.ArrayType(element=element), node.loc)
        sub = t.Substitution.compose(more, sub)
        index_sub = unify(
            sub.rewrite(index), t.PrimitiveType(name="Int32"), node.index.loc
        )
        sub = t.Substitution.compose(index_sub, sub)
        return sub.rewrite(element), sub

    def visit_method_call_expr(self, node: ast.MethodCallExpr) -> ExprResult:
        receiver, sub = self.visit_expr(node.receiver)
        return self.visit_call(node, receiver, sub)

    def visit_static_method_call_expr(
        self,
        node: ast.StaticMethodCallExpr,
    ) -> ExprResult:
        return self.visit_call(
            node, TypeVisitor(self.context).visit(node.receiver), t.Substitution()
        )

    def visit_call(
        self,
        node: ast.MethodCallExpr | ast.StaticMethodCallExpr,
        receiver: t.Type,
        sub: t.Substitution,
    ) -> ExprResult:
        context = self.context.rewrite(sub)
        method = find_method(receiver, node.method, context, node.loc)
        if method.has_self == isinstance(node, ast.StaticMethodCallExpr):
            message = (
                "instance method requires a value receiver"
                if method.has_self
                else "static method requires a type receiver"
            )
            raise TypeCheckError(node.loc, message)
        explicit = (
            tuple(TypeVisitor(context).visit(a) for a in node.type_arguments)
            if node.type_arguments
            else None
        )
        signature = method.scheme.instantiate(explicit, loc=node.loc)
        values, more = ExprVisitor(context).visit_many(node.arguments)
        sub = t.Substitution.compose(more, sub)
        signature = more.rewrite(signature)
        assert isinstance(signature, t.MethodType)
        if len(signature.arguments) != len(values):
            raise TypeCheckError(
                node.loc,
                f"{node.method} expects {len(signature.arguments)} arguments, got {len(values)}",
            )

        def step(
            current: t.Substitution,
            pair: tuple[t.Type, t.Type],
        ) -> t.Substitution:
            wanted, actual = pair
            extra = unify(current.rewrite(wanted), current.rewrite(actual), node.loc)
            return t.Substitution.compose(extra, current)

        sub = reduce(step, zip(signature.arguments, values, strict=True), sub)
        return sub.rewrite(signature.result), sub

    def visit_many(
        self,
        nodes: tuple[ast.Expr, ...],
    ) -> tuple[tuple[t.Type, ...], t.Substitution]:
        def step(state: ManyResult, node: ast.Expr) -> ManyResult:
            values, sub = state
            value, more = ExprVisitor(self.context.rewrite(sub)).visit_expr(node)
            combined = t.Substitution.compose(more, sub)
            return (*tuple(more.rewrite(v) for v in values), value), combined

        return reduce(step, nodes, ((), t.Substitution()))


#
# Member lookup and inheritance
#


def find_field(type_: t.Type, name: str, context: Context, loc: Loc) -> t.Field:
    fields, _ = members(type_, context, loc)
    found = next((f for f in fields if f.name == name), None)
    if found is None:
        raise TypeCheckError(loc, f"{t.describe(type_)} has no field {name!r}")
    return found


def find_method(type_: t.Type, name: str, context: Context, loc: Loc) -> t.Method:
    if isinstance(type_, t.PrimitiveType) and type_.name == "Text" and name == "utf8":
        return t.Method(
            loc,
            name,
            t.Scheme(
                (),
                t.MethodType(
                    arguments=(),
                    result=t.ArrayType(element=t.PrimitiveType(name="UInt8")),
                ),
            ),
            True,
        )
    _, methods = members(type_, context, loc)
    found = next((m for m in methods if m.name == name), None)
    if found is None:
        raise TypeCheckError(loc, f"{t.describe(type_)} has no method {name!r}")
    return found


def members(
    type_: t.Type,
    context: Context,
    loc: Loc,
    seen: frozenset[str] = frozenset(),
) -> tuple[tuple[t.Field, ...], tuple[t.Method, ...]]:
    if isinstance(type_, t.RecordType):
        return type_.fields, type_.methods
    if not isinstance(type_, t.ClassType):
        return (), type_.methods
    if type_.name in seen:
        raise TypeCheckError(loc, f"cyclic inheritance involving {type_.name}")
    body = class_body(type_, context, loc)
    if any(not isinstance(p, t.ClassType) for p in body.parents):
        raise TypeCheckError(loc, "inheritance requires a class or interface")
    inherited = tuple(
        members(p, context, loc, seen | {type_.name}) for p in body.parents
    )
    fields = (
        tuple(
            f
            for fs, _ in inherited
            for f in fs
            if f.name not in {v.name for v in body.fields}
        )
        + body.fields
    )
    methods = (
        tuple(
            m
            for _, ms in inherited
            for m in ms
            if m.name not in {v.name for v in body.methods}
        )
        + body.methods
    )
    return fields, methods


def class_body(type_: t.ClassType, context: Context, loc: Loc) -> t.ClassType:
    definition = context.lookup(type_.name, loc)
    body = definition.scheme.instantiate(type_.arguments, loc=loc)
    if not isinstance(body, t.ClassType):
        raise TypeCheckError(loc, f"incomplete declaration {type_.name}")
    return body


#
# Inference helpers
#


def generalize(type_: t.Type, context: Context) -> t.Scheme:
    variables = tuple(
        v for v in type_.free_vars() - context.free_vars() if not v.is_strong
    )
    strong = tuple(t.VarType(loc=v.loc, is_strong=True) for v in variables)
    return t.Scheme(
        strong,
        t.Substitution(tuple(zip(variables, strong, strict=True))).rewrite(type_),
    )


def bind_formals(
    names: tuple[str, ...],
    context: Context,
    loc: Loc,
) -> tuple[tuple[t.VarType, ...], Context]:
    variables = tuple(t.VarType(loc=loc, is_strong=True) for _ in names)
    local = reduce(
        lambda ctx, pair: ctx.define(mono(loc, pair[0], pair[1], "typevar")),
        zip(names, variables, strict=True),
        Context(parent=context),
    )
    return variables, local


def mono(
    loc: Loc,
    name: str,
    type_: t.Type,
    kind: DefinitionKind = "value",
) -> Definition:
    return Definition(loc, name, t.Scheme((), type_), kind)


def unify(left: t.Type, right: t.Type, loc: Loc) -> t.Substitution:
    try:
        return t.unify(left, right)
    except t.UnificationError as error:
        raise TypeCheckError(loc, str(error)) from error


def unique(names: tuple[str, ...], loc: Loc) -> None:
    if len(frozenset(names)) != len(names):
        raise TypeCheckError(loc, "duplicate member or parameter name")
