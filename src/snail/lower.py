"""Check every reachable method at its concrete types, lowering it as it goes.

Checking is not a pass of its own. Specialization is the only consumer of types,
so a method body is checked when a call first needs it, with every type argument
already known. Types are therefore always concrete, and a body is checked once per
specialization. The price is the same as a template's: an error in a generic body
appears per specialization, and a method that nothing reaches is never checked.

Where the rules leave a choice, checking takes the expected type when there is one
(an annotation, a parameter, a field) and synthesizes one when there is not. A
struct value meets an expected interface by an upcast, which builds its vtable;
the vtable is where a struct is checked against its interface. An operator takes
two values of one type; the builtins table says whether that type has it.
"""

from collections.abc import Mapping
from dataclasses import dataclass, field, replace
from functools import reduce

from . import ast, builtins, lir, vocab
from . import types as t
from .excepts import TypeCheckError, UserError
from .source import Loc

__all__ = ["lower"]


#
# Public API
#


def lower(files: tuple[ast.File, ...], entry: str) -> lir.Module:
    """Lower everything reachable from the static `main` of the entry struct."""
    program = Program(declare(files))
    declaration = program.declarations.get(entry)
    if not isinstance(declaration, t.StructDecl) or declaration.node.formals:
        raise UserError(files[0].loc, "entry point must be a non-generic struct")
    main = next((d for d in declaration.node.def_list if d.name == "main"), None)
    if main is None or main.has_self or main.formals or main.params:
        raise UserError(
            declaration.node.loc,
            "entry main must be static, non-generic, and take no arguments",
        )
    root = Specialization(t.Method(t.StructType(declaration), main), ())
    program.request(root)
    program.drain()
    return lir.Module(
        tuple(program.layouts.values()),
        tuple(program.vtables.values()),
        tuple(program.functions.values()),
        root.name,
    )


#
# Declarations
#


type Declaration = t.StructDecl | t.InterfaceDecl


def declare(files: tuple[ast.File, ...]) -> Mapping[str, Declaration]:
    """Name every struct and interface, and check what holds regardless of types.

    A struct's methods and the bodies its interfaces provide may not share a name:
    a struct implements abstract methods and overrides nothing.
    """
    nodes = tuple(d for file in files for d in file.definitions)
    unique(tuple((n.name, n.loc) for n in nodes), "definition")
    interfaces = {
        n.name: t.InterfaceDecl(n) for n in nodes if isinstance(n, ast.Interface)
    }
    declarations: dict[str, Declaration] = {}
    for node in nodes:
        if isinstance(node, ast.Interface):
            check_members(node.body, ())
            declarations[node.name] = interfaces[node.name]
        else:
            declarations[node.name] = declare_struct(node, interfaces)
    return declarations


def declare_struct(
    node: ast.Struct,
    interfaces: Mapping[str, t.InterfaceDecl],
) -> t.StructDecl:
    unique(tuple((name, node.loc) for name in node.formals), "type parameter")
    check_members(node.def_list, node.field_list)
    implemented = tuple(implemented_interface(n, interfaces) for n in node.with_list)
    unique(tuple((i.name, node.loc) for i in implemented), "interface")
    provided = {
        m.name: i.name for i in implemented for m in i.node.body if m.body is not None
    }
    unique(
        tuple((m.name, node.loc) for i in implemented for m in i.node.body if m.body),
        "interface method",
    )
    for d in node.def_list:
        if d.name in provided:
            raise TypeCheckError(
                d.loc,
                f"{node.name}.{d.name} would override {provided[d.name]}.{d.name};"
                " only abstract methods are implemented",
            )
    return t.StructDecl(node, implemented)


def implemented_interface(
    node: ast.Type,
    interfaces: Mapping[str, t.InterfaceDecl],
) -> t.InterfaceDecl:
    if isinstance(node, ast.IdType) and not node.arguments and node.name in interfaces:
        return interfaces[node.name]
    raise TypeCheckError(node.loc, "a struct can only implement interfaces")


def check_members(defs: tuple[ast.Def, ...], fields: tuple[ast.Field, ...]) -> None:
    members = tuple((f.declaration.name, f.loc) for f in fields)
    unique(members + tuple((d.name, d.loc) for d in defs), "member")
    for d in defs:
        unique(tuple((p.name, p.loc) for p in d.params), "parameter")
        unique(tuple((name, d.loc) for name in d.formals), "type parameter")


