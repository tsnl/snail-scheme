"""Parse Snail source into immutable syntax nodes."""

import re
from dataclasses import dataclass, field, replace
from typing import cast

import tree_sitter
import tree_sitter_snail

from . import ast, source, vocab
from .excepts import UserError

__all__ = ["ParseError", "Parser"]


#
# Public API
#


class ParseError(UserError):
    pass


@dataclass(frozen=True)
class Parser:
    """Reuse one Tree-sitter parser across independent source files."""

    tree_sitter_parser: tree_sitter.Parser = field(
        default_factory=lambda: tree_sitter.Parser(
            tree_sitter.Language(tree_sitter_snail.language())
        )
    )

    def parse(self, source: source.File) -> ast.File:
        """Parse the supplied text without performing file I/O."""
        root = self.tree_sitter_parser.parse(source.text.encode("utf-8")).root_node
        builder = Builder(source, source.text.encode("utf-8"), doc_comments(root))
        check_syntax(root, builder)
        result = builder.build(root)
        if not isinstance(result, ast.File):
            raise NotImplementedError()
        return result


#
# Syntax validation and AST construction
#


def doc_comments(root: tree_sitter.Node) -> tuple[tree_sitter.Node, ...]:
    """Every doc comment in the tree; as extras, they may sit at any depth."""
    found: list[tree_sitter.Node] = []
    pending = [root]
    while pending:
        node = pending.pop()
        if node.type in ("module_doc", "definition_doc"):
            found.append(node)
        pending.extend(node.children)
    return tuple(sorted(found, key=lambda n: n.start_byte))


def check_syntax(root: tree_sitter.Node, builder: Builder) -> None:
    """Raise a located error for the first invalid or missing node.

    The innermost one is reported: an error node may hold all the parser gave
    up on, a whole def, with a smaller one inside it nearer the mistake.
    """
    if not root.has_error:
        return
    for child in root.children:
        check_syntax(child, builder)
    if root.is_missing:
        message = f"expected {root.type}"
    elif root.is_error and not root.named_children:
        # Nothing but tokens the parser had to skip.
        message = f"unexpected {builder.text(root)}"
    else:
        message = "invalid syntax"
    raise ParseError(builder.loc(root), "invalid-syntax", message)


@dataclass(frozen=True)
class Fields:
    """The fields of one Tree-sitter node, as text or as syntax nodes."""

    builder: Builder
    node: tree_sitter.Node

    @property
    def loc(self) -> source.Loc:
        return self.builder.loc(self.node)

    @property
    def kind(self) -> str:
        return self.node.type

    def own_text(self) -> str:
        return self.builder.text(self.node)

    def docs(self) -> tuple[str, ...]:
        return self.builder.docs(self.node)

    def trailing_comma(self, name: str | None = None) -> bool:
        within = self.node if name is None else self.raw(name)
        return (
            within is not None
            and within.child_by_field_name("trailing_comma") is not None
        )

    def items[T: ast.BaseNode](self, name: str, cls: type[T]) -> tuple[T, ...]:
        """The named children of a field that holds a list, if it is there."""
        within = self.raw(name)
        return (
            () if within is None else Fields(self.builder, within).named_children(cls)
        )

    def named_children[T: ast.BaseNode](self, cls: type[T]) -> tuple[T, ...]:
        return tuple(self.builder.build_as(n, cls) for n in self.node.named_children)

    def raw(self, name: str) -> tree_sitter.Node | None:
        return self.node.child_by_field_name(name)

    def required(self, name: str) -> tree_sitter.Node:
        result = self.raw(name)
        if result is None:
            raise NotImplementedError()
        return result

    def text(self, name: str) -> str:
        return self.builder.text(self.required(name))

    def child[T: ast.BaseNode](self, name: str, cls: type[T]) -> T:
        return self.builder.build_as(self.required(name), cls)

    def optional_child[T: ast.BaseNode](self, name: str, cls: type[T]) -> T | None:
        value = self.raw(name)
        return self.builder.build_as(value, cls) if value is not None else None

    def children[T: ast.BaseNode](self, name: str, cls: type[T]) -> tuple[T, ...]:
        found = self.node.children_by_field_name(name)
        return tuple(self.builder.build_as(n, cls) for n in found)

    def formals(self) -> tuple[ast.Formal, ...]:
        written = self.raw("formals")
        if written is None:
            return ()
        found = written.children_by_field_name("formal")
        return tuple(self.builder.build_as(n, ast.Formal) for n in found)

    def derives(self) -> tuple[ast.IdType, ...]:
        return tuple(
            self.builder.build_as(trait, ast.IdType)
            for attribute in self.node.children_by_field_name("attribute")
            for trait in attribute.children_by_field_name("trait")
        )


