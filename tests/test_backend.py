import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from contextlib import nullcontext
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from snail import ast, dist, lir, lower, parser, source, vocab, wasm
from snail.excepts import UserError
from snail.parser import ParseError

__all__ = ["BackendTests"]


WASM_AS = shutil.which("wasm-as")
NODE = shutil.which("node")
HAS_TOOLS = all(shutil.which(name) for name in ("wasm-as", "wasm-opt", "node"))

#
# Compiler and integration tests
#


class BackendTests(unittest.TestCase):
    def test_browser_runner(self) -> None:
        loc = parse("struct Main = def main() = 0").loc
        bundle = dist.Bundle(Path("build/main.wasm"), Path("build/main.html"))
        serve = Mock(side_effect=KeyboardInterrupt)
        instance = SimpleNamespace(server_port=12345, serve_forever=serve)
        with (
            patch.object(
                dist, "ThreadingHTTPServer", return_value=nullcontext(instance)
            ) as server,
            patch.object(dist.webbrowser, "open") as open_browser,
            patch("builtins.print"),
        ):
            self.assertEqual(dist.execute(bundle, loc), 0)
            server.assert_called_once()
            open_browser.assert_called_once_with("http://127.0.0.1:12345/main.html")
            serve.assert_called_once()

    def test_static_calls_and_extern_signatures(self) -> None:
        file = parse(
            'struct Print = extern print_utf8(text: Array<UInt8>) from "print" struct Main = def main() = Print.print_utf8("hello".utf8())'
        )
        print_struct, main_struct = file.definitions
        assert isinstance(print_struct, ast.Struct)
        assert isinstance(main_struct, ast.Struct)
        self.assertEqual(print_struct.def_list[0].link_name, "print")
        self.assertIsInstance(main_struct.def_list[0].body, ast.StaticMethodCallExpr)
        module = lower.lower((file,), "Main")
        extern = next(f for f in module.functions if f.link_name is not None)
        self.assertEqual(extern.result, lir.Scalar("i32"))
        for text in (
            'struct A = extern f(self) from "f"',
            'struct A = extern f(x) from "f"',
            "struct A = def f() = A.field",
            "extern Print = print(text: Text)",
        ):
            with self.subTest(text=text), self.assertRaises(ParseError):
                parse(text)

    def test_only_reachable_specializations_are_lowered(self) -> None:
        module = compile_text(
            textwrap.dedent("""\
            struct Main =
                def main() = Identity.id(1) + Identity.id(2)
                def unused() = false + 1
            struct Identity =
                def id<T>(value: T) -> T = value
            """)
        )
        self.assertEqual(
            [f.name for f in module.functions], ["Main.main", "Identity.id<Int32>"]
        )
        text = lir.format_lir(module)
        self.assertIn("(call Identity.id<Int32> 1)", text)
        self.assertIn('(func $"Identity.id<Int32>"', wasm.emit(module))

    def test_rule_diagnostics(self) -> None:
        cases = (
            ("struct Main = def main(self) = 0", "entry main must be static"),
            ("struct Main = def main(x: Int32) = x", "entry main must be static"),
            ("struct Main<T> = value: T def main() = 0", "non-generic struct"),
            (
                "struct Main = def main() = 1.5 & 2.5",
                "operator & is not defined for Float64",
            ),
            ("struct Main = def main() = -true", "operator - is not defined for Bool"),
            (
                'struct Main = def main() = "a" + "b"',
                "operator + is not defined for Text",
            ),
            ("struct Main = def main() = Int32(true)", "cannot convert Bool to Int32"),
            ("struct Main = def main() = []", "annotate the type of an empty array"),
            (
                "struct Main = def main() = if true then 1 else false",
                "branches have types",
            ),
            (
                "struct Main = def f(n: Int32) = Main.f(n) def main() = Main.f(1)",
                "needs a return type",
            ),
            (
                "interface I = def f(self) -> Int32 def g(self) -> Int32 = 1 "
                "struct S with I = def f(self) -> Int32 = 2 def g(self) -> Int32 = 3 "
                "struct Main = def main() = 0",
                "S.g would override I.g",
            ),
            (
                "interface I = def f(self) -> Int32 struct S with I = x: Int32 "
                "struct Main = def main() = let i: I = S { x = 1 } in 0",
                "S does not implement I.f",
            ),
            (
                "interface I = def f(self) -> Int32 struct S with I = def f(self) = true "
                "struct Main = def main() = let i: I = S {} in 0",
                "S.f must take () -> Int32 to implement I",
            ),
            (
                "interface I = def f(self) -> Int32 struct S = x: Int32 "
                "struct Main = def main() = let i: I = S { x = 1 } in 0",
                "expected I, found S",
            ),
            (
                "interface I = def f(self) -> Int32 struct S with I = def f(self) -> Int32 = 1 "
                "struct T = x: Int32 "
                "struct Main = def main() = let i: I = S {} in if t: T = i then 1 else 0",
                "T is not a struct implementing I",
            ),
            (
                "struct S = x: Int32 struct Main = def main() = if s: S = S { x = 1 } then 1 else 0",
                "only an interface value can be downcast",
            ),
            (
                "struct S with Int32 = x: Int32",
                "a struct can only implement interfaces",
            ),
            (
                "struct Box<T> = value: T def make<U>() -> Box<U> = Box<U> { value = 1 } "
                "struct Main = def main() = Box<Int32>.make()",
                "cannot infer U",
            ),
            (
                "struct Box<T> = value: T "
                "struct Main = def grow<T>(x: T) -> Int32 = Main.grow(Box { value = x }) "
                "def main() = Main.grow(1)",
                "more than 512 specializations",
            ),
        )
        for text, message in cases:
            with self.subTest(text=text), self.assertRaises(UserError) as raised:
                compile_text(text)
            self.assertIn(message, raised.exception.message)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_numeric_control_flow_and_recursion(self) -> None:
        cases = (
            ("struct Main = def main() = 2 + 3 * 4", "14"),
            ("struct Main = def main() = let x = 1 in (let x = 2 in x) + x", "3"),
            (
                "struct Main = def main() = let x = 1 in (if false then let x = 2 in x else x) + x",
                "2",
            ),
            ("struct Main = def main() = if !(1.5 > 2.0) then 1 else 0", "1"),
            (
                "struct Main = def main() = if false then 7 else if true then 9 else 11",
                "9",
            ),
            ("struct Main = def main() = if false && (1 / 0 == 0) then 7 else 9", "9"),
            ("struct Main = def main() = if true || (1 / 0 == 0) then 7 else 9", "7"),
            (
                "struct Main = def fib(n: Int32) -> Int32 = if n <= 1 then n else Main.fib(n - 1) + Main.fib(n - 2) def main() = Main.fib(10)",
                "55",
            ),
            ("struct Main = def main() = let x = if true then 4 else 5 in x * 2", "8"),
            ("struct Main = def main() = Int32(UInt8(300))", "44"),
            ("struct Main = def main() = Int32(Int8(200))", "-56"),
            ("struct Main = def main() = Int32(Float64(7) / 2.0)", "3"),
            (
                "struct Main = def main() = Int32(Int64(1) << Int64(40) >> Int64(38))",
                "4",
            ),
            # Tail calls keep a deep loop from exhausting the stack.
            (
                "struct Main = def loop(n: Int32, acc: Int32) -> Int32 = if n == 0 then acc else Main.loop(n - 1, acc + 1) def main() = Main.loop(1000000, 0)",
                "1000000",
            ),
        )
        for text, expected in cases:
            with self.subTest(text=text):
                self.assertEqual(execute(compile_text(text)), expected)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_records_arrays_and_specializations(self) -> None:
        cases = (
            ("struct Main = def main() = [4, 8][1]", "8"),
            (
                "struct Main = def main() = (if true then {b=2, a=1} else {a=3, b=4}).a",
                "1",
            ),
            (
                "struct Box<T> = value: T def get(self) -> T = self.value def copy(self, value: T) -> Box<T> = Box<T> {value=value} struct Main = def main() = Box {value=1}.copy(2).get()",
                "2",
            ),
            (
                "struct Identity = def id<T>(x: T) -> T = x struct Main = def main() = let first = Identity.id(4) in if Identity.id(true) then first else 0",
                "4",
            ),
            (
                "struct Pair = left: Int32 right: Int32 def sum(self) -> Int32 = left + right struct Main = def main() = Pair {right=4, left=3}.sum()",
                "7",
            ),
        )
        for text, expected in cases:
            with self.subTest(text=text):
                self.assertEqual(execute(compile_text(text)), expected)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_interfaces_dispatch_and_downcast(self) -> None:
        shapes = textwrap.dedent("""\
            interface Shape =
                def area(self) -> Int32
                def twice(self) -> Int32 = self.area() * 2
            struct Square with Shape =
                side: Int32
                def area(self) -> Int32 = side * side
            ## Same fields as Square: a downcast still tells them apart.
            struct Other with Shape =
                side: Int32
                def area(self) -> Int32 = 0
            struct Rect with Shape =
                w: Int32
                h: Int32
                def area(self) -> Int32 = w * h
            struct Main =
                def side(shape: Shape) -> Int32 =
                    if s: Square = shape then s.side else -1
            """)
        cases = (
            ("def main() = let s: Shape = Rect { w = 2, h = 5 } in s.area()", "10"),
            ("def main() = Square { side = 3 }.twice()", "18"),
            (
                "def main() = let a: Array<Shape> = [Square { side = 3 }, Rect { w = 2, h = 5 }] in a[0].twice() + a[1].twice()",
                "38",
            ),
            ("def main() = Main.side(Square { side = 3 })", "3"),
            ("def main() = Main.side(Other { side = 3 })", "-1"),
            ("def main() = Main.side(Rect { w = 1, h = 1 })", "-1"),
        )
        for main, expected in cases:
            with self.subTest(main=main):
                self.assertEqual(
                    execute(compile_text(shapes + "    " + main)), expected
                )

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_examples(self) -> None:
        examples = Path(__file__).parent.parent / "examples"
        entries = {
            "arrays_records": "CollectionDemo",
            "fibonacci": "Fibonacci",
            "generics": "GenericDemo",
            "hello_world": "HelloWorld",
            "interfaces": "ClassDemo",
        }
        for path in sorted(examples.glob("*.snail")):
            with self.subTest(path=path.name):
                file = parser.Parser().parse(source.File(path, path.read_text()))
                wasm.emit(lower.lower((file,), entries[path.stem]))

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_utf8_runtime_bundles_and_cli(self) -> None:
        text = 'struct Main = def main() = Print.print_utf8("héllo 🌍\\n".utf8()); Print.print_utf8("done".utf8()) struct Print = extern print_utf8(text: Array<UInt8>) from "snail_runtime__print_utf8"'
        file = parse(text)
        module = lower.lower((file,), "Main")
        assert NODE is not None
        with tempfile.TemporaryDirectory() as directory:
            targets: tuple[vocab.Target, ...] = ("nodejs", "browser")
            for target in targets:
                bundle = dist.build(
                    wasm.emit(module), Path(directory) / target, target, file.loc
                )
                command = (NODE, str(bundle.entry))
                if target == "browser":
                    runtime = bundle.entry.with_name("snail_runtime_browser.mjs")
                    harness = (
                        'const {readFile} = await import("node:fs/promises");'
                        "globalThis.fetch = async url => new Response(await readFile(url));"
                        "globalThis.document = {getElementById: () => ({append: text => process.stdout.write(text)}), createTextNode: text => text};"
                        f"const {{instantiate}} = await import({str(runtime)!r});"
                        f"(await instantiate({str(bundle.wasm)!r})).exports.main();"
                    )
                    command = (NODE, "--input-type=module", "-e", harness)
                    self.assertIn(
                        'from "./snail_runtime_browser.mjs"', bundle.entry.read_text()
                    )
                result = subprocess.run(
                    command, capture_output=True, text=True, check=True
                )
                self.assertEqual(result.stdout, "héllo 🌍\ndone")
            path = Path(directory) / "hello.snail"
            path.write_text(text)
            result = subprocess.run(
                (
                    sys.executable,
                    "-m",
                    "snail.cli",
                    "build",
                    str(path),
                    "Main",
                    "--target",
                    "nodejs",
                ),
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(
                Path(result.stdout.strip()).with_name("Main.wasm").is_file()
            )

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_run_command(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "hello.snail"
            path.write_text(
                'struct Main = def main() = Print.print_utf8("hello".utf8()) struct Print = extern print_utf8(text: Array<UInt8>) from "snail_runtime__print_utf8"'
            )
            command = [sys.executable, "-m", "snail.cli", "run", str(path), "Main"]
            result = subprocess.run(
                command, cwd=directory, capture_output=True, text=True
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, "hello")
            path.write_text("struct Main = def main() = 1 / 0")
            result = subprocess.run(
                command, cwd=directory, capture_output=True, text=True
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("RuntimeError", result.stderr)


#
# Test helpers
#


def execute(module: lir.Module) -> str:
    assert WASM_AS is not None and NODE is not None
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory)
        wat, binary = path / "input.wat", path / "input.wasm"
        wat.write_text(wasm.emit(module))
        subprocess.run(
            (WASM_AS, str(wat), "-o", str(binary), "--all-features"),
            check=True,
            capture_output=True,
            text=True,
        )
        script = f'const fs = await import("node:fs/promises"); const {{instance}} = await WebAssembly.instantiate(await fs.readFile({str(binary)!r}), {{snail_runtime: {{snail_runtime__print_utf8() {{}}}}}}); console.log(instance.exports.main());'
        result = subprocess.run(
            (NODE, "--input-type=module", "-e", script),
            check=True,
            capture_output=True,
            text=True,
        )
        return result.stdout.strip()


def compile_text(text: str) -> lir.Module:
    return lower.lower((parse(text),), "Main")


def parse(text: str) -> ast.File:
    return parser.Parser().parse(source.File(Path("backend.snail"), text))


if __name__ == "__main__":
    unittest.main()
