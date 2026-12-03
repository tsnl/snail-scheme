"""Parse Snail source into immutable syntax nodes."""

import re
from dataclasses import dataclass, field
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
class Builder:
    """Build syntax nodes; `notes` holds every doc comment, in source order."""

    file: source.File
    data: bytes
    notes: tuple[tree_sitter.Node, ...]

    def build(self, node: tree_sitter.Node) -> ast.BaseNode:
        loc = self.loc(node)

        kind = node.type

        def raw(name: str) -> tree_sitter.Node | None:
            return node.child_by_field_name(name)

        def required(name: str) -> tree_sitter.Node:
            result = raw(name)
            if result is None:
                raise NotImplementedError()
            return result

        def text(name: str) -> str:
            return self.text(required(name))

        def child[T: ast.BaseNode](name: str, cls: type[T]) -> T:
            return self.build_as(required(name), cls)

        def optional_child[T: ast.BaseNode](name: str, cls: type[T]) -> T | None:
            value = raw(name)
            return self.build_as(value, cls) if value is not None else None

        def children[T: ast.BaseNode](name: str, cls: type[T]) -> tuple[T, ...]:
            return tuple(
                self.build_as(n, cls) for n in node.children_by_field_name(name)
            )

        def formals() -> tuple[ast.Formal, ...]:
            n = raw("formals")
            return (
                tuple(
                    self.build_as(c, ast.Formal)
                    for c in n.children_by_field_name("formal")
                )
                if n
                else ()
            )

        match kind:
            case "file":
                return ast.File(
                    loc=loc,
                    docs=tuple(
                        self.note(n) for n in self.notes if n.type == "module_doc"
                    ),
                    definitions=tuple(
                        cast(
                            ast.Struct | ast.Enum | ast.Trait | ast.Impl, self.build(n)
                        )
                        for n in node.named_children
                        if n.type in ("struct", "enum", "trait", "impl")
                    ),
                    constants=tuple(
                        self.build_as(n, ast.Constant)
                        for n in node.named_children
                        if n.type == "constant"
                    ),
                    exports=tuple(
                        ast.Export(loc=self.loc(n), names=self.names(n))
                        for n in node.named_children
                        if n.type == "export"
                    ),
                    imports=tuple(
                        ast.Import(
                            loc=self.loc(g),
                            module=self.text(g.child_by_field_name("module") or g),
                            names=self.names(g),
                        )
                        for n in node.named_children
                        if n.type == "import"
                        for g in n.children_by_field_name("group")
                    ),
                )
            case "constant":
                return ast.Constant(
                    loc=loc,
                    docs=self.docs(node),
                    name=text("name"),
                    type=child("type", ast.Type),
                    value=child("value", ast.Expr),
                )
            case "struct":
                return ast.Struct(
                    loc=loc,
                    formals=formals(),
                    formals_trailing_comma=self.trailing(raw("formals")),
                    docs=self.docs(node),
                    derives=tuple(
                        self.build_as(t, ast.IdType)
                        for a in node.children_by_field_name("attribute")
                        for t in a.children_by_field_name("trait")
                    ),
                    name=text("name"),
                    field_list=children("field", ast.Field),
                )
            case "enum":
                return ast.Enum(
                    loc=loc,
                    formals=formals(),
                    formals_trailing_comma=self.trailing(raw("formals")),
                    docs=self.docs(node),
                    derives=tuple(
                        self.build_as(t, ast.IdType)
                        for a in node.children_by_field_name("attribute")
                        for t in a.children_by_field_name("trait")
                    ),
                    name=text("name"),
                    cases=children("case", ast.EnumCase),
                )
            case "enum_case":
                return ast.EnumCase(
                    loc=loc, name=text("name"), fields=children("field", ast.Field)
                )
            case "match_expr":
                return ast.MatchExpr(
                    loc=loc,
                    value=child("value", ast.Expr),
                    arms=children("arm", ast.MatchArm),
                )
            case "match_arm":
                return ast.MatchArm(
                    loc=loc,
                    pattern=child("pattern", ast.Pattern),
                    body=child("body", ast.Expr),
                )
            case "case_expr":
                return ast.CaseExpr(
                    loc=loc,
                    type=child("type", ast.IdType),
                    case=text("case"),
                    fields=children("field", ast.RecordField),
                    trailing_comma=self.trailing(node),
                )
            case "pattern":
                return self.build(node.named_children[0])
            case "hole":
                return ast.WildcardPattern(loc=loc)
            case "lid":
                return ast.BindPattern(loc=loc, name=self.text(node))
            case "literal_pattern":
                return ast.LiteralPattern(loc=loc, value=self.literal(node, loc))
            case "case_pattern":
                return ast.CasePattern(
                    loc=loc,
                    type=text("type"),
                    case=text("case"),
                    fields=children("field", ast.FieldPattern),
                    trailing_comma=self.trailing(node),
                )
            case "struct_pattern" | "record_pattern":
                return ast.StructPattern(
                    loc=loc,
                    type=text("type") if kind == "struct_pattern" else None,
                    fields=children("field", ast.FieldPattern),
                    trailing_comma=self.trailing(node),
                )
            case "field_pattern":
                return ast.FieldPattern(
                    loc=loc,
                    name=text("name"),
                    pattern=optional_child("pattern", ast.Pattern),
                )
            case "trait":
                return ast.Trait(
                    loc=loc,
                    docs=self.docs(node),
                    name=text("name"),
                    supers=children("super", ast.Type),
                    body=children("body", ast.Def),
                )
            case "impl":
                return ast.Impl(
                    loc=loc,
                    formals=formals(),
                    formals_trailing_comma=self.trailing(raw("formals")),
                    docs=self.docs(node),
                    trait=optional_child("trait", ast.Type),
                    type=child("type", ast.Type),
                    def_list=children("def_list", ast.Def),
                )
            case "formal":
                return ast.Formal(
                    loc=loc, name=text("name"), bounds=children("bound", ast.Type)
                )
            case "field_decl":
                return ast.Field(
                    loc=loc,
                    docs=self.docs(node),
                    declaration=child("declaration", ast.Param),
                )
            case "def" | "extern_def" | "abstract_def":
                return ast.Def(
                    loc=loc,
                    link_name=self.string(text("link_name"), loc)
                    if kind == "extern_def"
                    else None,
                    formals=formals(),
                    formals_trailing_comma=self.trailing(raw("formals")),
                    docs=self.docs(node),
                    name=text("name"),
                    has_self=required("params").child_by_field_name("self") is not None,
                    params=self.items(raw("params"), ast.Param),
                    params_trailing_comma=self.trailing(raw("params")),
                    return_type=optional_child("return_type", ast.Type),
                    body=optional_child("body", ast.Expr),
                )
            case "param":
                return ast.Param(
                    loc=loc, name=text("name"), type=child("type", ast.Type)
                )
            case "int_expr":
                return ast.IntExpr(loc=loc, value=int(text("value")))
            case "float_expr":
                return ast.FloatExpr(loc=loc, value=float(text("value")))
            case "string_expr":
                return ast.StringExpr(loc=loc, value=self.string(text("value"), loc))
            case "bool_expr":
                return ast.BoolExpr(loc=loc, value=text("value") == "true")
            case "lid_expr":
                return ast.LidExpr(loc=loc, name=text("name"))
            case "array_expr":
                return ast.ArrayExpr(
                    loc=loc,
                    elements=children("element", ast.Expr),
                    trailing_comma=self.trailing(node),
                )
            case "record_expr":
                return ast.RecordExpr(
                    loc=loc,
                    fields=self.items(node, ast.RecordField),
                    trailing_comma=self.trailing(node),
                )
            case "record_field":
                return ast.RecordField(
                    loc=loc, name=text("name"), value=child("value", ast.Expr)
                )
            case "paren_expr":
                return ast.ParenExpr(loc=loc, value=optional_child("value", ast.Expr))
            case "let_expr":
                return ast.LetExpr(
                    loc=loc,
                    pattern=child("pattern", ast.Pattern),
                    type=optional_child("type", ast.Type),
                    init=child("init", ast.Expr),
                    body=child("body", ast.Expr),
                )
            case "if_expr":
                return ast.IfExpr(
                    loc=loc,
                    condition=child("condition", ast.Expr),
                    consequence=child("consequence", ast.Expr),
                    alternative=child("alternative", ast.Expr),
                )
            case "lambda_expr":
                return ast.LambdaExpr(
                    loc=loc,
                    params=children("param", ast.LambdaParam),
                    body=child("body", ast.Expr),
                )
            case "lambda_param":
                return ast.LambdaParam(
                    loc=loc, name=text("name"), type=optional_child("type", ast.Type)
                )
            case "call_expr":
                return ast.CallExpr(
                    loc=loc,
                    callee=child("callee", ast.Expr),
                    arguments=self.items(raw("arguments"), ast.Expr),
                    arguments_trailing_comma=self.trailing(raw("arguments")),
                )
            case "fn_type":
                return ast.FnType(
                    loc=loc,
                    params=children("param", ast.Type),
                    result=child("result", ast.Type),
                )
            case "conversion_expr":
                return ast.ConversionExpr(
                    loc=loc,
                    type=child("type", ast.PrimitiveType),
                    value=child("value", ast.Expr),
                )
            case "fmt_expr":
                return ast.FmtExpr(
                    loc=loc,
                    pieces=self.format(text("format"), self.loc(required("format"))),
                    arguments=children("argument", ast.Expr),
                    trailing_comma=self.trailing(node),
                )
            case "construction_expr":
                return ast.ConstructionExpr(
                    loc=loc,
                    type=child("type", ast.IdType),
                    fields=children("field", ast.RecordField),
                    trailing_comma=self.trailing(node),
                )
            case "method_call_expr":
                return ast.MethodCallExpr(
                    loc=loc,
                    type_arguments=self.types(raw("type_arguments")),
                    type_arguments_trailing_comma=self.trailing(raw("type_arguments")),
                    receiver=child("receiver", ast.Expr),
                    method=text("method"),
                    arguments=self.items(raw("arguments"), ast.Expr),
                    arguments_trailing_comma=self.trailing(raw("arguments")),
                )
            case "static_method_call_expr":
                receiver = child("receiver", ast.Type)
                assert isinstance(
                    receiver, ast.IdType | ast.PrimitiveType | ast.ArrayType
                )
                return ast.StaticMethodCallExpr(
                    loc=loc,
                    type_arguments=self.types(raw("type_arguments")),
                    type_arguments_trailing_comma=self.trailing(raw("type_arguments")),
                    receiver=receiver,
                    method=text("method"),
                    arguments=self.items(raw("arguments"), ast.Expr),
                    arguments_trailing_comma=self.trailing(raw("arguments")),
                )
            case "index_expr":
                return ast.IndexExpr(
                    loc=loc,
                    receiver=child("receiver", ast.Expr),
                    index=child("index", ast.Expr),
                )
            case "dot_expr":
                return ast.DotExpr(
                    loc=loc,
                    receiver=child("receiver", ast.Expr),
                    member=text("member"),
                )
            case "deref_expr":
                return ast.DerefExpr(loc=loc, receiver=child("receiver", ast.Expr))
            case "unary_expr":
                return ast.UnaryExpr(
                    loc=loc,
                    operator=cast(vocab.UnaryOperator, text("operator")),
                    operand=child("operand", ast.Expr),
                )
            case "binary_expr":
                return ast.BinaryExpr(
                    loc=loc,
                    left=child("left", ast.Expr),
                    operator=cast(vocab.BinaryOperator, text("operator")),
                    right=child("right", ast.Expr),
                )
            case "sequence_expr":
                return ast.SequenceExpr(
                    loc=loc,
                    left=child("left", ast.Expr),
                    right=child("right", ast.Expr),
                )
            case "id_type" | "tid":
                name = text("name") if kind == "id_type" else self.text(node)
                if name in ("Arr", "Span"):
                    written = self.items(raw("arguments"), ast.BaseNode)
                    return self.array_type(name, written, loc)
                return ast.IdType(
                    loc=loc,
                    name=name,
                    arguments=self.types(raw("arguments")),
                    arguments_trailing_comma=self.trailing(raw("arguments")),
                )
            case "primitive_type":
                return ast.PrimitiveType(
                    loc=loc, name=cast(vocab.PrimitiveType, self.text(node))
                )
            case "record_type":
                return ast.RecordType(
                    loc=loc,
                    fields=self.items(node, ast.Param),
                    trailing_comma=self.trailing(node),
                )
            case "box_type":
                return ast.BoxType(loc=loc, element=child("element", ast.Type))
            case "const":
                return ast.Const(loc=loc, value=int(text("value")))
            case _:
                raise NotImplementedError()

    def types(self, node: tree_sitter.Node | None) -> tuple[ast.Type, ...]:
        """The types in a list of type arguments. The grammar lets a number
        stand among them, for `Arr`, which `array_type` reads."""
        written = self.items(node, ast.BaseNode)
        for argument in written:
            if not isinstance(argument, ast.Type):
                raise ParseError(
                    argument.loc,
                    "invalid-syntax",
                    "a number is a type argument of Arr alone, its length",
                )
        return tuple(a for a in written if isinstance(a, ast.Type))

    def array_type(
        self, name: str, arguments: tuple[ast.BaseNode, ...], loc: source.Loc
    ) -> ast.ArrayType:
        """`Arr<T, n>`, an array of `n` values, or `Span<T>`, a view of any
        count. They are spelled as generic types and are builtin."""
        match name, arguments:
            case "Arr", (ast.Type() as element, ast.Const() as length):
                return ast.ArrayType(loc=loc, element=element, length=length)
            case "Span", (ast.Type() as element,):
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

        def decode(found: re.Match[str]) -> str:
            escape = found.group(1)
            if escape in ESCAPES:
                return ESCAPES[escape]
            code = int(escape[2:-1], 16) if len(escape) > 1 else -1
            if not (0 <= code < 0xD800 or 0xE000 <= code <= 0x10FFFF):
                raise ParseError(
                    loc, "invalid-escape", f"invalid string escape \\{escape}"
                )
            return chr(code)

        return ESCAPE.sub(decode, text[1:-1])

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

    def items[T: ast.BaseNode](
        self,
        node: tree_sitter.Node | None,
        cls: type[T],
    ) -> tuple[T, ...]:
        return (
            tuple(self.build_as(child, cls) for child in node.named_children)
            if node
            else ()
        )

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
    def trailing(node: tree_sitter.Node | None) -> bool:
        return (
            node is not None and node.child_by_field_name("trailing_comma") is not None
        )

    @staticmethod
    def text(node: tree_sitter.Node) -> str:
        assert node.text is not None
        return node.text.decode("utf-8")


#
# String escapes and formats
#


FORMAT = re.compile(r"(\{\{|\}\}|\{\})")
ESCAPE = re.compile(r"\\(u\{[0-9a-fA-F]{1,6}\}|.)")
ESCAPES = {"n": "\n", "r": "\r", "t": "\t", "0": "\0", "\\": "\\", '"': '"'}