@dataclass(frozen=True)
class Builder:
    """Build syntax nodes; `notes` holds every doc comment, in source order."""

    file: source.File
    data: bytes
    notes: tuple[tree_sitter.Node, ...]

    def build(self, node: tree_sitter.Node) -> ast.BaseNode:
        of, kind = Fields(self, node), node.type
        if kind.endswith("_expr") or kind in EXPRESSION_PARTS:
            return self.build_expr(of)
        if kind.endswith("_pattern") or kind in PATTERNS:
            return self.build_pattern(of)
        if kind.endswith("_type") or kind in TYPES:
            return self.build_type(of)
        return self.build_declaration(of)

    def build_declaration(self, of: Fields) -> ast.BaseNode:
        match of.kind:
            case "file":
                return self.build_file(of)
            case "constant":
                return ast.Constant(
                    loc=of.loc,
                    docs=of.docs(),
                    name=of.text("name"),
                    type=of.child("type", ast.Type),
                    value=of.child("value", ast.Expr),
                )
            case "struct":
                return ast.Struct(
                    loc=of.loc,
                    formals=of.formals(),
                    formals_trailing_comma=of.trailing_comma("formals"),
                    docs=of.docs(),
                    derives=of.derives(),
                    name=of.text("name"),
                    field_list=of.children("field", ast.Field),
                )
            case "enum":
                return ast.Enum(
                    loc=of.loc,
                    formals=of.formals(),
                    formals_trailing_comma=of.trailing_comma("formals"),
                    docs=of.docs(),
                    derives=of.derives(),
                    name=of.text("name"),
                    cases=of.children("case", ast.EnumCase),
                )
            case "enum_case":
                return ast.EnumCase(
                    loc=of.loc,
                    name=of.text("name"),
                    fields=of.children("field", ast.Field),
                )
            case "trait":
                return ast.Trait(
                    loc=of.loc,
                    docs=of.docs(),
                    name=of.text("name"),
                    supers=of.children("super", ast.Type),
                    body=of.children("body", ast.Def),
                )
            case "impl":
                return ast.Impl(
                    loc=of.loc,
                    formals=of.formals(),
                    formals_trailing_comma=of.trailing_comma("formals"),
                    docs=of.docs(),
                    trait=of.optional_child("trait", ast.Type),
                    type=of.child("type", ast.Type),
                    def_list=of.children("def_list", ast.Def),
                )
            case "formal":
                return ast.Formal(
                    loc=of.loc,
                    name=of.text("name"),
                    bounds=of.children("bound", ast.Type),
                    type=of.optional_child("type", ast.Type),
                )
            case "field_decl":
                return ast.Field(
                    loc=of.loc,
                    docs=of.docs(),
                    declaration=of.child("declaration", ast.Param),
                )
            case "def" | "extern_def" | "abstract_def":
                return self.build_def(of)
            case "param":
                return ast.Param(
                    loc=of.loc, name=of.text("name"), type=of.child("type", ast.Type)
                )
            case _:
                raise NotImplementedError()

    def build_expr(self, of: Fields) -> ast.BaseNode:
        built = (
            self.build_value(of) or self.build_control(of) or self.build_operation(of)
        )
        if built is None:
            raise NotImplementedError()
        return built

    def build_value(self, of: Fields) -> ast.BaseNode | None:
        """Literals, names, and what builds a value out of others."""
        match of.kind:
            case "case_expr":
                return ast.CaseExpr(
                    loc=of.loc,
                    type=of.child("type", ast.IdType),
                    case=of.text("case"),
                    fields=of.children("field", ast.RecordField),
                    trailing_comma=of.trailing_comma(),
                )
            case "int_expr":
                return ast.IntExpr(loc=of.loc, value=int(of.text("value")))
            case "float_expr":
                return ast.FloatExpr(loc=of.loc, value=float(of.text("value")))
            case "string_expr":
                return ast.StringExpr(
                    loc=of.loc, value=self.string(of.text("value"), of.loc)
                )
            case "bool_expr":
                return ast.BoolExpr(loc=of.loc, value=of.text("value") == "true")
            case "lid_expr":
                return ast.LidExpr(loc=of.loc, name=of.text("name"))
            case "array_expr":
                return ast.ArrayExpr(
                    loc=of.loc,
                    elements=of.children("element", ast.Expr),
                    trailing_comma=of.trailing_comma(),
                )
            case "record_expr":
                return ast.RecordExpr(
                    loc=of.loc,
                    fields=of.named_children(ast.RecordField),
                    trailing_comma=of.trailing_comma(),
                )
            case "record_field":
                return ast.RecordField(
                    loc=of.loc, name=of.text("name"), value=of.child("value", ast.Expr)
                )
            case "paren_expr":
                return ast.ParenExpr(
                    loc=of.loc, value=of.optional_child("value", ast.Expr)
                )
            case "lambda_expr":
                return ast.LambdaExpr(
                    loc=of.loc,
                    params=of.children("param", ast.LambdaParam),
                    body=of.child("body", ast.Expr),
                )
            case "lambda_param":
                return ast.LambdaParam(
                    loc=of.loc,
                    name=of.text("name"),
                    type=of.optional_child("type", ast.Type),
                )
            case "construction_expr":
                return ast.ConstructionExpr(
                    loc=of.loc,
                    type=of.child("type", ast.IdType),
                    fields=of.children("field", ast.RecordField),
                    trailing_comma=of.trailing_comma(),
                )
            case _:
                return None

    def build_control(self, of: Fields) -> ast.BaseNode | None:
        match of.kind:
            case "match_expr":
                return ast.MatchExpr(
                    loc=of.loc,
                    value=of.child("value", ast.Expr),
                    arms=of.children("arm", ast.MatchArm),
                )
            case "match_arm":
                return ast.MatchArm(
                    loc=of.loc,
                    pattern=of.child("pattern", ast.Pattern),
                    body=of.child("body", ast.Expr),
                )
            case "let_expr":
                return ast.LetExpr(
                    loc=of.loc,
                    pattern=of.child("pattern", ast.Pattern),
                    type=of.optional_child("type", ast.Type),
                    init=of.child("init", ast.Expr),
                    body=of.child("body", ast.Expr),
                )
            case "if_expr":
                return ast.IfExpr(
                    loc=of.loc,
                    condition=of.child("condition", ast.Expr),
                    consequence=of.child("consequence", ast.Expr),
                    alternative=of.child("alternative", ast.Expr),
                )
            case "sequence_expr":
                return ast.SequenceExpr(
                    loc=of.loc,
                    left=of.child("left", ast.Expr),
                    right=of.child("right", ast.Expr),
                )
            case _:
                return None

    def build_operation(self, of: Fields) -> ast.BaseNode | None:
        """Calls, reads out of a value, and operators."""
        match of.kind:
            case "call_expr":
                return ast.CallExpr(
                    loc=of.loc,
                    callee=of.child("callee", ast.Expr),
                    arguments=of.items("arguments", ast.Expr),
                    arguments_trailing_comma=of.trailing_comma("arguments"),
                )
            case "conversion_expr":
                return ast.ConversionExpr(
                    loc=of.loc,
                    type=of.child("type", ast.PrimitiveType),
                    value=of.child("value", ast.Expr),
                )
            case "fmt_expr":
                return ast.FmtExpr(
                    loc=of.loc,
                    pieces=self.format(
                        of.text("format"), self.loc(of.required("format"))
                    ),
                    arguments=of.children("argument", ast.Expr),
                    trailing_comma=of.trailing_comma(),
                )
            case "method_call_expr":
                return ast.MethodCallExpr(
                    loc=of.loc,
                    type_arguments=of.items("type_arguments", ast.Type),
                    type_arguments_trailing_comma=of.trailing_comma("type_arguments"),
                    receiver=of.child("receiver", ast.Expr),
                    method=of.text("method"),
                    arguments=of.items("arguments", ast.Expr),
                    arguments_trailing_comma=of.trailing_comma("arguments"),
                )
            case "static_method_call_expr":
                receiver = of.child("receiver", ast.Type)
                if is_arc(receiver) and of.text("method") == "new":
                    return self.boxed(of)
                assert isinstance(
                    receiver, ast.IdType | ast.PrimitiveType | ast.ArrayType
                )
                return ast.StaticMethodCallExpr(
                    loc=of.loc,
                    type_arguments=of.items("type_arguments", ast.Type),
                    type_arguments_trailing_comma=of.trailing_comma("type_arguments"),
                    receiver=receiver,
                    method=of.text("method"),
                    arguments=of.items("arguments", ast.Expr),
                    arguments_trailing_comma=of.trailing_comma("arguments"),
                )
            case "index_expr":
                return ast.IndexExpr(
                    loc=of.loc,
                    receiver=of.child("receiver", ast.Expr),
                    index=of.child("index", ast.Expr),
                )
            case "dot_expr":
                return ast.DotExpr(
                    loc=of.loc,
                    receiver=of.child("receiver", ast.Expr),
                    member=of.text("member"),
                )
            case "deref_expr":
                return ast.DerefExpr(
                    loc=of.loc, receiver=of.child("receiver", ast.Expr)
                )
            case "unary_expr" if of.text("operator") == "*":
                return copy_of(of.child("operand", ast.Expr))
            case "unary_expr":
                return ast.UnaryExpr(
                    loc=of.loc,
                    operator=cast(vocab.UnaryOperator, of.text("operator")),
                    operand=of.child("operand", ast.Expr),
                )
            case "binary_expr":
                return ast.BinaryExpr(
                    loc=of.loc,
                    left=of.child("left", ast.Expr),
                    operator=cast(vocab.BinaryOperator, of.text("operator")),
                    right=of.child("right", ast.Expr),
                )
            case _:
                return None

    def build_pattern(self, of: Fields) -> ast.BaseNode:
        match of.kind:
            case "pattern":
                return self.build(of.node.named_children[0])
            case "hole":
                return ast.WildcardPattern(loc=of.loc)
            case "lid":
                return ast.BindPattern(loc=of.loc, name=of.own_text())
            case "literal_pattern":
                return ast.LiteralPattern(
                    loc=of.loc, value=self.literal(of.node, of.loc)
                )
            case "case_pattern":
                return ast.CasePattern(
                    loc=of.loc,
                    type=of.text("type"),
                    case=of.text("case"),
                    fields=of.children("field", ast.FieldPattern),
                    trailing_comma=of.trailing_comma(),
                )
            case "struct_pattern" | "record_pattern":
                return ast.StructPattern(
                    loc=of.loc,
                    type=of.text("type") if of.kind == "struct_pattern" else None,
                    fields=of.children("field", ast.FieldPattern),
                    trailing_comma=of.trailing_comma(),
                )
            case "field_pattern":
                return ast.FieldPattern(
                    loc=of.loc,
                    name=of.text("name"),
                    pattern=of.optional_child("pattern", ast.Pattern),
                )
            case _:
                raise NotImplementedError()

    def build_type(self, of: Fields) -> ast.BaseNode:
        match of.kind:
            case "fn_type":
                return ast.FnType(
                    loc=of.loc,
                    params=of.children("param", ast.Type),
                    result=of.child("result", ast.Type),
                )
            case "id_type" | "tid":
                return self.build_named_type(of)
            case "primitive_type":
                return ast.PrimitiveType(
                    loc=of.loc, name=cast(vocab.PrimitiveType, of.own_text())
                )
            case "record_type":
                return ast.RecordType(
                    loc=of.loc,
                    fields=of.named_children(ast.Param),
                    trailing_comma=of.trailing_comma(),
                )
            case "box_type":
                return ast.BoxType(loc=of.loc, element=of.child("element", ast.Type))
            case "const":
                written = of.text("value")
                return ast.Const(
                    loc=of.loc, value=int(written) if written.isdecimal() else written
                )
            case _:
                raise NotImplementedError()

    def build_file(self, of: Fields) -> ast.File:
        children = of.node.named_children
        docs = tuple(self.note(n) for n in self.notes if n.type == "module_doc")
        return ast.File(
            loc=of.loc,
            docs=docs,
            definitions=tuple(self.definition(n) for n in children if is_definition(n)),
            constants=tuple(
                self.build_as(n, ast.Constant) for n in children if n.type == "constant"
            ),
            exports=tuple(self.export(n) for n in children if n.type == "export"),
            imports=tuple(
                self.import_group(group)
                for n in children
                if n.type == "import"
                for group in n.children_by_field_name("group")
            ),
        )

    def definition(
        self, node: tree_sitter.Node
    ) -> ast.Struct | ast.Enum | ast.Trait | ast.Impl:
        built = self.build(node)
        assert isinstance(built, ast.Struct | ast.Enum | ast.Trait | ast.Impl)
        return built

    def export(self, node: tree_sitter.Node) -> ast.Export:
        return ast.Export(loc=self.loc(node), names=self.names(node))

    def import_group(self, group: tree_sitter.Node) -> ast.Import:
        module = group.child_by_field_name("module") or group
        return ast.Import(
            loc=self.loc(group), module=self.text(module), names=self.names(group)
        )

    def build_def(self, of: Fields) -> ast.Def:
        link_name = None
        if of.kind == "extern_def":
            link_name = self.string(of.text("link_name"), of.loc)
        return ast.Def(
            loc=of.loc,
            link_name=link_name,
            formals=of.formals(),
            formals_trailing_comma=of.trailing_comma("formals"),
            docs=of.docs(),
            name=of.text("name"),
            has_self=of.required("params").child_by_field_name("self") is not None,
            params=of.items("params", ast.Param),
            params_trailing_comma=of.trailing_comma("params"),
            return_type=of.optional_child("return_type", ast.Type),
            body=of.optional_child("body", ast.Expr),
        )

    def boxed(self, of: Fields) -> ast.UnaryExpr:
        """`Arc.new(e)`: the value of `e` in a new box."""
        arguments = of.items("arguments", ast.Expr)
        if len(arguments) != 1:
            raise ParseError(of.loc, "argument-count", "Arc.new takes one value")
        return ast.UnaryExpr(loc=of.loc, operator="&", operand=arguments[0])

    def build_named_type(self, of: Fields) -> ast.IdType | ast.ArrayType | ast.BoxType:
        name = of.text("name") if of.kind == "id_type" else of.own_text()
        arguments = of.items("arguments", ast.Type)
        if name in ("Arr", "Span"):
            return self.array_type(name, arguments, of.loc)
        if name == "Arc" and len(arguments) == 1:
            return ast.BoxType(loc=of.loc, element=arguments[0])
        return ast.IdType(
            loc=of.loc,
            name=name,
            arguments=arguments,
            arguments_trailing_comma=of.trailing_comma("arguments"),
        )

    def array_type(
        self, name: str, arguments: tuple[ast.Type, ...], loc: source.Loc
    ) -> ast.ArrayType:
        """`Arr<T, n>`, an array of `n` values, or `Span<T>`, a view of any
        count. They are spelled as generic types and are builtin."""
        match name, arguments:
            case "Arr", (element, ast.Const() as length) if not isinstance(
                element, ast.Const
            ):
                return ast.ArrayType(loc=loc, element=element, length=length)
            case "Span", (element,) if not isinstance(element, ast.Const):
                return ast.ArrayType(loc=loc, element=element)
            case "Arr", _:
                takes = "an element type and a length, as in Arr<Int32, 3>"
            case _:
                takes = "an element type, as in Span<Int32>"
        raise ParseError(loc, "type-argument-count", f"{name} takes {takes}")

    def literal(self, node: tree_sitter.Node, loc: source.Loc) -> ast.Expr:
        """The expression a literal pattern compares with."""
        value = node.child_by_field_name("value")
        if value is None:
            return ast.ParenExpr(loc=loc)
        sign = -1 if node.child_by_field_name("negative") is not None else 1
        text = self.text(value)
        match value.type:
            case "int_literal":
                return ast.IntExpr(loc=loc, value=sign * int(text))
            case "float_literal":
                return ast.FloatExpr(loc=loc, value=sign * float(text))
            case "string_literal":
                return ast.StringExpr(loc=loc, value=self.string(text, loc))
            case _:
                return ast.BoolExpr(loc=loc, value=text == "true")

    def string(self, text: str, loc: source.Loc) -> str:
        """A string literal's value. Its escapes are `\\n`, `\\r`, `\\t`, `\\0`,
        `\\\\`, `\\"`, and `\\u{1F40C}` for the Unicode scalar value in the braces."""
        return ESCAPE.sub(lambda found: self.escaped(found.group(1), loc), text[1:-1])

    def escaped(self, escape: str, loc: source.Loc) -> str:
        if escape in ESCAPES:
            return ESCAPES[escape]
        code = int(escape[2:-1], 16) if len(escape) > 1 else -1
        if not (0 <= code < 0xD800 or 0xE000 <= code <= 0x10FFFF):
            raise ParseError(loc, "invalid-escape", f"invalid string escape \\{escape}")
        return chr(code)

    def format(self, text: str, loc: source.Loc) -> tuple[str, ...]:
        """The text around a format's holes: `{}` is a hole, and `{{` and `}}`
        are braces."""
        pieces = [""]
        for part in FORMAT.split(self.string(text, loc)):
            if part == "{}":
                pieces.append("")
            elif part in ("{{", "}}"):
                pieces[-1] += part[0]
            elif "{" in part or "}" in part:
                raise ParseError(
                    loc,
                    "invalid-format",
                    "a format holds a value with `{}`; write `{{` or `}}` for a brace",
                )
            else:
                pieces[-1] += part
        return tuple(pieces)

    def names(self, node: tree_sitter.Node) -> tuple[str, ...]:
        return tuple(self.text(n) for n in node.children_by_field_name("name"))

    def docs(self, node: tree_sitter.Node) -> tuple[str, ...]:
        """The run of `##` lines right before a node, with nothing else between
        but the brace or comma that opens a field: `## doc` then `, y: T`."""
        run: list[tree_sitter.Node] = []
        end = node.start_byte
        for doc in reversed(self.notes):
            if doc.end_byte > end:
                continue
            between = self.data[doc.end_byte : end].strip()
            if doc.type != "definition_doc" or between not in (b"", b"{", b","):
                break
            run.append(doc)
            end = doc.start_byte
        return tuple(self.note(doc) for doc in reversed(run))

    def note(self, doc: tree_sitter.Node) -> str:
        # Strip the marker and at most one conventional separating space.
        return self.text(doc)[2:].removeprefix(" ")

    def build_as[T: ast.BaseNode](self, node: tree_sitter.Node, cls: type[T]) -> T:
        value = self.build(node)
        if not isinstance(value, cls):
            raise NotImplementedError()
        return value

    def loc(self, node: tree_sitter.Node) -> source.Loc:
        return source.Loc(
            self.file,
            source.Span(
                source.Cursor(
                    node.start_byte, node.start_point.row, node.start_point.column
                ),
                source.Cursor(node.end_byte, node.end_point.row, node.end_point.column),
            ),
        )

    @staticmethod
    def text(node: tree_sitter.Node) -> str:
        assert node.text is not None
        return node.text.decode("utf-8")


