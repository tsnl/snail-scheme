"""The type of each expression and pattern, from the types of its parts.

A visit function is handed the types of a node's parts and answers the node's
type, or what lowering needs to know of it. It visits nothing itself: the walk
in lower.py does, so typing and lowering go through a body together.

Where the rules leave a choice, a node takes the type its place expects (an
annotation, a parameter, a field) and makes one up when there is none. An
operator takes two values of one type; the builtins table says whether that
type has it.
"""

from collections.abc import Mapping
from dataclasses import dataclass, replace
from pathlib import Path

from . import ast, builtins, lir, modules, source, vocab
from . import types as t
from .excepts import TypeCheckError
from .scopes import (
    Builtin,
    Cast,
    Context,
    Method,
    Scope,
    bind_type_parameters,
    lookup_type,
    require_unique_names,
    resolve_result_type,
    resolve_type,
    type_names_mentioned,
)
from .source import Loc

__all__ = [
    "Call",
    "Operation",
    "Parts",
    "Signature",
    "Typer",
    "boxed_hint",
    "element_hint",
    "expect_type",
    "is_constant",
    "is_irrefutable",
    "is_literal",
    "lambda_hint",
    "literal_first",
    "literal_value",
    "record_hints",
    "written_pattern",
]


#
# Public API
#


