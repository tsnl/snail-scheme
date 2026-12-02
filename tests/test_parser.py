import dataclasses
import subprocess
import sys
import tempfile
import textwrap
import unittest
from hashlib import sha256
from pathlib import Path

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
        first_source = source.File(Path("first.snail"), "struct First =")
        second_source = source.File(Path("second.snail"), "struct Second =")
        first = reusable.parse(first_source)
        with self.assertRaises(ParseError) as raised:
            reusable.parse(source.File(Path("broken.snail"), "struct A = def f() = ["))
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
            ## First class
            struct A =
            ## Field
            value: Int32
            other: Text
            ## Method
            def f() = 1
            ## Second class
            struct B = def g() = ()
            """)
        )
        self.assertEqual(file.docs, ("Module", "More"))
        a, b = (expect(n, ast.Struct) for n in file.definitions)
        self.assertEqual(a.docs, ("First class",))
        self.assertEqual(b.docs, ("Second class",))
        self.assertEqual(a.field_list[0].docs, ("Field",))
        self.assertEqual(a.def_list[0].docs, ("Method",))
        self.assertEqual(len(a.field_list), 2)
        with self.assertRaises(ParseError):
            parse_text("struct A = def f() = 1 late: Int32")
        # The previous doc marker is now an ordinary comment.
        self.assertEqual(parse_text("#| ignored\nstruct A =").docs, ())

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

    def test_types_and_declarations(self) -> None:
        file = parse_text(
            textwrap.dedent("""\
            struct A with
                I,
                J,
            =
            x: Array<{
                v: Text,
            }>
            def f(
                arg: UInt32,
            ) -> Bool = true
            interface I = def f(self, x: Float64) -> Unit
            """)
        )
        cls = expect(file.definitions[0], ast.Struct)
        interface = expect(file.definitions[1], ast.Interface)
        self.assertTrue(cls.with_list_trailing_comma)
        self.assertEqual(
            [expect(t, ast.IdType).name for t in cls.with_list], ["I", "J"]
        )
        array = expect(cls.field_list[0].declaration.type, ast.ArrayType)
        record = expect(array.element, ast.RecordType)
        self.assertTrue(record.trailing_comma)
        self.assertEqual(expect(record.fields[0].type, ast.PrimitiveType).name, "Text")
        self.assertTrue(cls.def_list[0].params_trailing_comma)
        self.assertEqual(
            expect(cls.def_list[0].return_type, ast.PrimitiveType).name, "Bool"
        )
        self.assertIsNone(expect(interface.body[0], ast.Def).body)

    def test_operator_grouping(self) -> None:
        node = expression("let x = 1 in 2 + 3 * 4; -x", ast.LetExpr)
        self.assertEqual(expect(node.init, ast.IntExpr).value, 1)
        sequence = expect(node.body, ast.SequenceExpr)
        binary = expect(sequence.left, ast.BinaryExpr)
        self.assertEqual(binary.operator, "+")
        self.assertEqual(expect(binary.right, ast.BinaryExpr).operator, "*")
        self.assertEqual(expect(sequence.right, ast.UnaryExpr).operator, "-")

    def test_condition_variants(self) -> None:
        node = expression(
            "if x: T = value then x.run() else if true then 1 else 2", ast.IfExpr
        )
        condition = expect(node.condition, ast.CastCondition)
        self.assertEqual(condition.cast_condition.name, "x")
        self.assertEqual(expect(condition.cast_condition.type, ast.IdType).name, "T")
        self.assertIsInstance(
            expect(node.alternative, ast.IfExpr).condition, ast.ExprCondition
        )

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
            ## Box docs
            struct Box<
                T,
            > = value: T
            ## Method docs
            def convert<
                U,
            >(
                x: U,
            ) -> Box<U> = Box<U> {
                value=x,
            }
            struct Main = def main() = Factory.make<
                Box<Box<Int32>>,
            >(
                Box {value=1},
            )
            """)
        )
        box = expect(file.definitions[0], ast.Struct)
        main = expect(file.definitions[1], ast.Struct)
        self.assertEqual(box.formals, ("T",))
        self.assertEqual(box.docs, ("Box docs",))
        self.assertTrue(box.formals_trailing_comma)
        method = box.def_list[0]
        self.assertEqual(method.formals, ("U",))
        self.assertTrue(method.formals_trailing_comma)
        self.assertTrue(expect(method.body, ast.ConstructionExpr).trailing_comma)
        call = expect(main.def_list[0].body, ast.StaticMethodCallExpr)
        self.assertTrue(call.type_arguments_trailing_comma)
        outer = expect(call.type_arguments[0], ast.IdType)
        inner = expect(outer.arguments[0], ast.IdType)
        self.assertEqual(expect(inner.arguments[0], ast.PrimitiveType).name, "Int32")

    def test_generic_parameter_suffixes(self) -> None:
        file = parse_text("struct Pair<T, U> = def choose<V>(self, value: V) = value")
        pair = expect(file.definitions[0], ast.Struct)
        self.assertEqual(pair.formals, ("T", "U"))
        self.assertFalse(pair.formals_trailing_comma)
        method = pair.def_list[0]
        self.assertEqual(method.formals, ("V",))
        self.assertFalse(method.formals_trailing_comma)
        self.assertTrue(method.has_self)
        for text in (
            "for T struct Box =",
            "for (T) struct Box =",
            "for <T> struct Box =",
            "struct Box = for T def get(self) = self",
            "struct Box<> =",
            "struct Box = def get<>(self) = self",
        ):
            with self.subTest(text=text), self.assertRaises(ParseError):
                parse_text(text)

    def test_self_parameter_and_formal_convention(self) -> None:
        file = parse_text(
            textwrap.dedent("""\
            struct Box<T> = value: T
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
        instance, static = box.def_list
        self.assertTrue(instance.has_self)
        self.assertEqual(instance.params, ())
        self.assertTrue(instance.params_trailing_comma)
        self.assertFalse(static.has_self)
        self.assertEqual(len(static.params), 1)
        for text in (
            "module M =",
            "struct A = def f() = A.x",
            "struct A = def f(x, self) = x",
            "struct A = def f(self: A) = self",
            "struct A = def f(self, self) = self",
            "struct A = def f() = let self = 1 in self",
        ):
            with self.subTest(text=text), self.assertRaises(ParseError):
                parse_text(text)

    def test_parser_uses_text_without_reading_path(self) -> None:
        file = source.File(Path("/nonexistent/snail-input.snail"), "struct A =")
        parsed = parser.parse(file)
        self.assertIs(parsed.loc.source, file)
        self.assertEqual(expect(parsed.definitions[0], ast.Struct).name, "A")

    def test_conversions_and_let_annotations(self) -> None:
        node = expression("let x: Int64 = Int64(1) in Float32(x)", ast.LetExpr)
        self.assertEqual(node.name, "x")
        self.assertEqual(expect(node.type, ast.PrimitiveType).name, "Int64")
        conversion = expect(node.init, ast.ConversionExpr)
        self.assertEqual(conversion.type.name, "Int64")
        self.assertEqual(expect(node.body, ast.ConversionExpr).type.name, "Float32")
        self.assertIsNone(expression("let x = 1 in x", ast.LetExpr).type)

    def test_interface_members(self) -> None:
        file = parse_text(
            "interface I = def f(self) -> Int32 def g(self, x: Int32) = x"
        )
        interface = expect(file.definitions[0], ast.Interface)
        abstract, concrete = interface.body
        self.assertTrue(abstract.has_self)
        self.assertIsNone(abstract.body)
        self.assertIsNotNone(concrete.body)

    def test_empty_forms(self) -> None:
        self.assertEqual(parse_text("").definitions, ())
        self.assertEqual(expression("[]", ast.ArrayExpr).elements, ())
        self.assertEqual(expression("{}", ast.RecordExpr).fields, ())
        self.assertIsNone(expression("()", ast.ParenExpr).value)

    def test_invalid_syntax_has_location(self) -> None:
        for text in [
            "struct A = def f() = let mut x = 1 in x",
            "struct A = def f() = x := 1",
            "struct A = def f() = T(1)",
            "struct A = def f() = [1,,]",
            "struct A = def f() = f(x)",
            "struct A = def f() = let {x} = y in x",
            "struct A = def f() = if true then 1",
            "struct A = def f(x) = x",
            "struct A = x",
            "struct A extends B =",
            "struct A = def f(self) -> Int32",
            "interface I = def f<T>(self) -> Int32",
            "interface I = def f() -> Int32",
            "interface I = x: Int32",
            "struct A = def f() = Array(1)",
        ]:
            with self.subTest(text=text), self.assertRaises(ParseError) as raised:
                parse_text(text)
            self.assertEqual(raised.exception.loc.source.path, Path("test.snail"))
            self.assertTrue(raised.exception.message)

    def test_file_reading_preserves_crlf_and_supplied_text(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "input.snail"
            path.write_bytes(b"struct A =\r\ndef f() = 1\r\n")
            file = parser.parse(source.File(path, path.read_bytes().decode("utf-8")))
            value = expect(file.definitions[0], ast.Struct).def_list[0].body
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
                    "struct Main = def main() = 1 struct Other = def main() = 2"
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
            1,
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
            bad.write_text("struct A = def f() = [")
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
        parse_text("struct A = def f() = " + text).definitions[0], ast.Struct
    )
    return expect(owner.def_list[0].body, cls)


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
