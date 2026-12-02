import textwrap
import unittest
from dataclasses import FrozenInstanceError, replace
from inspect import isabstract
from pathlib import Path

from snail import ast, source, typer
from snail import types as t
from snail.parser import Parser

__all__ = ["TypeTests"]


#
# Tests
#


class TypeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.loc = parsed("").loc
        self.int = t.PrimitiveType(name="Int32")
        self.text = t.PrimitiveType(name="Text")

    def test_variable_identity_and_immutability(self) -> None:
        first, second = t.VarType(loc=self.loc), t.VarType(loc=self.loc)
        self.assertNotEqual(first, second)
        self.assertEqual(first, replace(first))
        self.assertEqual(t.Substitution(((first, self.int),))[replace(first)], self.int)
        self.assertIn("test.snail:1:1#", t.describe(first))
        with self.assertRaises(FrozenInstanceError):
            mutate(first, "is_strong", True)
        self.assertTrue(isabstract(t.Type))

    def test_fresh_instantiation_and_free_variables(self) -> None:
        formal = t.VarType(loc=self.loc, is_strong=True)
        free = t.VarType(loc=self.loc)
        scheme = t.Scheme(
            (formal,), t.MethodType(arguments=(formal, free), result=formal)
        )
        first, second = (
            scheme.instantiate(loc=self.loc),
            scheme.instantiate(loc=self.loc),
        )
        assert isinstance(first, t.MethodType) and isinstance(second, t.MethodType)
        self.assertEqual(first.arguments[0], first.result)
        self.assertNotEqual(first.result, second.result)
        assert isinstance(first.result, t.VarType)
        self.assertFalse(first.result.is_strong)
        self.assertEqual(scheme.free_vars(), frozenset((free,)))
        specialized = scheme.instantiate((self.int,), loc=self.loc)
        assert isinstance(specialized, t.MethodType)
        self.assertEqual(specialized.result, self.int)
        for formals, body in [
            ((free,), free),
            ((formal,), self.int),
            ((formal, formal), formal),
        ]:
            with self.assertRaises(ValueError):
                t.Scheme(formals, body)

    def test_substitution_composition_and_context(self) -> None:
        a, b = t.VarType(loc=self.loc), t.VarType(loc=self.loc)
        sub2 = t.Substitution(((a, t.ArrayType(element=b)),))
        sub1 = t.Substitution(((b, self.int),))
        combined = t.Substitution.compose(sub1, sub2)
        body = t.MethodType(arguments=(a, b), result=t.ArrayType(element=a))
        self.assertEqual(combined.rewrite(body), sub1.rewrite(sub2.rewrite(body)))
        parent = t.Context((typer.mono(self.loc, "x", a),))
        context = t.Context((typer.mono(self.loc, "y", b),), parent)
        rewritten = combined.rewrite_context(context)
        self.assertEqual(
            rewritten.lookup("x", self.loc).scheme.body, t.ArrayType(element=self.int)
        )
        self.assertEqual(rewritten.lookup("y", self.loc).scheme.body, self.int)
        self.assertEqual(context.lookup("x", self.loc).scheme.body, a)

    def test_occurs_check_and_strong_variables(self) -> None:
        weak = t.VarType(loc=self.loc)
        strong = t.VarType(loc=self.loc, is_strong=True)
        with self.assertRaises(t.UnificationError):
            t.unify(weak, t.ArrayType(element=weak))
        with self.assertRaises(t.UnificationError):
            t.unify(strong, self.int)
        self.assertEqual(t.unify(weak, strong).rewrite(weak), strong)
        self.assertFalse(t.unify(strong, replace(strong)))

    def test_signature_pass_resolves_all_placeholders_together(self) -> None:
        file = parsed("class A<T> = other: B<T> class B<T> = other: A<T>")
        names = typer.DeclarationPass().visit_file(file, t.Context())
        first, second = file.definitions
        visitor = typer.SignaturePass()
        sub1 = visitor.visit(first, names)
        sub2 = visitor.visit(second, names)
        context = visitor.resolve(names, t.Substitution.compose(sub2, sub1))
        self.assertTrue(
            all(isinstance(d.scheme.body, t.VarType) for d in names.definitions)
        )
        for definition in context.definitions:
            self.assertIsInstance(definition.scheme.body, t.ClassType)
            self.assertEqual(len(definition.scheme.formals), 1)
            self.assertFalse(definition.scheme.free_vars())

    def test_scheme_helpers_preserve_error_locations(self) -> None:
        formal = t.VarType(loc=self.loc, is_strong=True)
        with self.assertRaises(typer.TypeCheckError) as creation:
            t.Scheme.create((formal,), self.int, self.loc)
        self.assertIs(creation.exception.loc, self.loc)
        scheme = t.Scheme.create((formal,), formal, self.loc)
        with self.assertRaises(typer.TypeCheckError) as instantiation:
            scheme.instantiate((), loc=self.loc)
        self.assertIs(instantiation.exception.loc, self.loc)

    def test_unhandled_visitors_raise_bare_not_implemented(self) -> None:
        for visitor in (typer.SignaturePass(), typer.MethodPass()):
            with self.assertRaises(NotImplementedError) as raised:
                visitor.visit(ast.BaseNode(loc=self.loc), t.Context())
            self.assertEqual(str(raised.exception), "")
        with self.assertRaises(NotImplementedError):
            typer.TypeVisitor(t.Context()).visit(ast.Type(loc=self.loc))
        with self.assertRaises(NotImplementedError):
            typer.ExprVisitor(t.Context()).visit_expr(ast.Expr(loc=self.loc))

    def test_all_examples(self) -> None:
        examples = Path(__file__).resolve().parents[1] / "examples"
        for path in sorted(examples.glob("*.snail")):
            with self.subTest(path=path):
                self.assertLess(len(path.read_text().splitlines()), 300)
                program = typer.check(
                    (
                        parser.parse(
                            source.File(path, path.read_bytes().decode("utf-8"))
                        ),
                    )
                )
                self.assertTrue(program.methods)

    def test_generic_calls_are_independent(self) -> None:
        program = check(
            textwrap.dedent("""\
            class M =
            def identity<T>(x: T) -> T = x
            def main() = {a=M.identity(1), b=M.identity<Text>("hello")}
            """)
        )
        output = result(program, "M", "main")
        assert isinstance(output, t.RecordType)
        self.assertEqual(tuple(f.type for f in output.fields), (self.int, self.text))

    def test_classes_named_construction_and_inferred_arguments(self) -> None:
        program = check(
            textwrap.dedent("""\
            class Box<T> = value: T
             def get(self) -> T = self.value
            class M = def main() = Box {value="hello"}.get()
            """)
        )
        self.assertEqual(result(program, "M", "main"), self.text)

    def test_forward_references_across_files(self) -> None:
        first = parsed("class A = def f(x) = B.g(x)", "a.snail")
        second = parsed("class B = def g(x: Int32) -> Int32 = x + 1", "b.snail")
        for files in [(first, second), (second, first)]:
            program = typer.check(files)
            self.assertEqual(result(program, "A", "f"), self.int)

    def test_let_generalization_and_return_inference(self) -> None:
        program = check(
            textwrap.dedent("""\
            class M = def main() =
            let empty = [] in
            let numbers: Array(Int32) = empty in
            let texts: Array(Text) = empty in
            {a=numbers, b=texts}
            """)
        )
        output = result(program, "M", "main")
        assert isinstance(output, t.RecordType)
        self.assertEqual(
            tuple(
                f.type.element for f in output.fields if isinstance(f.type, t.ArrayType)
            ),
            (self.int, self.text),
        )

    def test_recursive_classes_remain_finite(self) -> None:
        program = check(
            textwrap.dedent("""\
            class Link = next: Link
             def rest(self) -> Link = self.next
            """)
        )
        output = result(program, "Link", "rest")
        assert isinstance(output, t.ClassType)
        self.assertEqual(output.name, "Link")

    def test_static_and_instance_methods(self) -> None:
        program = check(
            textwrap.dedent("""\
            class Box<T> =
                value: T
                def get(self) -> T = self.value
                def copy(self, value: T) -> Box<T> = Box<T> {value=value}
                def make(value: T) -> Box<T> = Box<T> {value=value}
            class Main =
                def main() = Box<Int32>.make(1).copy(2).get()
            """)
        )
        self.assertEqual(result(program, "Main", "main"), self.int)
        box = program.context.lookup("Box", self.loc).scheme.body
        assert isinstance(box, t.ClassType)
        self.assertEqual(tuple(m.has_self for m in box.methods), (True, True, False))
        for text in (
            "class A = def f() = self",
            "class A = x: Int32 def f() = x",
            "class A = x: Int32 def f() = A.x",
            "class A = def f(self) = 1 def g() = A.f()",
            "class A = def f() = 1 def g() = A {}.f()",
        ):
            with self.subTest(text=text), self.assertRaises(typer.TypeCheckError):
                check(text)

    def test_bad_programs_report_source_locations(self) -> None:
        programs = [
            "class M = def f() = missing",
            'class M = def f() = [1, "a"]',
            "class M = def f() = if 1 then 2 else 3",
            'class M = def f() = if true then 1 else "a"',
            'class M = def f(x: Int32) = x def g() = M.f("a")',
            "class M = def f(x: Int32) = x def g() = M.f()",
            "class M = def f<T>(x: T) -> T = 1",
            "class M = def f<T>(x: Int32) = x",
            "class M = def f<T>(x: T) = x def g() = M.f<Int32, Text>(1)",
            "class A = x: Int32 class M = def f() = A {}",
            'class A = x: Int32 class M = def f() = A {x="a"}',
            "class A = x: Int32 class M = def f() = A {x=1, x=2}",
            "class A = class M = def f() = A {}.missing()",
            "class A extends B = class B extends A =",
            "class A extends Int32 =",
            "class M = def g(x) = x def f<T>(x: T) -> T = M.g(x)",
            'class M = def f() = [1]["a"]',
            "class M = def f() = self.nope",
            "class M = def f() = M.f(1)",
            "class M = def f() = if x: Int32 = 1 then x else x",
            "class M = def f() = 1 class M =",
        ]
        for text in programs:
            with (
                self.subTest(text=text),
                self.assertRaises(typer.TypeCheckError) as raised,
            ):
                check(text)
            self.assertEqual(raised.exception.loc.source.path, Path("test.snail"))


#
# Test helpers
#


def check(text: str) -> typer.Program:
    return typer.check((parsed(text),))


def result(program: typer.Program, owner: str, method: str) -> t.Type:
    return next(
        m.signature.result
        for m in program.methods
        if m.owner == owner and m.definition.name == method
    )


def parsed(text: str, name: str = "test.snail") -> ast.File:
    return parser.parse(source.File(Path(name), text))


def mutate(value: object, name: str, replacement: object) -> None:
    setattr(value, name, replacement)


parser = Parser()


if __name__ == "__main__":
    unittest.main()