@dataclass(frozen=True)
class Typer:
    context: Context
    module: t.Module

    @property
    def valtype(self) -> lir.ValType:
        return self.context.pointer.valtype

    #
    # Literals and operators
    #

    def visit_number(
        self, node: ast.Expr, value: int | float, expected: t.Type | None
    ) -> t.PrimitiveType:
        if isinstance(value, float):
            type_ = t.FLOAT32 if expected == t.FLOAT32 else t.FLOAT64
            fits = builtins.float_fits(value, type_.name)
        else:
            type_ = integer_type(expected)
            fits = builtins.literal_fits(value, type_.name, self.valtype)
        if not fits:
            message = f"this literal is not a {t.describe(type_)}"
            raise TypeCheckError(node.loc, "literal-out-of-range", message)
        return type_

    def visit_unary_expr(self, node: ast.UnaryExpr, operand: t.Type) -> Operation:
        template = (
            builtins.unary(node.operator, operand.name, self.valtype)
            if isinstance(operand, t.PrimitiveType)
            else None
        )
        if template is None:
            raise undefined_operator_error(node.operator, operand, node.loc)
        return Operation(template, operand)

    def visit_deref_expr(self, node: ast.DerefExpr, receiver: t.Type) -> t.Type:
        if not isinstance(receiver, t.BoxType | t.RefType):
            raise TypeCheckError(
                node.loc,
                "type-mismatch",
                f"`.*` copies out of a box, and a {t.describe(receiver)} is not one",
            )
        if self.context.is_linear(receiver.element):
            raise TypeCheckError(
                node.loc,
                "not-owned",
                f"`.*` would copy a {t.describe(receiver.element)}, which has one"
                " owner: nothing is taken through a `Ref`",
            )
        return receiver.element

    def visit_box_call(
        self, node: ast.CallExpr, operand: t.Type, unique: bool
    ) -> t.BoxType:
        return t.BoxType(operand, unique)

    def visit_fill_call(
        self, node: ast.CallExpr, hole: t.Type, value: t.Type
    ) -> t.BoxType:
        if not isinstance(hole, t.HoleType):
            message = f"`fill` fills a Hole, and a {t.describe(hole)} is not one"
            raise TypeCheckError(node.loc, "type-mismatch", message)
        expect_type(hole.element, value, node.loc)
        return t.BoxType(hole.element, unique=True)

    def visit_unbox_call(self, node: ast.CallExpr, operand: t.Type) -> t.Type:
        if not isinstance(operand, t.BoxType) or not operand.unique:
            message = f"`unbox` takes a Box, and a {t.describe(operand)} is not one"
            raise TypeCheckError(node.loc, "type-mismatch", message)
        return operand.element

    def visit_logical_expr(
        self, node: ast.BinaryExpr, left: t.Type, right: t.Type
    ) -> t.Type:
        expect_type(t.BOOL, left, node.left.loc)
        expect_type(t.BOOL, right, node.right.loc)
        return t.BOOL

    def operator_call(
        self, node: ast.BinaryExpr, left: t.Type
    ) -> ast.MethodCallExpr | None:
        """`a == b` on a type with no instruction for it is `a.eq(b)`, and
        `a != b` is `a.ne(b)`, from PartialEq."""
        if self.binary_instruction(node.operator, left) is not None:
            return None
        name = OPERATOR_METHODS.get(node.operator)
        if name is None or self.find_method(left, name, node.loc) is None:
            raise undefined_operator_error(node.operator, left, node.loc)
        return ast.MethodCallExpr(
            loc=node.loc, receiver=node.left, method=name, arguments=(node.right,)
        )

    def visit_binary_expr(
        self, node: ast.BinaryExpr, left: t.Type, right: t.Type
    ) -> Operation:
        if literal_first(node):
            expect_type(right, left, node.left.loc)
        else:
            expect_type(left, right, node.right.loc)
        found = self.binary_instruction(node.operator, left)
        if found is None:
            raise undefined_operator_error(node.operator, left, node.loc)
        return Operation(found[0], t.PrimitiveType(found[1]))

    def binary_instruction(
        self, operator: vocab.BinaryOperator, type_: t.Type
    ) -> tuple[str, vocab.PrimitiveType] | None:
        if isinstance(type_, t.PrimitiveType):
            return builtins.binary(operator, type_.name, self.valtype)
        return None

    def visit_conversion_expr(
        self, node: ast.ConversionExpr, value: t.Type
    ) -> Operation:
        target = t.PrimitiveType(node.type.name)
        # A text and the span of its bytes are laid out alike. Nothing checks
        # that the bytes are UTF-8, so only the library may write this.
        library = modules.in_library(self.module.name)
        if target == t.TEXT and value == builtins.BYTES and library:
            return Operation(None, target)
        template = (
            builtins.conversion(value.name, target.name, self.valtype)
            if isinstance(value, t.PrimitiveType)
            else None
        )
        if template is None:
            message = f"cannot convert {t.describe(value)} to {t.describe(target)}"
            raise TypeCheckError(node.loc, "invalid-conversion", message)
        return Operation(template, target)

    def visit_fmt_expr(
        self, node: ast.FmtExpr, arguments: tuple[t.Type, ...]
    ) -> tuple[Method, ...]:
        holes = len(node.pieces) - 1
        if len(arguments) != holes:
            message = f"this format holds {holes} values, but {len(arguments)} follow"
            raise TypeCheckError(node.loc, "argument-count", message)
        return tuple(
            self.display_method(written, found)
            for written, found in zip(node.arguments, arguments, strict=True)
        )

    def display_method(self, node: ast.Expr, type_: t.Type) -> Method:
        trait = self.context.prelude_trait("Display")
        found = self.context.lookup_method(
            type_, "display", node.loc, self.module, trait
        )
        if not isinstance(found, Method):
            raise TypeCheckError(
                node.loc,
                "unsatisfied-bound",
                f"{t.describe(type_)} does not implement Display, which a"
                " value in a format requires",
            )
        return found

    #
    # Control
    #

    def visit_sequence_expr(
        self, node: ast.SequenceExpr, left: t.Type, right: t.Type
    ) -> t.Type:
        if left != t.UNIT:
            raise TypeCheckError(
                node.left.loc,
                "unused-value",
                f"this {t.describe(left)} is dropped by the `;` after it;"
                " write `let _ = ... in` to drop a value",
            )
        return right

    def visit_if_expr(
        self,
        node: ast.IfExpr,
        condition: t.Type,
        consequence: t.Type,
        alternative: t.Type,
        expected: t.Type | None,
    ) -> t.Type:
        expect_type(t.BOOL, condition, node.condition.loc)
        if expected is not None:
            expect_type(expected, consequence, node.consequence.loc)
            expect_type(expected, alternative, node.alternative.loc)
        elif consequence != alternative:
            raise TypeCheckError(
                node.loc,
                "type-mismatch",
                f"branches have types {t.describe(consequence)} and"
                f" {t.describe(alternative)}",
            )
        return consequence

    def visit_let_pattern(self, pattern: ast.Pattern, init: t.Type) -> None:
        if not self.is_exhaustive(((pattern,),), (init,)):
            message = f"this pattern does not match every {t.describe(init)}"
            raise TypeCheckError(pattern.loc, "refutable-pattern", message)

    def visit_match_patterns(self, node: ast.MatchExpr, value: t.Type) -> None:
        rows = tuple((arm.pattern,) for arm in node.arms)
        for index, arm in enumerate(node.arms):
            if not self.is_useful(rows[:index], rows[index], (value,)):
                raise TypeCheckError(
                    arm.pattern.loc,
                    "unreachable-arm",
                    "this arm never matches: the arms before it take every"
                    " value it would",
                )
        if not self.is_exhaustive(rows, (value,)):
            message = f"this match does not cover every {t.describe(value)}"
            raise TypeCheckError(node.loc, "non-exhaustive-match", message)

    def visit_match_expr(
        self, node: ast.MatchExpr, arms: tuple[t.Type, ...], expected: t.Type | None
    ) -> t.Type:
        result = arms[0] if expected is None else expected
        for arm, found in zip(node.arms, arms, strict=True):
            expect_type(result, found, arm.body.loc)
        return result

    #
    # Aggregates
    #

    def visit_array_expr(
        self, node: ast.ArrayExpr, elements: tuple[t.Type, ...], expected: t.Type | None
    ) -> t.ArrayType:
        hint = element_hint(expected)
        if hint is None and not elements:
            raise TypeCheckError(
                node.loc, "missing-annotation", "annotate the type of an empty array"
            )
        element = elements[0] if hint is None else hint
        for written, found in zip(node.elements, elements, strict=True):
            expect_type(element, found, written.loc)
        return t.ArrayType(element, t.LengthType(len(elements)))

    def visit_record_expr(
        self, node: ast.RecordExpr, values: tuple[t.Type, ...], expected: t.Type | None
    ) -> t.RecordType:
        require_unique_names(tuple((f.name, f.loc) for f in node.fields), "field")
        hints = record_hints(node, expected)
        for f, found in zip(node.fields, values, strict=True):
            if f.name in hints:
                expect_type(hints[f.name], found, f.value.loc)
        fields = (t.Field(f.name, v) for f, v in zip(node.fields, values, strict=True))
        return t.RecordType(tuple(sorted(fields, key=lambda f: f.name)))

    def construction_signature(
        self, node: ast.ConstructionExpr, expected: t.Type | None, scope: Scope
    ) -> Signature:
        declaration, bound = self.constructed_declaration(node.type, expected, scope)
        if not isinstance(declaration, t.StructDecl):
            raise TypeCheckError(
                node.loc, "not-a-struct", "only a struct can be constructed"
            )
        declared = tuple(f.declaration for f in declaration.node.field_list)
        if fields_differ(node.fields, declared):
            message = "construction must give exactly the declared fields"
            raise TypeCheckError(node.loc, "field-mismatch", message)
        return constructor_signature(declaration, declared, node.fields, bound)

    def visit_construction_expr(
        self,
        node: ast.ConstructionExpr,
        signature: Signature,
        values: tuple[t.Type, ...],
    ) -> t.StructType:
        type_ = signature.result_type(node.loc)
        assert isinstance(type_, t.StructType)
        self.context.require_type_bounds(type_, node.loc)
        signature.expect_argument_types(tuple(f.value for f in node.fields), values)
        return type_

    def case_signature(
        self, node: ast.CaseExpr, expected: t.Type | None, scope: Scope
    ) -> Signature:
        declaration, bound = self.constructed_declaration(node.type, expected, scope)
        if not isinstance(declaration, t.EnumDecl):
            raise TypeCheckError(
                node.loc, "not-an-enum", f"{node.type.name} is not an enum"
            )
        case = next((c for c in declaration.node.cases if c.name == node.case), None)
        if case is None:
            raise TypeCheckError(
                node.loc, "missing-case", f"{node.type.name} has no case {node.case}"
            )
        declared = tuple(f.declaration for f in case.fields)
        if fields_differ(node.fields, declared):
            names = ", ".join(p.name for p in declared) or "none"
            message = f"{node.case} is built from exactly its fields: {names}"
            raise TypeCheckError(node.loc, "field-mismatch", message)
        return constructor_signature(declaration, declared, node.fields, bound)

    def visit_case_expr(
        self, node: ast.CaseExpr, signature: Signature, values: tuple[t.Type, ...]
    ) -> Parts:
        """The enum built, and the fields of the case in the order written."""
        type_ = signature.result_type(node.loc)
        assert isinstance(type_, t.EnumType)
        self.context.require_type_bounds(type_, node.loc)
        signature.expect_argument_types(tuple(f.value for f in node.fields), values)
        cases = self.context.cases(type_)
        tag = next(i for i, (name, _) in enumerate(cases) if name == node.case)
        fields = cases[tag][1]
        names = [f.name for f in fields]
        chosen = tuple(names.index(f.name) for f in node.fields)
        return Parts(type_, fields, chosen, tag)

    def constructed_declaration(
        self, written: ast.IdType, expected: t.Type | None, scope: Scope
    ) -> tuple[t.StructDecl | t.EnumDecl | None, Mapping[str, t.Type]]:
        """The struct or enum a construction names, and its type arguments
        where they are written or expected. A type parameter says nothing."""
        found = lookup_type(scope, written.name, written.loc)
        type_ = None if written.arguments else named_without_arguments(found, expected)
        if type_ is None:
            type_ = self.context.resolve_bounded_type(written, scope)
        if isinstance(type_, t.StructDecl | t.EnumDecl):
            return type_, {}
        if not isinstance(type_, t.StructType | t.EnumType):
            return None, {}
        formals = (f.name for f in type_.declaration.node.formals)
        return type_.declaration, dict(zip(formals, type_.arguments, strict=True))

    def visit_dot_expr(self, node: ast.DotExpr, receiver: t.Type) -> int:
        fields = self.context.fields(receiver)
        index = next((i for i, f in enumerate(fields) if f.name == node.member), None)
        if index is None:
            message = f"{t.describe(receiver)} has no field {node.member!r}"
            raise TypeCheckError(node.loc, "missing-field", message)
        return index

    def visit_index_expr(
        self, node: ast.IndexExpr, receiver: t.Type, index: t.Type
    ) -> t.Type:
        expect_type(t.USIZE, index, node.index.loc)
        if not isinstance(receiver, t.ArrayType | t.SpanType):
            raise TypeCheckError(
                node.loc, "not-an-array", f"{t.describe(receiver)} is not an array"
            )
        return receiver.element

    #
    # Closures
    #

    def lambda_parameters(
        self, node: ast.LambdaExpr, hint: t.FnType | None, scope: Scope
    ) -> tuple[t.Type, ...]:
        require_unique_names(tuple((p.name, p.loc) for p in node.params), "parameter")
        return tuple(
            self.lambda_parameter_type(p, index, hint, scope)
            for index, p in enumerate(node.params)
        )

    def lambda_parameter_type(
        self, param: ast.LambdaParam, index: int, hint: t.FnType | None, scope: Scope
    ) -> t.Type:
        if param.type is not None:
            return self.context.resolve_bounded_type(param.type, scope)
        if hint is None:
            message = f"annotate {param.name}: nothing here says its type"
            raise TypeCheckError(param.loc, "missing-annotation", message)
        return hint.params[index]

    def visit_lambda_expr(
        self, node: ast.LambdaExpr, parameters: tuple[t.Type, ...], body: t.Type
    ) -> t.FnType:
        return t.FnType(parameters, body)

    def called_closure_type(self, node: ast.CallExpr, callee: t.Type) -> t.FnType:
        if not isinstance(callee, t.FnType):
            raise TypeCheckError(
                node.loc, "not-a-closure", f"{t.describe(callee)} is not a closure"
            )
        if len(node.arguments) != len(callee.params):
            message = f"this closure takes {len(callee.params)} arguments"
            raise TypeCheckError(node.loc, "argument-count", message)
        return callee

    def visit_call_expr(
        self, node: ast.CallExpr, callee: t.FnType, arguments: tuple[t.Type, ...]
    ) -> t.Type:
        for written, parameter, found in zip(
            node.arguments, callee.params, arguments, strict=True
        ):
            expect_type(parameter, found, written.loc)
        return callee.result

    #
    # Method calls
    #

    def method_receiver_type(
        self, node: ast.MethodCallExpr, receiver: t.Type
    ) -> t.Type:
        """A method of the box itself, or else of what it holds."""
        while (
            isinstance(receiver, t.BoxType | t.RefType)
            and self.find_method(receiver, node.method, node.loc) is None
        ):
            receiver = receiver.element
        return receiver

    def trait_named_as_receiver(
        self, node: ast.StaticMethodCallExpr, scope: Scope
    ) -> t.TraitDecl | None:
        """The trait of `Trait.method(value, ...)`, which names the method
        `value.method(...)` cannot when two of the value's traits have one."""
        written = node.receiver
        trait = scope.get(written.name) if isinstance(written, ast.IdType) else None
        if not isinstance(trait, t.TraitDecl):
            return None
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
        return trait

    def find_method(
        self, owner: t.Type, name: str, loc: Loc, trait: t.TraitDecl | None = None
    ) -> Method | Builtin | Cast | None:
        return self.context.lookup_method(owner, name, loc, self.module, trait)

    def resolve_callee(
        self,
        owner: t.Type,
        node: MethodCall,
        has_receiver: bool,
        scope: Scope,
        trait: t.TraitDecl | None,
    ) -> Method | Builtin:
        found = self.find_method(owner, node.method, node.loc, trait)
        if found is None:
            message = f"{t.describe(owner)} has no method {node.method!r}"
            raise TypeCheckError(node.loc, "missing-method", message)
        if not isinstance(found, Method):
            return self.resolve_builtin_call(found, node, has_receiver, scope)
        if found.node.has_self != has_receiver:
            message = (
                "instance method requires a value receiver"
                if found.node.has_self
                else "static method requires a type receiver"
            )
            raise TypeCheckError(node.loc, "receiver-mismatch", message)
        return found

    def resolve_builtin_call(
        self, found: Builtin | Cast, node: MethodCall, has_receiver: bool, scope: Scope
    ) -> Builtin:
        type_arguments = tuple(
            self.context.resolve_bounded_type(a, scope) for a in node.type_arguments
        )
        if isinstance(found, Cast):
            found, type_arguments = self.cast_to(found, type_arguments, node), ()
        counts_differ = len(node.arguments) != len(found.params)
        if has_receiver == found.static or type_arguments or counts_differ:
            on = "its type" if found.static else "a receiver"
            message = f"{node.method} takes {on} and {len(found.params)} arguments"
            raise TypeCheckError(node.loc, "argument-count", message)
        return found

    def cast_to(
        self, found: Cast, type_arguments: tuple[t.Type, ...], node: MethodCall
    ) -> Builtin:
        if len(type_arguments) != 1:
            as_in = f"value.{node.method}::<T>()"
            message = f"{node.method} takes one type argument, as in {as_in}"
            raise TypeCheckError(node.loc, "type-argument-count", message)
        return self.resolve_cast(found, type_arguments[0], node.loc)

    def visit_builtin_call(
        self, node: MethodCall, method: Builtin, arguments: tuple[t.Type, ...]
    ) -> t.Type:
        for written, parameter, found in zip(
            node.arguments, method.params, arguments, strict=True
        ):
            expect_type(parameter, found, written.loc)
        return method.result

    def method_signature(
        self, method: Method, node: MethodCall, expected: t.Type | None, scope: Scope
    ) -> Signature:
        """A method as its caller sees it: a trait's declaration when it has
        one, in the caller's own types."""
        view = self.context.caller_declaration(method)
        if len(node.arguments) != len(view.params):
            wanted = f"{node.method} expects {len(view.params)} arguments"
            message = f"{wanted}, got {len(node.arguments)}"
            raise TypeCheckError(node.loc, "argument-count", message)
        written = {
            **self.context.declaring_module(method, view).visible,
            **dict(method.bindings),
            "Self": method.receiver,
        }
        formals = tuple(f.name for f in view.formals)
        parameters = tuple(p.type for p in view.params)
        bound = self.known_type_arguments(method, node, expected, scope)
        return Signature(formals, written, parameters, view.return_type, bound)

    def known_type_arguments(
        self, method: Method, node: MethodCall, expected: t.Type | None, scope: Scope
    ) -> Mapping[str, t.Type]:
        """A call's type arguments before its arguments are seen: the ones
        written, or what the expected type says of the result."""
        view = self.context.caller_declaration(method)
        if node.type_arguments or not view.formals:
            return self.written_type_arguments(node, method, scope)
        if view.return_type is None or expected is None:
            return {}
        formals = frozenset(f.name for f in view.formals)
        return bind_type_parameters(view.return_type, expected, formals, {})

    def written_type_arguments(
        self, node: MethodCall, method: Method, scope: Scope
    ) -> dict[str, t.Type]:
        formals = self.context.caller_declaration(method).formals
        if len(node.type_arguments) != len(formals):
            message = f"{node.method} expects {len(formals)} type arguments"
            raise TypeCheckError(node.loc, "type-argument-count", message)
        written = tuple(
            self.context.resolve_bounded_type(a, scope) for a in node.type_arguments
        )
        self.require_method_bounds(method, written, node.loc)
        return dict(zip((f.name for f in formals), written, strict=True))

    def require_method_bounds(
        self, method: Method, type_arguments: tuple[t.Type, ...], loc: Loc
    ) -> None:
        view = self.context.caller_declaration(method)
        home = self.context.declaring_module(method, view)
        self.context.require_bounds(view.formals, type_arguments, loc, home)

    def visit_method_call(
        self,
        node: MethodCall,
        method: Method,
        signature: Signature,
        arguments: tuple[t.Type, ...],
    ) -> Call:
        type_arguments = signature.type_arguments(node.loc)
        self.require_method_bounds(method, type_arguments, node.loc)
        signature.expect_argument_types(node.arguments, arguments)
        return Call(method, type_arguments, signature.result_type(node.loc))

    def resolve_cast(self, found: Cast, target: t.Type, loc: Loc) -> Builtin:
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

    #
    # Patterns
    #

    def visit_unit_pattern(self, pattern: ast.LiteralPattern, subject: t.Type) -> None:
        expect_type(subject, t.UNIT, pattern.loc)

    def visit_literal_pattern(
        self, pattern: ast.LiteralPattern, subject: t.Type, literal: t.Type
    ) -> Method | Operation:
        """What tests a value against a literal: an instruction, or for a
        text the prelude's `eq`."""
        expect_type(subject, literal, pattern.loc)
        if subject == t.TEXT:
            eq = self.find_method(t.TEXT, "eq", pattern.loc)
            assert isinstance(eq, Method)
            return eq
        found = self.binary_instruction("==", subject)
        assert found is not None
        return Operation(found[0], t.BOOL)

    def visit_case_pattern(
        self, pattern: ast.CasePattern, subject: t.Type, scope: Scope
    ) -> Parts:
        named = lookup_type(scope, pattern.type, pattern.loc)
        if not isinstance(subject, t.EnumType) or subject.declaration is not named:
            message = f"a {t.describe(subject)} is never a {pattern.type}"
            raise TypeCheckError(pattern.loc, "pattern-mismatch", message)
        require_unique_names(tuple((f.name, f.loc) for f in pattern.fields), "field")
        cases = self.context.cases(subject)
        tag = next((i for i, c in enumerate(cases) if c[0] == pattern.case), None)
        if tag is None:
            message = f"{t.describe(subject)} has no case {pattern.case}"
            raise TypeCheckError(pattern.loc, "missing-case", message)
        of = f"{pattern.type}.{pattern.case}"
        return Parts(
            subject, cases[tag][1], chosen_fields(pattern, cases[tag][1], of), tag
        )

    def visit_struct_pattern(
        self, pattern: ast.StructPattern, subject: t.Type, scope: Scope
    ) -> Parts:
        if pattern.type is None:
            if not isinstance(subject, t.RecordType):
                message = f"a {t.describe(subject)} is not a record"
                raise TypeCheckError(pattern.loc, "pattern-mismatch", message)
        elif not isinstance(
            subject, t.StructType
        ) or subject.declaration is not lookup_type(scope, pattern.type, pattern.loc):
            message = f"a {t.describe(subject)} is never a {pattern.type}"
            raise TypeCheckError(pattern.loc, "pattern-mismatch", message)
        fields = self.context.fields(subject)
        return Parts(
            subject, fields, chosen_fields(pattern, fields, t.describe(subject))
        )

    #
    # Impls
    #

    def visit_impl(self, impl: t.ImplDecl, self_type: t.Type, types: Scope) -> None:
        self.reject_overlap(impl)
        if impl.trait is None:
            return
        self.context.match_impl(impl, self_type)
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
        wanted = self.signature_shape(required, visible, trait.module)
        if wanted == self.signature_shape(d, {**types, "Self": self_type}, impl.module):
            return
        context = self.context
        scope = context.with_rigid_parameters(visible, trait.module, required.formals)
        must = f"{d.name} must take {spell_signature(required, scope)}"
        message = f"{must} to implement {trait.name}"
        raise TypeCheckError(d.loc, "signature-mismatch", message)

    def signature_shape(
        self,
        node: ast.Def,
        types: Scope,
        module: t.Module,
    ) -> tuple[object, ...]:
        """A method's signature, to compare with another's: its own type
        parameters are named by position, so their names do not matter."""
        formals = {
            f.name: self.parameter_by_position(f, index, module)
            for index, f in enumerate(node.formals)
        }
        scope = {**types, **formals}
        parameters = tuple(resolve_type(p.type, scope) for p in node.params)
        result = resolve_result_type(node, scope)
        return node.has_self, tuple(formals.values()), parameters, result

    def parameter_by_position(
        self, formal: ast.Formal, index: int, module: t.Module
    ) -> t.ParamType:
        bounds = self.context.type_parameter(formal, None, module).bounds
        ordered = tuple(sorted(bounds, key=lambda b: b.qualified))
        return t.ParamType(f"#{index}", ordered, None)

    def reject_overlap(self, later: t.ImplDecl) -> None:
        """Two impls that give one type the same method are an error when
        every type of one is a type of the other. Impls that share only some
        of their types are found when a call sees both."""
        impls = self.context.declarations.impls
        for earlier in impls[: impls.index(later)]:
            if earlier.trait is later.trait and self.impls_overlap(earlier, later):
                self.report_overlap(earlier, later)

    def impls_overlap(self, earlier: t.ImplDecl, later: t.ImplDecl) -> bool:
        names = {d.name for d in earlier.node.def_list}
        shares = any(d.name in names for d in later.node.def_list)
        if later.trait is None and not shares:
            return False
        return (
            self.context.match_impl(earlier, self.context.rigid_impl_type(later))
            is not None
            or self.context.match_impl(later, self.context.rigid_impl_type(earlier))
            is not None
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

    def is_exhaustive(
        self, rows: tuple[tuple[ast.Pattern, ...], ...], types: tuple[t.Type, ...]
    ) -> bool:
        return not self.is_useful(rows, (WILDCARD,) * len(types), types)

    def is_useful(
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
        splits = self.type_splits(first)
        if is_irrefutable(head):
            if not splits or all(is_irrefutable(r[0]) for r in rows):
                kept = tuple(r[1:] for r in rows if is_irrefutable(r[0]))
                return self.is_useful(kept, row[1:], rest)
        elif not splits:
            splits = (Split(literal=head),)
        return any(
            self.is_useful(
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

    def type_splits(self, type_: t.Type) -> tuple[Split, ...]:
        """The ways a value of the type can be made, when they can be listed."""
        match type_:
            case t.BoxType(element=element) | t.RefType(element=element):
                # A pattern meets what a box holds, not the box.
                return self.type_splits(element)
            case t.EnumType():
                cases = self.context.cases(type_)
                return tuple(Split(fields, name) for name, fields in cases)
            case t.PrimitiveType(name="Bool"):
                return Split(literal=TRUE), Split(literal=FALSE)
            case t.StructType() | t.RecordType():
                return (Split(self.context.fields(type_)),)
            case _:
                return ()


type MethodCall = ast.MethodCallExpr | ast.StaticMethodCallExpr


@dataclass(frozen=True)
class Operation:
    """An instruction and the type of its value; with no template, the
    operand is the value as it is."""

    template: str | None
    type: t.Type


@dataclass(frozen=True)
class Call:
    method: Method
    type_arguments: tuple[t.Type, ...]
    result: t.Type


@dataclass(frozen=True)
class Parts:
    """A struct, a record or one case of an enum taken apart, or put together:
    its fields, and which of them each field written stands for."""

    type: t.Type
    fields: tuple[t.Field, ...]
    chosen: tuple[int, ...]
    tag: int | None = None


@dataclass(frozen=True)
class Signature:
    """What the arguments of a call, or the fields of a construction, are
    held to: the type written for each, and the type arguments known so far.
    Each argument in turn is given what the ones before it taught, so
    `Cons { head = x, tail = Nil }` learns `T` from `x` before `Nil` needs it.

    The types are written where the callee is declared, and `written` is what
    names mean there. `answer` is what comes back: a written type, none for
    Unit, or the struct or enum being built.
    """

    formals: tuple[str, ...]
    written: Scope
    parameters: tuple[ast.Type, ...]
    answer: ast.Type | t.StructDecl | t.EnumDecl | None
    bound: Mapping[str, t.Type]

    def expected_argument_type(self, index: int) -> t.Type | None:
        parameter = self.parameters[index]
        needed = type_names_mentioned(parameter) & frozenset(self.formals)
        return self.resolve_type(parameter) if needed <= self.bound.keys() else None

    def with_argument_type(self, index: int, actual: t.Type) -> Signature:
        formals = frozenset(self.formals)
        bound = bind_type_parameters(
            self.parameters[index], actual, formals, self.bound
        )
        return replace(self, bound=bound)

    def type_arguments(self, loc: Loc) -> tuple[t.Type, ...]:
        missing = tuple(f for f in self.formals if f not in self.bound)
        if missing:
            message = f"cannot infer {', '.join(missing)}; write the type arguments"
            raise TypeCheckError(loc, "cannot-infer", message)
        return tuple(self.bound[f] for f in self.formals)

    def resolve_type(self, node: ast.Type) -> t.Type:
        return resolve_type(node, {**self.written, **self.bound})

    def expect_argument_types(
        self, nodes: tuple[ast.Expr, ...], found: tuple[t.Type, ...]
    ) -> None:
        for node, parameter, type_ in zip(nodes, self.parameters, found, strict=True):
            expect_type(self.resolve_type(parameter), type_, node.loc)

    def result_type(self, loc: Loc) -> t.Type:
        arguments = self.type_arguments(loc)
        match self.answer:
            case t.StructDecl():
                return t.StructType(self.answer, arguments)
            case t.EnumDecl():
                return t.EnumType(self.answer, arguments)
            case None:
                return t.UNIT
            case _:
                return self.resolve_type(self.answer)


def expect_type(expected: t.Type, found: t.Type, loc: Loc) -> None:
    if found != expected:
        message = f"expected {t.describe(expected)}, found {t.describe(found)}"
        raise TypeCheckError(loc, "type-mismatch", message)


def spell_signature(node: ast.Def, scope: Scope) -> str:
    parameters = ", ".join(t.describe(resolve_type(p.type, scope)) for p in node.params)
    return f"({parameters}) -> {t.describe(resolve_result_type(node, scope))}"


def boxed_hint(expected: t.Type | None) -> t.Type | None:
    return expected.element if isinstance(expected, t.BoxType) else None


def element_hint(expected: t.Type | None) -> t.Type | None:
    return expected.element if isinstance(expected, t.ArrayType) else None


def record_hints(node: ast.RecordExpr, expected: t.Type | None) -> Mapping[str, t.Type]:
    """The type each field is expected to have, when the record expected has
    exactly the fields written."""
    if not isinstance(expected, t.RecordType):
        return {}
    hints = {f.name: f.type for f in expected.fields}
    return hints if set(hints) == {f.name for f in node.fields} else {}


def lambda_hint(node: ast.LambdaExpr, expected: t.Type | None) -> t.FnType | None:
    if isinstance(expected, t.FnType) and len(expected.params) == len(node.params):
        return expected
    return None


def literal_first(node: ast.BinaryExpr) -> bool:
    """`0 == n`: a literal has no effects, so its type can come second."""
    return is_literal(node.left) and not is_literal(node.right)


#
# Operators and construction
#


OPERATOR_METHODS: Mapping[str, str] = {"==": "eq", "!=": "ne"}


def integer_type(expected: t.Type | None) -> t.PrimitiveType:
    if isinstance(expected, t.PrimitiveType) and expected.name in builtins.INTEGERS:
        return expected
    return t.INT32


def undefined_operator_error(operator: str, type_: t.Type, loc: Loc) -> TypeCheckError:
    return TypeCheckError(
        loc,
        "undefined-operator",
        f"operator {operator} is not defined for {t.describe(type_)}",
    )


def fields_differ(
    written: tuple[ast.RecordField, ...], declared: tuple[ast.Param, ...]
) -> bool:
    return {f.name for f in written} != {p.name for p in declared}


def constructor_signature(
    declaration: t.StructDecl | t.EnumDecl,
    declared: tuple[ast.Param, ...],
    written: tuple[ast.RecordField, ...],
    bound: Mapping[str, t.Type],
) -> Signature:
    require_unique_names(tuple((f.name, f.loc) for f in written), "field")
    types = {p.name: p.type for p in declared}
    formals = tuple(f.name for f in declaration.node.formals)
    parameters = tuple(types[f.name] for f in written)
    return Signature(
        formals, declaration.module.visible, parameters, declaration, bound
    )


def named_without_arguments(
    found: t.Type | t.Declaration, expected: t.Type | None
) -> t.Type | t.StructDecl | t.EnumDecl | None:
    """A generic struct or enum named without its arguments: the expected
    type when it is one of it, and else the declaration, whose arguments are
    read off the fields. None for any other name."""
    if not isinstance(found, t.StructDecl | t.EnumDecl) or not found.node.formals:
        return None
    if isinstance(expected, t.StructType | t.EnumType):
        return expected if expected.declaration is found else found
    return found


def chosen_fields(
    pattern: ast.StructPattern | ast.CasePattern, fields: tuple[t.Field, ...], of: str
) -> tuple[int, ...]:
    names = [f.name for f in fields]
    for f in pattern.fields:
        if f.name not in names:
            raise TypeCheckError(
                f.loc, "missing-field", f"{of} has no field {f.name!r}"
            )
    return tuple(names.index(f.name) for f in pattern.fields)


#
# Patterns
#


@dataclass(frozen=True)
class Split:
    """One way to make a value: one case of an enum, the one way a struct or
    a record is made, or being what a literal is."""

    fields: tuple[t.Field, ...] = ()
    case: str | None = None
    literal: ast.Pattern | None = None

    @property
    def types(self) -> tuple[t.Type, ...]:
        return tuple(f.type for f in self.fields)

    def open(self, pattern: ast.Pattern) -> tuple[ast.Pattern, ...] | None:
        """A pattern's own patterns for the parts of a value made this way,
        or None when the pattern does not match such a value."""
        if is_irrefutable(pattern):
            return (WILDCARD,) * len(self.fields)
        if self.literal is not None:
            return () if matches_literal(pattern, self.literal) else None
        if isinstance(pattern, ast.CasePattern) and pattern.case != self.case:
            return None
        if isinstance(pattern, ast.CasePattern | ast.StructPattern):
            return tuple(field_pattern(pattern, f.name) for f in self.fields)
        return None


def matches_literal(pattern: ast.Pattern, literal: ast.Pattern) -> bool:
    return is_irrefutable(pattern) or (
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


def is_irrefutable(pattern: ast.Pattern) -> bool:
    return isinstance(pattern, ast.WildcardPattern | ast.BindPattern) or (
        isinstance(pattern, ast.LiteralPattern)
        and isinstance(pattern.value, ast.ParenExpr)
    )


def field_pattern(
    pattern: ast.StructPattern | ast.CasePattern, name: str
) -> ast.Pattern:
    for f in pattern.fields:
        if f.name == name:
            return written_pattern(f)
    return ast.WildcardPattern(loc=pattern.loc)


def written_pattern(f: ast.FieldPattern) -> ast.Pattern:
    """`{ x }` binds the field `x` to the name `x`."""
    return f.pattern or ast.BindPattern(loc=f.loc, name=f.name)


# Where a pattern the checker makes up stands: it is never reported.
ANYWHERE = Loc(
    source.File(Path("<checker>"), ""),
    source.Span(source.Cursor(0, 0, 0), source.Cursor(0, 0, 0)),
)


WILDCARD = ast.WildcardPattern(loc=ANYWHERE)
TRUE = ast.LiteralPattern(loc=ANYWHERE, value=ast.BoolExpr(loc=ANYWHERE, value=True))
FALSE = ast.LiteralPattern(loc=ANYWHERE, value=ast.BoolExpr(loc=ANYWHERE, value=False))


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