#
# Specializations
#


@dataclass(frozen=True)
class Specialization:
    """A method at its owner's type arguments and its own."""

    method: t.Method
    arguments: tuple[t.Type, ...]

    @property
    def name(self) -> str:
        spelled = ", ".join(map(t.describe, self.arguments))
        suffix = f"<{spelled}>" if self.arguments else ""
        return f"{t.describe(self.method.owner)}.{self.method.node.name}{suffix}"


@dataclass
class Program:
    """Everything lowered so far, and the specializations still to lower.

    This is the pass's one mutable object. Its caches are keyed by name, and a
    call requests a specialization that the loop in `drain` lowers later.
    """

    declarations: Mapping[str, Declaration]
    functions: dict[str, lir.Function] = field(default_factory=dict)
    layouts: dict[str, lir.Layout] = field(default_factory=dict)
    vtables: dict[str, lir.Vtable] = field(default_factory=dict)
    results: dict[str, t.Type] = field(default_factory=dict)
    started: set[str] = field(default_factory=set)
    laying_out: set[str] = field(default_factory=set)
    pending: list[Specialization] = field(default_factory=list)

    def request(self, specialization: Specialization) -> None:
        self.pending.append(specialization)

    def drain(self) -> None:
        while self.pending:
            specialization = self.pending.pop()
            if specialization.name not in self.started:
                self.specialize(specialization)

    def specialize(self, specialization: Specialization) -> None:
        """Check and lower one method body, or declare an extern's import."""
        if len(self.started) == SPECIALIZATION_LIMIT:
            raise TypeCheckError(
                specialization.method.node.loc,
                f"more than {SPECIALIZATION_LIMIT} specializations;"
                " does a generic method call itself at a growing type?",
            )
        self.started.add(specialization.name)
        method, node = specialization.method, specialization.method.node
        parameters = ((("self", method.owner),) if node.has_self else ()) + tuple(
            zip(
                (p.name for p in node.params),
                self.parameter_types(specialization),
                strict=True,
            )
        )
        locals_ = tuple(lir.Local(n, self.ir_type(type_)) for n, type_ in parameters)
        declared = self.declared_result(specialization)
        body: lir.Expr | None = None
        if node.body is None:
            assert declared is not None
            result = declared
        else:
            lowering = Body(self, self.body_scope(specialization, parameters))
            if declared is None:
                lowered = lowering.lower(node.body)
                result, body = lowered.type, lowered.ir
            else:
                result, body = declared, lowering.check(node.body, declared)
        self.results[specialization.name] = result
        self.functions[specialization.name] = lir.Function(
            specialization.name, locals_, self.ir_type(result), body, node.link_name
        )

    def body_scope(
        self,
        specialization: Specialization,
        parameters: tuple[tuple[str, t.Type], ...],
    ) -> Scope:
        """Parameters, and in an instance method the fields of `self`."""
        scope = self.type_scope(specialization)
        owner = specialization.method.owner
        if specialization.method.node.has_self and isinstance(owner, t.StructType):
            receiver = lir.Local("self", self.ir_type(owner))
            for index, f in enumerate(self.fields(owner)):
                get = lir.Get(
                    self.layout_of(owner), index, receiver, self.ir_type(f.type)
                )
                scope = scope.define_value(f.name, Typed(get, f.type))
        for name, type_ in parameters:
            scope = scope.define_value(
                name, Typed(lir.Local(name, self.ir_type(type_)), type_)
            )
        return scope

    def type_scope(self, specialization: Specialization) -> Scope:
        """Declarations, with the owner's and the method's type parameters bound."""
        owner = specialization.method.owner
        formals = (
            owner.declaration.node.formals if isinstance(owner, t.StructType) else ()
        )
        arguments = owner.arguments if isinstance(owner, t.StructType) else ()
        bound = zip(
            (*formals, *specialization.method.node.formals),
            (*arguments, *specialization.arguments),
            strict=True,
        )
        return Scope({**self.declarations, **dict(bound)})

    def parameter_types(self, specialization: Specialization) -> tuple[t.Type, ...]:
        scope = self.type_scope(specialization)
        return tuple(resolve(p.type, scope) for p in specialization.method.node.params)

    def declared_result(self, specialization: Specialization) -> t.Type | None:
        node = specialization.method.node
        if node.return_type is not None:
            return resolve(node.return_type, self.type_scope(specialization))
        return UNIT if node.body is None else None

    def result(self, specialization: Specialization, loc: Loc) -> t.Type:
        """The declared result, or else the type of the body, lowering it now."""
        declared = self.declared_result(specialization)
        if declared is not None:
            return declared
        if specialization.name not in self.results:
            if specialization.name in self.started:
                raise TypeCheckError(
                    loc,
                    f"{specialization.name} needs a return type: its result depends on itself",
                )
            self.specialize(specialization)
        return self.results[specialization.name]

    #
    # Representations
    #

    def ir_type(self, type_: t.Type) -> lir.Type:
        """The Wasm representation of a type, laying out every reference it reaches."""
        match type_:
            case t.PrimitiveType(name="Text"):
                return self.ir_type(builtins.BYTES)
            case t.PrimitiveType(name=name):
                return lir.Scalar(builtins.VALTYPES[name])
            case _:
                return lir.Ref(self.layout_of(type_))

    def layout_of(self, type_: t.Type) -> str:
        name = t.describe(type_)
        if name in self.layouts or name in self.laying_out:
            return name
        self.laying_out.add(name)
        match type_:
            case t.ArrayType(element=element):
                layout = lir.Array(
                    name,
                    self.ir_type(element),
                    packed=element == builtins.BYTES.element,
                )
            case t.RecordType(fields=fields):
                layout = lir.Struct(name, tuple(self.ir_type(f.type) for f in fields))
            case t.StructType():
                fields = self.fields(type_)
                layout = lir.Struct(name, tuple(self.ir_type(f.type) for f in fields))
            case t.InterfaceType():
                layout = lir.Struct(
                    name, (lir.Object(), lir.Ref(self.vtable_layout(type_)))
                )
            case t.PrimitiveType():
                raise AssertionError("primitives are not laid out")
        self.layouts[name] = layout
        return name

    def fields(self, type_: t.Type) -> tuple[t.Field, ...]:
        match type_:
            case t.StructType(declaration=declaration):
                scope = Scope(
                    {
                        **self.declarations,
                        **dict(
                            zip(declaration.node.formals, type_.arguments, strict=True)
                        ),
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
    # Interfaces and vtables
    #

    def vtable_layout(self, interface: t.InterfaceType) -> str:
        """A struct of function references, one per abstract method."""
        name = t.describe(interface) + ".vtable"
        slots = tuple(lir.Func(self.signature(m)) for m in abstract_methods(interface))
        self.layouts[name] = lir.Struct(name, slots)
        return name

    def signature(self, method: t.Method) -> str:
        """The function type of a slot: any object for `self`, then the parameters."""
        specialization = Specialization(method, ())
        name = specialization.name
        if name not in self.layouts:
            parameters = tuple(map(self.ir_type, self.parameter_types(specialization)))
            result = self.ir_type(self.result(specialization, method.node.loc))
            self.layouts[name] = lir.Signature(
                name, (lir.Object(), *parameters), result
            )
        return name

    def vtable(self, struct: t.StructType, interface: t.InterfaceType) -> lir.Global:
        """The struct's implementation of the interface, checked as it is built."""
        name = f"{t.describe(struct)} as {t.describe(interface)}"
        layout = self.layout_of(interface) + ".vtable"
        if name not in self.vtables:
            slots = tuple(
                self.implementation(struct, m) for m in abstract_methods(interface)
            )
            self.vtables[name] = lir.Vtable(name, layout, slots)
        return lir.Global(name, lir.Ref(layout))

    def implementation(self, struct: t.StructType, abstract: t.Method) -> str:
        """A slot's function: cast the object back to the struct and call its method."""
        method = struct.methods.get(abstract.node.name)
        interface = t.describe(abstract.owner)
        if not isinstance(method, t.Method) or method.owner != struct:
            raise TypeCheckError(
                struct.declaration.node.loc,
                f"{t.describe(struct)} does not implement {interface}.{abstract.node.name}",
            )
        target = Specialization(method, ())
        if not method.node.has_self or method.node.formals:
            raise TypeCheckError(
                method.node.loc,
                f"{target.name} must be an instance method of no type parameters",
            )
        wanted = self.slot_type(Specialization(abstract, ()))
        if self.slot_type(target) != wanted:
            raise TypeCheckError(
                method.node.loc,
                f"{target.name} must take {describe_signature(wanted)} to implement {interface}",
            )
        layout = self.layout_of(struct)
        parameters = (
            lir.Local("self", lir.Object()),
            *(
                lir.Local(p.name, self.ir_type(ty))
                for p, ty in zip(method.node.params, wanted[0], strict=True)
            ),
        )
        result = self.ir_type(wanted[1])
        name = f"{target.name} as {interface}"
        arguments = (lir.Cast(layout, parameters[0]), *parameters[1:])
        self.functions[name] = lir.Function(
            name,
            parameters,
            result,
            lir.Call(target.name, arguments, result),
            signature=self.signature(abstract),
        )
        self.request(target)
        return name

    def slot_type(
        self, specialization: Specialization
    ) -> tuple[tuple[t.Type, ...], t.Type]:
        return (
            self.parameter_types(specialization),
            self.result(specialization, specialization.method.node.loc),
        )


def abstract_methods(interface: t.InterfaceType) -> tuple[t.Method, ...]:
    return tuple(
        m
        for m in interface.methods.values()
        if isinstance(m, t.Method) and m.is_abstract
    )


def describe_signature(signature: tuple[tuple[t.Type, ...], t.Type]) -> str:
    parameters, result = signature
    return "(" + ", ".join(map(t.describe, parameters)) + ") -> " + t.describe(result)


#
# Scopes
#


@dataclass(frozen=True)
class Typed:
    """A lowered expression and the source type it has."""

    ir: lir.Expr
    type: t.Type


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
            raise TypeCheckError(loc, f"unknown type {name!r}")
        return self.types[name]

    def lookup_value(self, name: str, loc: Loc) -> Typed:
        if name not in self.values:
            raise TypeCheckError(loc, f"unknown name {name!r}")
        return self.values[name]

    def define_value(self, name: str, value: Typed) -> Scope:
        return replace(self, values={**self.values, name: value})


#
# Expressions
#


@dataclass(frozen=True)
class Body:
    """Check and lower the expressions of one specialized body."""

    program: Program
    scope: Scope

    def check(self, node: ast.Expr, expected: t.Type) -> lir.Expr:
        return self.coerce(self.lower(node, expected), expected, node.loc)

    def lower(self, node: ast.Expr, expected: t.Type | None = None) -> Typed:
        """Lower an expression; `expected`, when given, is only a hint.

        Literals whose type depends on their context use it; callers that need
        the type exactly call `check`.
        """
        match node:
            case ast.BoolExpr(value=value):
                return Typed(lir.Const(I32, int(value)), BOOL)
            case ast.IntExpr(value=value):
                return Typed(lir.Const(I32, value), INT32)
            case ast.FloatExpr(value=value):
                return Typed(lir.Const(lir.Scalar("f64"), value), FLOAT64)
            case ast.StringExpr(value=value):
                elements = tuple(lir.Const(I32, b) for b in value.encode("utf-8"))
                return Typed(
                    lir.NewArray(self.program.layout_of(builtins.BYTES), elements), TEXT
                )
            case ast.LidExpr(name=name):
                return self.scope.lookup_value(name, node.loc)
            case ast.ParenExpr(value=None):
                return Typed(lir.Const(I32, 0), UNIT)
            case ast.ParenExpr(value=value) if value is not None:
                return self.lower(value, expected)
            case ast.LetExpr():
                return self.let(node, expected)
            case ast.SequenceExpr(left=left, right=right):
                first, then = self.lower(left), self.lower(right, expected)
                return Typed(lir.Seq(first.ir, then.ir), then.type)
            case ast.IfExpr():
                return self.if_expr(node, expected)
            case ast.UnaryExpr():
                return self.unary(node)
            case ast.BinaryExpr():
                return self.binary(node)
            case ast.ConversionExpr():
                return self.conversion(node)
            case ast.ArrayExpr():
                return self.array(node, expected)
            case ast.RecordExpr():
                return self.record(node, expected)
            case ast.ConstructionExpr():
                return self.construct(node, expected)
            case ast.DotExpr():
                return self.dot(node)
            case ast.IndexExpr():
                return self.index(node)
            case ast.MethodCallExpr():
                receiver = self.lower(node.receiver)
                return self.call(receiver.type, receiver, node, expected)
            case ast.StaticMethodCallExpr():
                owner = resolve(node.receiver, self.scope)
                return self.call(owner, None, node, expected)
            case _:
                raise NotImplementedError()

    def coerce(self, value: Typed, expected: t.Type, loc: Loc) -> lir.Expr:
        """Pass a value where a type is expected: a struct upcasts to its interface."""
        if value.type == expected:
            return value.ir
        if (
            isinstance(value.type, t.StructType)
            and isinstance(expected, t.InterfaceType)
            and expected.declaration in value.type.declaration.interfaces
        ):
            vtable = self.program.vtable(value.type, expected)
            return lir.New(self.program.layout_of(expected), (value.ir, vtable))
        raise TypeCheckError(
            loc, f"expected {t.describe(expected)}, found {t.describe(value.type)}"
        )

    def type_of(self, node: ast.Type) -> t.Type:
        return resolve(node, self.scope)

    def bind(self, name: str, value: Typed) -> Body:
        return replace(self, scope=self.scope.define_value(name, value))

    #
    # Bindings and conditionals
    #

    def let(self, node: ast.LetExpr, expected: t.Type | None) -> Typed:
        if node.type is None:
            value = self.lower(node.init)
        else:
            type_ = self.type_of(node.type)
            value = Typed(self.check(node.init, type_), type_)
        local = lir.Local(
            binding_site(node.name, node.loc), self.program.ir_type(value.type)
        )
        body = self.bind(node.name, Typed(local, value.type)).lower(node.body, expected)
        return Typed(lir.Let(local.name, value.ir, body.ir), body.type)

    def if_expr(self, node: ast.IfExpr, expected: t.Type | None) -> Typed:
        if isinstance(node.condition, ast.ExprCondition):
            condition = self.check(node.condition.expr_condition, BOOL)
            then, otherwise = self.branches(node, self, expected)
            return Typed(lir.If(condition, then.ir, otherwise.ir), then.type)
        assert isinstance(node.condition, ast.CastCondition)
        return self.downcast(node, node.condition.cast_condition, expected)

    def downcast(
        self,
        node: ast.IfExpr,
        binding: ast.DowncastBinding,
        expected: t.Type | None,
    ) -> Typed:
        """Test an interface value's object against a struct that implements it."""
        value = self.lower(binding.value)
        target = self.type_of(binding.type)
        if not isinstance(value.type, t.InterfaceType):
            raise TypeCheckError(
                binding.value.loc,
                f"only an interface value can be downcast, not {t.describe(value.type)}",
            )
        if not (
            isinstance(target, t.StructType)
            and value.type.declaration in target.declaration.interfaces
        ):
            raise TypeCheckError(
                binding.type.loc,
                f"{t.describe(target)} is not a struct implementing {t.describe(value.type)}",
            )
        site = binding_site(binding.name, binding.loc)
        layout = self.program.layout_of(target)
        object_ = lir.Local(site + ".object", lir.Object())
        narrowed = lir.Local(site, lir.Ref(layout))
        then, otherwise = self.branches(
            node, self.bind(binding.name, Typed(narrowed, target)), expected
        )
        holder = self.program.layout_of(value.type)
        tested = lir.If(
            lir.Test(layout, object_),
            lir.Let(narrowed.name, lir.Cast(layout, object_), then.ir),
            otherwise.ir,
        )
        return Typed(
            lir.Let(object_.name, lir.Get(holder, 0, value.ir, lir.Object()), tested),
            then.type,
        )

    def branches(
        self,
        node: ast.IfExpr,
        consequence: Body,
        expected: t.Type | None,
    ) -> tuple[Typed, Typed]:
        if expected is not None:
            return (
                Typed(consequence.check(node.consequence, expected), expected),
                Typed(self.check(node.alternative, expected), expected),
            )
        then = consequence.lower(node.consequence)
        otherwise = self.lower(node.alternative)
        if then.type != otherwise.type:
            raise TypeCheckError(
                node.loc,
                f"branches have types {t.describe(then.type)} and {t.describe(otherwise.type)}",
            )
        return then, otherwise

    #
    # Operators
    #

    def unary(self, node: ast.UnaryExpr) -> Typed:
        operand = self.lower(node.operand)
        template = (
            builtins.unary(node.operator, operand.type.name)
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
        if node.operator in ("&&", "||"):
            left, right = self.check(node.left, BOOL), self.check(node.right, BOOL)
            if node.operator == "&&":
                return Typed(lir.If(left, right, lir.Const(I32, 0)), BOOL)
            return Typed(lir.If(left, lir.Const(I32, 1), right), BOOL)
        left = self.lower(node.left)
        right = self.check(node.right, left.type)
        found: tuple[str, vocab.PrimitiveType] | None
        match left.type:
            case t.PrimitiveType(name=name):
                found = builtins.binary(node.operator, name)
            case t.StructType() | t.ArrayType() | t.RecordType():
                equality = builtins.reference_equality(node.operator)
                found = (equality, "Bool") if equality else None
            case t.InterfaceType():
                found = None
        if found is None:
            raise undefined(node.operator, left.type, node.loc)
        template, result = found
        type_ = t.PrimitiveType(result)
        return Typed(
            lir.Builtin(template, (left.ir, right), self.program.ir_type(type_)), type_
        )

    def conversion(self, node: ast.ConversionExpr) -> Typed:
        value = self.lower(node.value)
        target = t.PrimitiveType(node.type.name)
        template = (
            builtins.conversion(value.type.name, target.name)
            if isinstance(value.type, t.PrimitiveType)
            else None
        )
        if template is None:
            raise TypeCheckError(
                node.loc,
                f"cannot convert {t.describe(value.type)} to {t.describe(target)}",
            )
        return Typed(
            lir.Builtin(template, (value.ir,), self.program.ir_type(target)), target
        )

    #
    # Aggregates
    #

    def array(self, node: ast.ArrayExpr, expected: t.Type | None) -> Typed:
        if isinstance(expected, t.ArrayType):
            type_ = expected
            elements = tuple(self.check(e, expected.element) for e in node.elements)
        elif node.elements:
            first = self.lower(node.elements[0])
            type_ = t.ArrayType(first.type)
            rest = tuple(self.check(e, first.type) for e in node.elements[1:])
            elements = (first.ir, *rest)
        else:
            raise TypeCheckError(node.loc, "annotate the type of an empty array")
        return Typed(lir.NewArray(self.program.layout_of(type_), elements), type_)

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
            Typed(self.check(f.value, wanted[f.name]), wanted[f.name])
            if wanted
            else self.lower(f.value)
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
        return Typed(self.build(type_, node.fields, tuple(v.ir for v in values)), type_)

    def construct(self, node: ast.ConstructionExpr, expected: t.Type | None) -> Typed:
        """Build a struct; type arguments are written, expected, or read off fields."""
        declaration = self.scope.lookup_type(node.type.name, node.type.loc)
        if not isinstance(declaration, t.StructDecl):
            raise TypeCheckError(node.loc, "only a struct can be constructed")
        unique(tuple((f.name, f.loc) for f in node.fields), "field")
        declared = tuple(f.declaration for f in declaration.node.field_list)
        if {f.name for f in node.fields} != {p.name for p in declared}:
            raise TypeCheckError(
                node.loc, "construction must give exactly the declared fields"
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
                declaration.node.formals,
                tuple((patterns[n], v.type) for n, v in synthesized.items()),
                node.loc,
            )
            type_ = t.StructType(declaration, arguments)
        types = {f.name: f.type for f in self.program.fields(type_)}
        values = tuple(
            self.coerce(synthesized[f.name], types[f.name], f.loc)
            if synthesized
            else self.check(f.value, types[f.name])
            for f in node.fields
        )
        return Typed(self.build(type_, node.fields, values), type_)

    def build(
        self,
        type_: t.Type,
        fields: tuple[ast.RecordField, ...],
        values: tuple[lir.Expr, ...],
    ) -> lir.Expr:
        """Construct in layout order, but evaluate the fields in source order."""
        layout = self.program.layout_of(type_)
        order = tuple(f.name for f in self.program.fields(type_))
        if tuple(f.name for f in fields) == order:
            return lir.New(layout, values)
        temporaries = {
            f.name: lir.Local(binding_site(f.name, f.loc), v.type)
            for f, v in zip(fields, values, strict=True)
        }
        built: lir.Expr = lir.New(layout, tuple(temporaries[n] for n in order))
        for f, value in reversed(tuple(zip(fields, values, strict=True))):
            built = lir.Let(temporaries[f.name].name, value, built)
        return built

    def dot(self, node: ast.DotExpr) -> Typed:
        receiver = self.lower(node.receiver)
        fields = self.program.fields(receiver.type)
        index = next((i for i, f in enumerate(fields) if f.name == node.member), None)
        if index is None:
            raise TypeCheckError(
                node.loc, f"{t.describe(receiver.type)} has no field {node.member!r}"
            )
        type_ = fields[index].type
        layout = self.program.layout_of(receiver.type)
        return Typed(
            lir.Get(layout, index, receiver.ir, self.program.ir_type(type_)), type_
        )

    def index(self, node: ast.IndexExpr) -> Typed:
        receiver = self.lower(node.receiver)
        if not isinstance(receiver.type, t.ArrayType):
            raise TypeCheckError(
                node.loc, f"{t.describe(receiver.type)} is not an array"
            )
        element = receiver.type.element
        layout = self.program.layout_of(receiver.type)
        return Typed(
            lir.Index(
                layout,
                receiver.ir,
                self.check(node.index, INT32),
                self.program.ir_type(element),
                packed=element == builtins.BYTES.element,
            ),
            element,
        )

    #
    # Calls
    #

    def call(
        self,
        owner: t.Type,
        receiver: Typed | None,
        node: ast.MethodCallExpr | ast.StaticMethodCallExpr,
        expected: t.Type | None,
    ) -> Typed:
        method = owner.methods.get(node.method)
        if method is None:
            raise TypeCheckError(
                node.loc, f"{t.describe(owner)} has no method {node.method!r}"
            )
        if isinstance(method, t.View):
            if receiver is None or node.arguments or node.type_arguments:
                raise TypeCheckError(node.loc, f"{node.method} takes only a receiver")
            return Typed(receiver.ir, method.result)
        if method.node.has_self != (receiver is not None):
            message = (
                "instance method requires a value receiver"
                if method.node.has_self
                else "static method requires a type receiver"
            )
            raise TypeCheckError(node.loc, message)
        if receiver is not None and method.is_abstract:
            return self.dispatch(method, receiver, node)
        specialization, arguments = self.arguments(method, node, expected)
        receivers = (
            (self.coerce(receiver, method.owner, node.receiver.loc),)
            if receiver
            else ()
        )
        result = self.program.result(specialization, node.loc)
        self.program.request(specialization)
        return Typed(
            lir.Call(
                specialization.name, receivers + arguments, self.program.ir_type(result)
            ),
            result,
        )

    def arguments(
        self,
        method: t.Method,
        node: ast.MethodCallExpr | ast.StaticMethodCallExpr,
        expected: t.Type | None,
    ) -> tuple[Specialization, tuple[lir.Expr, ...]]:
        """Choose the method's type arguments, then check the call's arguments."""
        definition = method.node
        if len(node.arguments) != len(definition.params):
            raise TypeCheckError(
                node.loc,
                f"{node.method} expects {len(definition.params)} arguments, got {len(node.arguments)}",
            )
        if node.type_arguments or not definition.formals:
            if len(node.type_arguments) != len(definition.formals):
                raise TypeCheckError(
                    node.loc,
                    f"{node.method} expects {len(definition.formals)} type arguments",
                )
            specialization = Specialization(
                method, tuple(map(self.type_of, node.type_arguments))
            )
            types = self.program.parameter_types(specialization)
            return specialization, tuple(
                self.check(a, ty) for a, ty in zip(node.arguments, types, strict=True)
            )
        values = tuple(self.lower(a) for a in node.arguments)
        result = (
            ((definition.return_type, expected),)
            if definition.return_type and expected
            else ()
        )
        arguments = deduce(
            definition.formals,
            tuple(
                zip(
                    (p.type for p in definition.params),
                    (v.type for v in values),
                    strict=True,
                )
            )
            + result,
            node.loc,
        )
        specialization = Specialization(method, arguments)
        types = self.program.parameter_types(specialization)
        return specialization, tuple(
            self.coerce(v, ty, a.loc)
            for a, v, ty in zip(node.arguments, values, types, strict=True)
        )

    def dispatch(
        self,
        method: t.Method,
        receiver: Typed,
        node: ast.MethodCallExpr | ast.StaticMethodCallExpr,
    ) -> Typed:
        """Call an abstract method through the vtable its interface value holds."""
        interface = method.owner
        assert isinstance(interface, t.InterfaceType)
        specialization, arguments = self.arguments(method, node, None)
        result = self.program.result(specialization, node.loc)
        holder = self.program.layout_of(interface)
        vtable = holder + ".vtable"
        slot = abstract_methods(interface).index(method)
        signature = self.program.signature(method)
        value = lir.Local(binding_site("receiver", node.loc), lir.Ref(holder))
        callee = lir.Get(
            vtable,
            slot,
            lir.Get(holder, 1, value, lir.Ref(vtable)),
            lir.Func(signature),
        )
        call = lir.CallRef(
            signature,
            callee,
            (lir.Get(holder, 0, value, lir.Object()), *arguments),
            self.program.ir_type(result),
        )
        return Typed(lir.Let(value.name, receiver.ir, call), result)


#
# Types from syntax
#


def resolve(node: ast.Type, scope: Scope) -> t.Type:
    match node:
        case ast.PrimitiveType(name=name):
            return t.PrimitiveType(name)
        case ast.ArrayType(element=element):
            return t.ArrayType(resolve(element, scope))
        case ast.RecordType(fields=fields):
            unique(tuple((p.name, p.loc) for p in fields), "field")
            resolved = (t.Field(p.name, resolve(p.type, scope)) for p in fields)
            return t.RecordType(tuple(sorted(resolved, key=lambda f: f.name)))
        case ast.IdType(name=name, arguments=arguments):
            found = scope.lookup_type(name, node.loc)
            resolved = tuple(resolve(a, scope) for a in arguments)
            match found:
                case t.StructDecl(node=declaration) if len(resolved) == len(
                    declaration.formals
                ):
                    return t.StructType(found, resolved)
                case t.StructDecl(node=declaration):
                    raise TypeCheckError(
                        node.loc,
                        f"{name} expects {len(declaration.formals)} type arguments",
                    )
                case _ if resolved:
                    raise TypeCheckError(node.loc, f"{name} takes no type arguments")
                case t.InterfaceDecl():
                    return t.InterfaceType(found)
                case _:
                    return found
        case _:
            raise NotImplementedError()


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
            loc, f"cannot infer {', '.join(missing)}; write the type arguments"
        )
    return tuple(bound[f] for f in formals)


def bind_formals(
    pattern: ast.Type,
    actual: t.Type,
    formals: frozenset[str],
    bound: Mapping[str, t.Type],
) -> Mapping[str, t.Type]:
    match pattern, actual:
        case ast.IdType(name=name), _ if name in formals:
            return bound if name in bound else {**bound, name: actual}
        case ast.IdType(arguments=patterns), t.StructType(arguments=actuals) if len(
            patterns
        ) == len(actuals):
            return reduce(
                lambda acc, pair: bind_formals(pair[0], pair[1], formals, acc),
                zip(patterns, actuals, strict=True),
                bound,
            )
        case ast.ArrayType(element=element), t.ArrayType():
            return bind_formals(element, actual.element, formals, bound)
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

I32 = lir.Scalar("i32")
BOOL = t.PrimitiveType("Bool")
INT32 = t.PrimitiveType("Int32")
FLOAT64 = t.PrimitiveType("Float64")
TEXT = t.PrimitiveType("Text")
UNIT = t.PrimitiveType("Unit")


def binding_site(name: str, loc: Loc) -> str:
    """Name a local by where it is bound, which is unique within a function."""
    return f"{name}@{loc.span.beg.line + 1}:{loc.span.beg.column + 1}"


def undefined(operator: str, type_: t.Type, loc: Loc) -> TypeCheckError:
    return TypeCheckError(
        loc, f"operator {operator} is not defined for {t.describe(type_)}"
    )


def unique(names: tuple[tuple[str, Loc], ...], what: str) -> None:
    seen: set[str] = set()
    for name, loc in names:
        if name in seen:
            raise TypeCheckError(loc, f"duplicate {what} {name!r}")
        seen.add(name)