#
# Boxes
#


def is_arc(type_: ast.Type) -> bool:
    """Whether a type is written `Arc`, with its element or without."""
    return isinstance(type_, ast.BoxType) or (
        isinstance(type_, ast.IdType) and type_.name == "Arc" and not type_.arguments
    )


#
# Copies
#


def copy_of(operand: ast.Expr) -> ast.Expr:
    """`*e`: `e`, with the variable it starts from marked as copied. `*x.f(y)`
    copies `x`, since a copy of what a call answers would copy nothing."""
    match operand:
        case ast.LidExpr():
            return replace(operand, copy=True)
        case ast.ParenExpr(value=value) if value is not None:
            return replace(operand, value=copy_of(value))
        case ast.CallExpr(callee=callee):
            return replace(operand, callee=copy_of(callee))
        case (
            ast.DotExpr(receiver=receiver)
            | ast.DerefExpr(receiver=receiver)
            | ast.IndexExpr(receiver=receiver)
            | ast.MethodCallExpr(receiver=receiver)
        ):
            return replace(operand, receiver=copy_of(receiver))
        case _:
            message = "`*` copies a variable, or a part of one"
            raise ParseError(operand.loc, "invalid-syntax", message)


#
# String escapes and formats
#


def is_definition(node: tree_sitter.Node) -> bool:
    return node.type in ("struct", "enum", "trait", "impl")


EXPRESSION_PARTS = ("match_arm", "record_field", "lambda_param")
PATTERNS = ("pattern", "hole", "lid")
TYPES = ("tid", "const")

FORMAT = re.compile(r"(\{\{|\}\}|\{\})")
ESCAPE = re.compile(r"\\(u\{[0-9a-fA-F]{1,6}\}|.)")
ESCAPES = {"n": "\n", "r": "\r", "t": "\t", "0": "\0", "\\": "\\", '"': '"'}
