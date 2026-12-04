import dataclasses
import json
import subprocess
import sys
import tempfile
import textwrap
import unittest
from hashlib import sha256
from pathlib import Path
from typing import cast

from snail import ast, source
from snail.parser import ParseError, Parser

__all__ = ["ParserTests"]


#
# Tests
#


class ParserTests(unittest.TestCase):
    def test_parser_reuses_instance_and_keeps_sources_separate(self) -> None:
        reusable = Parser()
        engine = reusable.tree_sitter_parser
        first_source = source.File(Path("first.snail"), "struct First")
        second_source = source.File(Path("second.snail"), "struct Second")
        first = reusable.parse(first_source)
        with self.assertRaises(ParseError) as raised:
            reusable.parse(
                source.File(
                    Path("broken.snail"),
                    "struct A impl A = def f() = [",
                )
            )
        second = reusable.parse(second_source)
        self.assertIs(reusable.tree_sitter_parser, engine)
        self.assertIs(first.loc.source, first_source)
        self.assertIs(second.loc.source, second_source)
        self.assertEqual(expect(first.definitions[0], ast.Struct).name, "First")
        self.assertEqual(expect(second.definitions[0], ast.Struct).name, "Second")
        self.assertEqual(raised.exception.loc.source.path, Path("broken.snail"))

    def test_bare_fields_docs_and_definition_boundaries(self) -> None:
        file = parse_text(
            textwrap.dedent("""\
            #! Module
            #! More
            # ordinary
            ## First struct
            struct A
            ## Field
            { value: Int32
            , other: Text }
            ## Its methods
            impl A =
            ## Method
            def f() = 1
            ## Second struct
            struct B
            """)
        )
        self.assertEqual(file.docs, ("Module", "More"))
        a, impl, b = file.definitions
        a, b = expect(a, ast.Struct), expect(b, ast.Struct)
        self.assertEqual(a.docs, ("First struct",))
        self.assertEqual(b.docs, ("Second struct",))
        self.assertEqual(a.field_list[0].docs, ("Field",))
        self.assertEqual(expect(impl, ast.Impl).docs, ("Its methods",))
        self.assertEqual(expect(impl, ast.Impl).def_list[0].docs, ("Method",))
        self.assertEqual(len(a.field_list), 2)
        with self.assertRaises(ParseError):
            parse_text("struct A impl A = def f() = 1 late: Int32")
        # The previous doc marker is now an ordinary comment.
        self.assertEqual(parse_text("#| ignored\nstruct A").docs, ())

    def test_literal_values_and_locations(self) -> None:
        node = expression('[001, 2.5e2, true, false, "é\\n", ()]', ast.ArrayExpr)
        items = node.elements
        self.assertEqual(expect(items[0], ast.IntExpr).value, 1)
        self.assertEqual(expect(items[1], ast.FloatExpr).value, 250.0)
        self.assertTrue(expect(items[2], ast.BoolExpr).value)
        self.assertFalse(expect(items[3], ast.BoolExpr).value)
        self.assertIsNone(expect(items[5], ast.ParenExpr).value)
        literal = expect(items[4], ast.StringExpr)
        self.assertEqual(literal.value, "é\n")
        data = node.loc.source.text.encode()
        self.assertEqual(
            data[literal.loc.span.beg.offset : literal.loc.span.end.offset],
            b'"\xc3\xa9\\n"',
        )
        self.assertIs(literal.loc.source, node.loc.source)
        self.assertEqual(literal.loc.span.beg.column, literal.loc.span.beg.offset)
        with self.assertRaises(dataclasses.FrozenInstanceError):
            mutate(literal, "value", "changed")
        # A format is split at its holes when it is parsed.
        format_ = expression(r'fmt("{{a}} {}\n{}", x, y.z(),)', ast.FmtExpr)
        self.assertEqual(format_.pieces, ("{a} ", "\n", ""))
        self.assertEqual(len(format_.arguments), 2)
        self.assertTrue(format_.trailing_comma)
        # Every escape a string has.
        escaped = expression(r'"\n\r\t\0\\\"\u{e9}\u{1F40C}"', ast.StringExpr)
        self.assertEqual(escaped.value, '\n\r\t\0\\"é🐌')

    def test_types_and_declarations(self) -> None:
        file = parse_text(
            textwrap.dedent("""\
            struct A {
                x: Arr<{
                    v: Text,
                }, 3>,
            }
            for<T: I + J>
            impl Pair<T, A>: J =
            def f(
                arg: UInt32,
            ) -> Bool = true
            trait I = def f(self, x: Float64) -> Unit
            """)
        )
        struct = expect(file.definitions[0], ast.Struct)
        impl = expect(file.definitions[1], ast.Impl)
        trait = expect(file.definitions[2], ast.Trait)
        array = expect(struct.field_list[0].declaration.type, ast.ArrayType)
        self.assertEqual(expect(array.length, ast.Const).value, 3)
        record = expect(array.element, ast.RecordType)
        self.assertTrue(record.trailing_comma)
        self.assertEqual(expect(record.fields[0].type, ast.PrimitiveType).name, "Text")
        self.assertEqual(expect(impl.trait, ast.IdType).name, "J")
        self.assertEqual(expect(impl.type, ast.IdType).name, "Pair")
        (formal,) = impl.formals
        self.assertEqual(formal.name, "T")
        self.assertEqual(
            [expect(b, ast.IdType).name for b in formal.bounds], ["I", "J"]
        )
        self.assertTrue(impl.def_list[0].params_trailing_comma)
        self.assertEqual(
            expect(impl.def_list[0].return_type, ast.PrimitiveType).name, "Bool"
        )
        self.assertIsNone(expect(trait.body[0], ast.Def).body)

    def test_operator_grouping(self) -> None:
        node = expression("let x = 1 in 2 + 3 * 4; -x", ast.LetExpr)
        self.assertEqual(expect(node.init, ast.IntExpr).value, 1)
        sequence = expect(node.body, ast.SequenceExpr)
        binary = expect(sequence.left, ast.BinaryExpr)
        self.assertEqual(binary.operator, "+")
        self.assertEqual(expect(binary.right, ast.BinaryExpr).operator, "*")
        self.assertEqual(expect(sequence.right, ast.UnaryExpr).operator, "-")

    def test_condition_variants(self) -> None:
        node = expression("if x then x.run() else if true then 1 else 2", ast.IfExpr)
        self.assertIsInstance(node.condition, ast.LidExpr)
        self.assertIsInstance(
            expect(node.alternative, ast.IfExpr).condition, ast.BoolExpr
        )
        with self.assertRaises(ParseError):
            expression("if x: T = value then 1 else 2", ast.IfExpr)

    def test_calls_indices_and_records(self) -> None:
        node = expression(
            textwrap.dedent("""\
            Factory.make(
                T {
                    v=1,
                },
                [
                    1,
                    2,
                ],
                {
                    x=true,
                },
            ).items[0]
            """),
            ast.IndexExpr,
        )
        call = expect(
            expect(node.receiver, ast.DotExpr).receiver, ast.StaticMethodCallExpr
        )
        self.assertEqual(expect(call.receiver, ast.IdType).name, "Factory")
        self.assertTrue(call.arguments_trailing_comma)
        constructor = expect(call.arguments[0], ast.ConstructionExpr)
        array = expect(call.arguments[1], ast.ArrayExpr)
        record = expect(call.arguments[2], ast.RecordExpr)
        self.assertTrue(constructor.trailing_comma)
        self.assertEqual(constructor.type.name, "T")
        self.assertTrue(array.trailing_comma)
        self.assertTrue(record.trailing_comma)
        self.assertTrue(expect(record.fields[0].value, ast.BoolExpr).value)
        self.assertFalse(expression("[1]", ast.ArrayExpr).trailing_comma)
        self.assertFalse(expression("T {}", ast.ConstructionExpr).trailing_comma)

    def test_polymorphic_declarations_and_nested_arguments(self) -> None:
        file = parse_text(
            textwrap.dedent("""\
            ## Wrap docs
            struct Wrap<
                T: Any,
            > { value: T }
            for<T: Any>
            impl Wrap<T> =
            ## Method docs
            def convert<
                U: Any,
            >(
                x: U,
            ) -> Wrap<U> = Wrap<U> {
                value=x,
            }
            impl Main = def main() = Factory.make<
                Wrap<Wrap<Int32>>,
            >(
                Wrap {value=1},
            )
            """)
        )
        box = expect(file.definitions[0], ast.Struct)
        impl = expect(file.definitions[1], ast.Impl)
        main = expect(file.definitions[2], ast.Impl)
        self.assertEqual([f.name for f in box.formals], ["T"])
        self.assertEqual(box.docs, ("Wrap docs",))
        self.assertTrue(box.formals_trailing_comma)
        method = impl.def_list[0]
        self.assertEqual([f.name for f in method.formals], ["U"])
        self.assertTrue(method.formals_trailing_comma)
        self.assertTrue(expect(method.body, ast.ConstructionExpr).trailing_comma)
        call = expect(main.def_list[0].body, ast.StaticMethodCallExpr)
        self.assertTrue(call.type_arguments_trailing_comma)
        outer = expect(call.type_arguments[0], ast.IdType)
        inner = expect(outer.arguments[0], ast.IdType)
        self.assertEqual(expect(inner.arguments[0], ast.PrimitiveType).name, "Int32")

    def test_generic_parameter_suffixes(self) -> None:
        file = parse_text(
            "struct Pair<T: Any, U: Any> for<T: Any, U: Any> impl Pair<T, U> = def choose<V: Any>(self, value: V) = value"
        )
        pair = expect(file.definitions[0], ast.Struct)
        self.assertEqual([f.name for f in pair.formals], ["T", "U"])
        self.assertFalse(pair.formals_trailing_comma)
        method = expect(file.definitions[1], ast.Impl).def_list[0]
        self.assertEqual([f.name for f in method.formals], ["V"])
        self.assertFalse(method.formals_trailing_comma)
        self.assertTrue(method.has_self)
        for text in (
            "for T struct Wrap",
            "for (T) struct Wrap",
            "for <T> struct Wrap",
            "struct Wrap for T impl Wrap = def get(self) = self",
            "struct Wrap<>",
            "struct Wrap impl Wrap = def get<>(self) = self",
        ):
            with self.subTest(text=text), self.assertRaises(ParseError):
                parse_text(text)

    def test_self_parameter_and_formal_convention(self) -> None:
        file = parse_text(
            textwrap.dedent("""\
            struct Wrap<T: Any> { value: T }
            for<T: Any>
            impl Wrap<T> =
                def get(
                    self,
                ) = self.value
                def make(
                    x: T,
                ) = x
            """)
        )
        box = expect(file.definitions[0], ast.Struct)
        self.assertFalse(box.formals_trailing_comma)
        instance, static = expect(file.definitions[1], ast.Impl).def_list
        self.assertTrue(instance.has_self)
        self.assertEqual(instance.params, ())
        self.assertTrue(instance.params_trailing_comma)
        self.assertFalse(static.has_self)
        self.assertEqual(len(static.params), 1)
        for text in (
            "module M =",
            "struct A impl A = def f() = A.x",
            "struct A impl A = def f(x, self) = x",
            "struct A impl A = def f(self: A) = self",
            "struct A impl A = def f(self, self) = self",
            "struct A impl A = def f() = let self = 1 in self",
        ):
            with self.subTest(text=text), self.assertRaises(ParseError):
                parse_text(text)

    def test_parser_uses_text_without_reading_path(self) -> None:
        file = source.File(Path("/nonexistent/snail-input.snail"), "struct A")
        parsed = parser.parse(file)
        self.assertIs(parsed.loc.source, file)
        self.assertEqual(expect(parsed.definitions[0], ast.Struct).name, "A")

    def test_conversions_and_let_annotations(self) -> None:
        node = expression("let x: Int64 = Int64(1) in Float32(x)", ast.LetExpr)
        self.assertEqual(expect(node.pattern, ast.BindPattern).name, "x")
        self.assertEqual(expect(node.type, ast.PrimitiveType).name, "Int64")
        conversion = expect(node.init, ast.ConversionExpr)
        self.assertEqual(conversion.type.name, "Int64")
        self.assertEqual(expect(node.body, ast.ConversionExpr).type.name, "Float32")
        self.assertIsNone(expression("let x = 1 in x", ast.LetExpr).type)

    def test_enums_and_matches(self) -> None:
        file = parse_text(
            textwrap.dedent("""\
            enum List<T: Any> =
            | Empty
            | Cons { head: T, tail: List<T> }
            impl A = def f() = match List.Empty with
                | List.Cons { head = -1, tail } -> (1 | 2)
                | Point { x, y = () } -> x
                | other -> List<Int32>.Cons { head = 1, tail = List.Empty }
            """)
        )
        list_ = expect(file.definitions[0], ast.Enum)
        self.assertEqual([c.name for c in list_.cases], ["Empty", "Cons"])
        self.assertEqual(list_.cases[0].fields, ())
        self.assertEqual(
            [f.declaration.name for f in list_.cases[1].fields], ["head", "tail"]
        )
        body = expect(
            expect(file.definitions[1], ast.Impl).def_list[0].body, ast.MatchExpr
        )
        self.assertIsInstance(body.value, ast.CaseExpr)
        first, second, third = body.arms
        cons = expect(first.pattern, ast.CasePattern)
        self.assertEqual((cons.type, cons.case), ("List", "Cons"))
        head, tail = cons.fields
        self.assertEqual((head.name, tail.name), ("head", "tail"))
        literal = expect(head.pattern, ast.LiteralPattern)
        self.assertEqual(expect(literal.value, ast.IntExpr).value, -1)
        self.assertIsNone(tail.pattern)
        inner = expect(expect(first.body, ast.ParenExpr).value, ast.BinaryExpr)
        self.assertEqual(inner.operator, "|")
        point = expect(second.pattern, ast.StructPattern)
        self.assertIsNone(point.fields[0].pattern)
        self.assertIsInstance(point.fields[1].pattern, ast.LiteralPattern)
        self.assertEqual(expect(third.pattern, ast.BindPattern).name, "other")
        made = expect(third.body, ast.CaseExpr)
        self.assertEqual(
            (made.case, [f.name for f in made.fields]), ("Cons", ["head", "tail"])
        )
        # A case holds named fields or nothing: no tuple, and no empty braces.
        for text in (
            "enum E = A(Int32)",
            "enum E = A {}",
            "enum E = A struct S impl S = def f() = E.A(1)",
            "enum E = A struct S impl S = def f() = E.A {}",
            "enum E = A struct S impl S = def f(e: E) = match e with | E.A(x) -> ()",
        ):
            with self.subTest(text=text), self.assertRaises(ParseError):
                parse_text(text)

    def test_closures_and_calls(self) -> None:
        node = expression(
            "|f: Fn(Int32) -> Int32, x| f(x)(1) + (p.g)(2)", ast.LambdaExpr
        )
        f, x = node.params
        fn = expect(f.type, ast.FnType)
        self.assertEqual(len(fn.params), 1)
        self.assertEqual(expect(fn.result, ast.PrimitiveType).name, "Int32")
        self.assertIsNone(x.type)
        total = expect(node.body, ast.BinaryExpr)
        outer = expect(total.left, ast.CallExpr)
        self.assertIsInstance(outer.callee, ast.CallExpr)
        self.assertIsInstance(expect(total.right, ast.CallExpr).callee, ast.ParenExpr)
        self.assertEqual(expression("|| ()", ast.LambdaExpr).params, ())

    def test_bars_end_match_arms(self) -> None:
        # An arm's body ends at a bar, even inside the forms that run right.
        node = expression(
            "match x with | 1 -> if c then 2 else 3 | 2 -> let y = 4 in y "
            "| 3 -> |z| z | 4 -> 5 | _ -> 6",
            ast.MatchExpr,
        )
        self.assertEqual(len(node.arms), 5)
        self.assertIsInstance(node.arms[0].body, ast.IfExpr)
        self.assertIsInstance(node.arms[1].body, ast.LetExpr)
        self.assertIsInstance(node.arms[2].body, ast.LambdaExpr)
        self.assertIsInstance(node.arms[3].pattern, ast.LiteralPattern)
        self.assertIsInstance(node.arms[4].pattern, ast.WildcardPattern)
        # Outside an arm, a bar is bitwise or, and binds loosest.
        self.assertEqual(expression("1 + 2 | 3", ast.BinaryExpr).operator, "|")
        with self.assertRaises(ParseError):
            parse_text("impl A = def f() = match x with | 1 -> 2 | 3")

    def test_precedence_is_the_shape_of_the_grammar(self) -> None:
        # Tighter levels nest inside looser ones; each level is left-associative.
        node = expression("a or b and c == d + e * -f; g", ast.SequenceExpr)
        or_ = expect(node.left, ast.BinaryExpr)
        self.assertEqual(or_.operator, "or")
        and_ = expect(or_.right, ast.BinaryExpr)
        self.assertEqual(and_.operator, "and")
        eq = expect(and_.right, ast.BinaryExpr)
        add = expect(eq.right, ast.BinaryExpr)
        self.assertEqual(expect(add.right, ast.BinaryExpr).operator, "*")
        left = expect(expression("a - b - c", ast.BinaryExpr).left, ast.BinaryExpr)
        self.assertEqual(left.operator, "-")
        # `&` and `^` bind tighter than a comparison, and `&` tighter than `^`;
        # `|` binds loosest of all, since a bar also starts a match arm.
        test = expression("x & 1 == 0 and y ^ z & 1 != m << 2", ast.BinaryExpr)
        self.assertEqual(test.operator, "and")
        bit = expect(test.left, ast.BinaryExpr)
        self.assertEqual(bit.operator, "==")
        self.assertEqual(expect(bit.left, ast.BinaryExpr).operator, "&")
        differs = expect(test.right, ast.BinaryExpr)
        xor = expect(differs.left, ast.BinaryExpr)
        self.assertEqual((differs.operator, xor.operator), ("!=", "^"))
        self.assertEqual(expect(xor.right, ast.BinaryExpr).operator, "&")
        self.assertEqual(expect(differs.right, ast.BinaryExpr).operator, "<<")
        self.assertEqual(expression("a | b == c", ast.BinaryExpr).operator, "|")
        # An open form ends an expression, after `;` if anything comes first,
        # and takes everything after it; it is never an operator's operand.
        node = expression("x; if c then a else b; z", ast.SequenceExpr)
        if_ = expect(node.right, ast.IfExpr)
        self.assertIsInstance(if_.alternative, ast.SequenceExpr)
        self.assertIsInstance(
            expression("a + (if c then x else y)", ast.BinaryExpr).right, ast.ParenExpr
        )
        with self.assertRaises(ParseError):
            expression("a + if c then x else y", ast.BinaryExpr)

    def test_nested_matches_and_type_arguments(self) -> None:
        # A match in an arm, any arm, is written in parentheses.
        node = expression(
            "match a with | 1 -> (match b with | _ -> 4) | _ -> (match c with | _ -> 5)",
            ast.MatchExpr,
        )
        self.assertEqual(len(node.arms), 2)
        for text in (
            "match a with | 1 -> 2 | _ -> match b with | 3 -> 4",
            "match a with | 1 -> match b with | _ -> 4 | 2 -> 5",
        ):
            with self.subTest(text=text), self.assertRaises(ParseError):
                expression(text, ast.MatchExpr)
        # `x.f < y` compares; explicit type arguments follow `::`.
        self.assertEqual(expression("x.f < y", ast.BinaryExpr).operator, "<")
        call = expression("x.f::<Int32>(y)", ast.MethodCallExpr)
        self.assertEqual(len(call.type_arguments), 1)
        # `derive` follows the struct or enum it is for, and nothing else. It
        # is reserved, so it never continues an expression.
        _, struct, enum = parse_text(
            "impl A = def f() = x struct S derive(Eq) enum E = A | B derive(Eq) derive(Pod)"
        ).definitions
        self.assertEqual([d.name for d in expect(struct, ast.Struct).derives], ["Eq"])
        self.assertEqual(
            [d.name for d in expect(enum, ast.Enum).derives], ["Eq", "Pod"]
        )
        for text in (
            "derive(Eq) struct S",
            "impl A = def f() = x derive(Eq)",
            "trait T derive(Eq)",
        ):
            with self.subTest(text=text), self.assertRaises(ParseError):
                parse_text(text)

    def test_receivers_are_closed_forms(self) -> None:
        node = expression("if c then a else b.f()", ast.IfExpr)
        self.assertIsInstance(node.alternative, ast.MethodCallExpr)
        call = expression("(if c then a else b).f()", ast.MethodCallExpr)
        self.assertIsInstance(call.receiver, ast.ParenExpr)

    def test_doc_comments_attach_to_what_follows(self) -> None:
        file = parse_text(
            textwrap.dedent("""\
            impl A =
                ## Doubled.
                def f() = x
            ## Not f's: a blank line or code would end the run.
            ## Equal by value.
            struct S {
                ## The count.
                n: Int32
            }
            derive(Eq)
            """)
        )
        impl, struct = file.definitions
        self.assertEqual(expect(impl, ast.Impl).def_list[0].docs, ("Doubled.",))
        self.assertIsInstance(expect(impl, ast.Impl).def_list[0].body, ast.LidExpr)
        struct = expect(struct, ast.Struct)
        self.assertEqual(
            struct.docs,
            ("Not f's: a blank line or code would end the run.", "Equal by value."),
        )
        self.assertEqual([d.name for d in struct.derives], ["Eq"])
        self.assertEqual(struct.field_list[0].docs, ("The count.",))

    def test_trait_members(self) -> None:
        file = parse_text("trait I = def f(self) -> Int32 def g(self, x: Int32) = x")
        trait = expect(file.definitions[0], ast.Trait)
        abstract, concrete = trait.body
        self.assertTrue(abstract.has_self)
        self.assertIsNone(abstract.body)
        self.assertIsNotNone(concrete.body)

    def test_empty_forms(self) -> None:
        self.assertEqual(parse_text("").definitions, ())
        self.assertEqual(expression("[]", ast.ArrayExpr).elements, ())
        self.assertEqual(expression("{}", ast.RecordExpr).fields, ())
        self.assertIsNone(expression("()", ast.ParenExpr).value)
        # A file states only the clauses it uses, the export first.
        file = parse_text("export { A } import { m { B } } struct A")
        self.assertEqual((len(file.exports), len(file.imports)), (1, 1))
        self.assertEqual(parse_text("import { m { B } }").exports, ())
        self.assertEqual(parse_text("export {} import {}").imports, ())
        with self.assertRaises(ParseError):
            parse_text("import { m { B } } export { A }")
        # What has nothing in it has no braces and no `=` either.
        file = parse_text("struct Marker trait Any impl Marker: Any impl Marker")
        marker, any_, with_trait, own = file.definitions
        self.assertEqual(expect(marker, ast.Struct).field_list, ())
        self.assertEqual(expect(any_, ast.Trait).body, ())
        self.assertEqual(expect(with_trait, ast.Impl).def_list, ())
        self.assertIsNone(expect(own, ast.Impl).trait)
        for text in (
            "struct Marker {}",
            "trait Any =",
            "struct A impl A =",
            "trait T struct A impl A: T =",
        ):
            with self.subTest(text=text), self.assertRaises(ParseError):
                parse_text(text)

    def test_consts(self) -> None:
        file = parse_text(
            textwrap.dedent("""\
            export { Main, tau, pair }
            import { tables { powers, Table } }
            ## A full turn.
            const tau: Float64 = 6.28
            struct Main
            impl Main =
                def one() -> Int32 = 1
            const pair: Arr<Int8, 2> = [1, -1]
            """)
        )
        tau, pair = file.constants
        self.assertEqual((tau.name, tau.docs), ("tau", ("A full turn.",)))
        self.assertEqual(expect(tau.type, ast.PrimitiveType).name, "Float64")
        self.assertEqual(expect(tau.value, ast.FloatExpr).value, 6.28)
        self.assertEqual(len(expect(pair.value, ast.ArrayExpr).elements), 2)
        # A const is exported and imported by its name, which is lower case.
        self.assertEqual(file.exports[0].names, ("Main", "tau", "pair"))
        self.assertEqual(file.imports[0].names, ("powers", "Table"))
        # `const` is reserved, so it ends the def before it and names nothing.
        impl = expect(file.definitions[1], ast.Impl)
        self.assertIsInstance(impl.def_list[0].body, ast.IntExpr)
        for text in (
            "impl A = def f(const: Int32) = ()",
            "const tau = 6.28",
            "const Tau: Float64 = 6.28",
            "impl A = const tau: Float64 = 6.28",
        ):
            with self.subTest(text=text), self.assertRaises(ParseError):
                parse_text(text)

    def test_the_grammar_is_lr1(self) -> None:
        # Tree-sitter builds an LR(1) table. It refuses a grammar with a
        # conflict unless the grammar declares the conflict, and then parses
        # both ways at once, or settles it by a precedence. This grammar does
        # neither, so that it generates at all says one token of lookahead
        # decides every step; and no scanner outside the grammar reads input.
        generated = Path(__file__).parent.parent / "tree-sitter-snail" / "src"
        grammar = cast(
            dict[str, object], json.loads((generated / "grammar.json").read_text())
        )
        for declared in ("conflicts", "precedences", "externals"):
            with self.subTest(declared=declared):
                self.assertEqual(grammar[declared], [])
        settled = {"PREC", "PREC_LEFT", "PREC_RIGHT", "PREC_DYNAMIC"}
        self.assertEqual(rule_kinds(grammar["rules"]) & settled, set())

    def test_arrays_and_spans_are_written_as_generic_types(self) -> None:
        file = parse_text(
            "struct S { a: Arr<Int32, 3>, s: Span<Arr<Arc<T>, 2>>, p: Pair<Span<T>> }"
        )
        a, s, p = (
            f.declaration.type
            for f in expect(file.definitions[0], ast.Struct).field_list
        )
        array = expect(a, ast.ArrayType)
        self.assertEqual(expect(array.element, ast.PrimitiveType).name, "Int32")
        self.assertEqual(expect(array.length, ast.Const).value, 3)
        span = expect(s, ast.ArrayType)
        self.assertIsNone(span.length)
        inner = expect(span.element, ast.ArrayType)
        self.assertIsInstance(inner.element, ast.BoxType)
        self.assertEqual(expect(inner.length, ast.Const).value, 2)
        (argument,) = expect(p, ast.IdType).arguments
        self.assertIsNone(expect(argument, ast.ArrayType).length)
        # A const parameter has a lower-case name and a type; a length is a
        # number or such a name, wherever a type argument stands.
        file = parse_text(
            "struct M<T: Any, rows: USize> { cells: Arr<T, rows> }"
            " for<n: USize> impl Arr<Int32, n> = def f() = x.g::<3, n>()"
        )
        matrix, impl = file.definitions
        element, rows = expect(matrix, ast.Struct).formals
        self.assertEqual((element.name, element.type), ("T", None))
        self.assertEqual((rows.name, rows.bounds), ("rows", ()))
        self.assertEqual(expect(rows.type, ast.PrimitiveType).name, "USize")
        cells = expect(matrix, ast.Struct).field_list[0].declaration.type
        self.assertEqual(
            expect(expect(cells, ast.ArrayType).length, ast.Const).value, "rows"
        )
        impl = expect(impl, ast.Impl)
        self.assertEqual(impl.formals[0].name, "n")
        call = expect(impl.def_list[0].body, ast.MethodCallExpr)
        self.assertEqual(
            [expect(a, ast.Const).value for a in call.type_arguments], [3, "n"]
        )
        # Arr and Span take what they take.
        failures = {
            "struct S { a: Arr<Int32> }": "type-argument-count",
            "struct S { a: Arr<3, Int32> }": "type-argument-count",
            "struct S { a: Arr<Int32, 3, 4> }": "type-argument-count",
            "struct S { a: Arr<Int32, N> }": "type-argument-count",
            "struct S { a: Arr }": "type-argument-count",
            "struct S { a: Span }": "type-argument-count",
            "struct S { a: Span<Int32, 3> }": "type-argument-count",
            "struct S { a: Span<n> }": "type-argument-count",
            # A const parameter states its type, and a length is no type.
            "struct S<n> { a: Int32 }": "invalid-syntax",
            "struct S<n: USize> { a: n }": "invalid-syntax",
            # The old spellings are gone.
            "struct S { a: [3]Int32 }": "invalid-syntax",
            "struct S { a: []Int32 }": "invalid-syntax",
        }
        for text, id_ in failures.items():
            with self.subTest(text=text), self.assertRaises(ParseError) as raised:
                parse_text(text)
            self.assertEqual(raised.exception.id, id_)

    def test_invalid_syntax_has_location(self) -> None:
        for text in [
            "struct A impl A = def f() = let mut x = 1 in x",
            "struct A impl A = def f() = x := 1",
            "struct A impl A = def f() = T(1)",
            "struct A impl A = def f() = [1,,]",
            "struct A impl A = def f() = if true then 1",
            "struct A impl A = def f(x) = x",
            "struct A { x }",
            "struct A extends B =",
            "struct A impl A = def f(self) -> Int32",
            "trait I = x: Int32",
            "struct A { def f() = 1 }",
            "struct A with I =",
            "impl A: =",
            "impl<T> A<T> =",
            "struct A impl A = def f() = Array(1)",
        ]:
            with self.subTest(text=text), self.assertRaises(ParseError) as raised:
                parse_text(text)
            self.assertEqual(raised.exception.loc.source.path, Path("test.snail"))
            self.assertEqual(raised.exception.id, "invalid-syntax")
        # The innermost error is reported: the line of the mistake, not the
        # def the parser gave up on, and a token it skipped by name.
        places = {
            "struct A\nimpl A =\n    def f() =\n        let x = 1\n        A.g(x)\n": (
                4,
                "invalid syntax",
            ),
            "struct A\nimpl A =\n    def f() =\n        if true then 1 + * 2 else 3": (
                4,
                "unexpected *",
            ),
            "struct A\nimpl A =\n    def f() = A.g(1": (
                3,
                "expected )",
            ),
        }
        for text, (line, message) in places.items():
            with self.subTest(text=text), self.assertRaises(ParseError) as raised:
                parse_text(text)
            self.assertEqual(raised.exception.loc.span.beg.line + 1, line)
            self.assertEqual(raised.exception.message, message)

    def test_file_reading_preserves_crlf_and_supplied_text(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "input.snail"
            path.write_bytes(b"impl A =\r\ndef f() = 1\r\n")
            file = parser.parse(source.File(path, path.read_bytes().decode("utf-8")))
            value = expect(file.definitions[0], ast.Impl).def_list[0].body
            assert value is not None
            self.assertEqual(value.loc.span.beg.line, 1)
            self.assertEqual(value.loc.span.beg.column, 10)
            self.assertEqual(file.loc.source.text.encode(), path.read_bytes())
            self.assertEqual(parser.parse(source.File(path, "")).definitions, ())

    def test_cli_requires_entry_and_uses_explicit_emit(self) -> None:
        path = Path(__file__).resolve().parents[1] / "examples/fibonacci.snail"
        command = [sys.executable, "-m", "snail.cli", "build", str(path)]
        missing = subprocess.run(
            [*command, "--emit", "ast"], capture_output=True, text=True
        )
        self.assertEqual(missing.returncode, 2)
        self.assertIn("entry", missing.stderr)
        old_target = subprocess.run(
            [*command, "Fibonacci", "--target", "node", "--emit", "ast"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(old_target.returncode, 2)
        removed_runtime = subprocess.run(
            [*command, "Fibonacci", "--runtime-wasm", "runtime.wasm"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(removed_runtime.returncode, 2)
        no_command = subprocess.run(
            [sys.executable, "-m", "snail.cli", str(path), "Fibonacci"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(no_command.returncode, 2)
        intermediate = subprocess.run(
            [
                sys.executable,
                "-m",
                "snail.cli",
                "run",
                str(path),
                "Fibonacci",
                "--emit",
                "ast",
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(intermediate.returncode, 0, intermediate.stderr)
        self.assertTrue(Path(intermediate.stdout.strip()).is_file())
        for target in ("nodejs", "browser"):
            with self.subTest(target=target):
                result = subprocess.run(
                    [*command, "Fibonacci", "--target", target, "--emit", "ast"],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("File(", Path(result.stdout.strip()).read_text())

    def test_cli_output_directories(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for parent in ("one", "two"):
                path = root / parent / "example.part.snail"
                path.parent.mkdir()
                path.write_text(
                    "struct Main impl Main = def main() = () struct Other impl Other = def main() = ()"
                )
                digest = sha256(str(path.resolve()).encode("utf-8")).hexdigest()[:8]
                for entry in ("Main", "Other"):
                    for mode in ("ast", "lir", "wat"):
                        command = [
                            sys.executable,
                            "-m",
                            "snail.cli",
                            "build",
                            str(path),
                            entry,
                            "--emit",
                            mode,
                        ]
                        result = subprocess.run(
                            command, cwd=root, capture_output=True, text=True
                        )
                        self.assertEqual(result.returncode, 0, result.stderr)
                        expected = (
                            Path("build/snail")
                            / f"example.part-{digest}-{entry}"
                            / f"{entry}.{mode}"
                        )
                        self.assertEqual(result.stdout.strip(), str(expected))
                        self.assertTrue((root / expected).is_file())
                removed = subprocess.run(
                    [*command, "-o", "elsewhere"],
                    cwd=root,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(removed.returncode, 2)

    def test_example_and_cli(self) -> None:
        path = Path(__file__).resolve().parents[1] / "examples/fibonacci.snail"
        self.assertEqual(
            len(
                parser.parse(
                    source.File(path, path.read_bytes().decode("utf-8"))
                ).definitions
            ),
            4,
        )
        result = subprocess.run(
            [
                sys.executable,
                "-m",
                "snail.cli",
                "build",
                str(path),
                "Fibonacci",
                "--emit",
                "ast",
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("File(", Path(result.stdout.strip()).read_text())
        with tempfile.TemporaryDirectory() as directory:
            bad = Path(directory) / "bad.snail"
            bad.write_text("struct A impl A = def f() = [")
            result = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "snail.cli",
                    "build",
                    str(bad),
                    "A",
                    "--emit",
                    "ast",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 1)
            self.assertIn(str(bad), result.stderr)
            self.assertNotIn("Traceback", result.stderr)


#
# Test helpers
#


def expression[T: ast.Expr](text: str, cls: type[T]) -> T:
    owner = expect(
        parse_text("impl A = def f() = " + text).definitions[0],
        ast.Impl,
    )
    return expect(owner.def_list[0].body, cls)


def rule_kinds(node: object) -> set[str]:
    """Every kind of rule in a generated grammar's rules, or in one of them."""
    if isinstance(node, list):
        return set[str]().union(*(rule_kinds(n) for n in cast(list[object], node)))
    if not isinstance(node, dict):
        return set()
    rule = cast(dict[str, object], node)
    kind = rule.get("type")
    own = {kind} if isinstance(kind, str) else set[str]()
    return own.union(*(rule_kinds(n) for n in rule.values()))


def parse_text(text: str) -> ast.File:
    return parser.parse(source.File(Path("test.snail"), text))


def expect[T](value: object, cls: type[T]) -> T:
    assert isinstance(value, cls), (type(value), cls)
    return value


def mutate(value: object, name: str, replacement: object) -> None:
    setattr(value, name, replacement)


parser = Parser()


if __name__ == "__main__":
    unittest.main()
