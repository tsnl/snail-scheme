import dataclasses
import json
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from contextlib import nullcontext
from pathlib import Path
from types import SimpleNamespace
from typing import cast
from unittest.mock import Mock, patch

from snail import ast, dist, lir, lower, parser, source, typer, vocab, wasm
from snail import types as t
from snail.excepts import UserError
from snail.parser import ParseError

__all__ = ["BackendTests"]


WASM_AS = shutil.which("wasm-as")
NODE = shutil.which("node")
HAS_TOOLS = all(
    shutil.which(name) for name in ("wasm-as", "wasm-opt", "wasm-merge", "node")
)

#
# Compiler and integration tests
#


class BackendTests(unittest.TestCase):
    def test_browser_runner(self) -> None:
        module = compile_text("class Main = def main() = 0")
        bundle = dist.Bundle(
            Path("build/main.wasm"), Path("build/main.mjs"), Path("build/main.html")
        )
        serve = Mock(side_effect=KeyboardInterrupt)
        instance = SimpleNamespace(server_port=12345, serve_forever=serve)
        with (
            patch.object(
                dist, "ThreadingHTTPServer", return_value=nullcontext(instance)
            ) as server,
            patch.object(dist.webbrowser, "open") as open_browser,
            patch("builtins.print"),
        ):
            self.assertEqual(dist.execute(bundle, module.loc), 0)
            server.assert_called_once()
            open_browser.assert_called_once_with("http://127.0.0.1:12345/main.html")
            serve.assert_called_once()

    def test_static_calls_and_extern_signatures(self) -> None:
        file = parse(
            'class Print = extern print_utf8(text: Array(UInt8)) from "print" class Main = def main() = Print.print_utf8("hello".utf8())'
        )
        print_class, main_class = file.definitions
        assert isinstance(print_class, ast.Class) and isinstance(main_class, ast.Class)
        self.assertEqual(print_class.def_list[0].link_name, "print")
        self.assertIsInstance(main_class.def_list[0].body, ast.StaticMethodCallExpr)
        program = typer.check((file,))
        self.assertEqual(
            program.methods[0].signature.result, t.PrimitiveType(name="Unit")
        )
        for text in (
            'class A = extern f(self) from "f"',
            'class A = extern f(x) from "f"',
            'class A = extern f() from ""',
        ):
            with self.subTest(text=text), self.assertRaises(UserError):
                typer.check((parse(text),))
        with self.assertRaises(ParseError):
            parse("class A = def f() = A.field")
        with self.assertRaises(ParseError):
            parse("extern Print = print(text: Text)")

    def test_ir_is_immutable_and_specializes_reachable_methods(self) -> None:
        module = compile_text(
            textwrap.dedent("""\
            class Main =
                def main() = Identity.id(1) + Identity.id(2)
                def unused() = false
            class Identity =
                def id<T>(value: T) -> T = value
            """)
        )
        self.assertEqual(len(module.functions), 2)
        self.assertTrue(all(dataclasses.is_dataclass(f) for f in module.functions))
        self.assertIsInstance(module.functions, tuple)
        for function in module.functions:
            values = tuple(
                i.result.name for b in function.blocks for i in b.instructions
            )
            self.assertEqual(len(values), len(set(values)))
        self.assertIn("(loop $dispatch", wasm.emit(module))

    def test_entry_and_unsupported_operator_diagnostics(self) -> None:
        for text in (
            "class Main = def main(self) = 0",
            "class Main = def main(x: Int32) = x",
            "class Main<T> = value: T def main() = 0",
            "class Main = def main()",
        ):
            with self.subTest(text=text), self.assertRaises(UserError):
                compile_text(text)
        with self.assertRaises(UserError):
            wasm.emit(compile_text("class Main = def main() = 1.5 & 2.5"))

    def test_polymorphic_literal_bindings(self) -> None:
        module = compile_text(
            textwrap.dedent("""\
            class Main =
                def main() =
                    let empty = [] in
                    let numbers: Array(Int32) = empty in
                    let texts: Array(Text) = empty in
                    {numbers = numbers, texts = texts}
            """)
        )
        self.assertEqual(sum(layout.is_array for layout in module.layouts), 3)
        self.assertIn("define @Main_main", lir.format_lir(module))
        self.assertIn("array.new_fixed", wasm.emit(module))

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_numeric_control_flow_and_recursion(self) -> None:
        cases = (
            ("class Main = def main() = 2 + 3 * 4", "14"),
            ("class Main = def main() = let x = 1 in (let x = 2 in x) + x", "3"),
            (
                "class Main = def main() = let x = 1 in (if false then let x = 2 in x else x) + x",
                "2",
            ),
            ("class Main = def main() = if 2 && 3 then 1 else 0", "1"),
            ("class Main = def main() = if !0.0 then 1 else 0", "1"),
            (
                "class Main = def main() = if false then 7 else if true then 9 else 11",
                "9",
            ),
            ("class Main = def main() = if false && (1 / 0 == 0) then 7 else 9", "9"),
            ("class Main = def main() = if true || (1 / 0 == 0) then 7 else 9", "7"),
            (
                "class Main = def fib(n: Int32) -> Int32 = if n <= 1 then n else Main.fib(n - 1) + Main.fib(n - 2) def main() = Main.fib(10)",
                "55",
            ),
            ("class Main = def main() = let x = if true then 4 else 5 in x * 2", "8"),
        )
        for text, expected in cases:
            with self.subTest(text=text):
                self.assertEqual(execute(compile_text(text)), expected)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_records_arrays_and_specializations(self) -> None:
        cases = (
            ("class Main = def main() = [4, 8][1]", "8"),
            (
                "class Main = def main() = (if true then {b=2, a=1} else {a=3, b=4}).a",
                "1",
            ),
            (
                "class Box<T> = value: T def get(self) -> T = self.value def copy(self, value: T) -> Box<T> = Box<T> {value=value} class Main = def main() = Box {value=1}.copy(2).get()",
                "2",
            ),
            (
                "class Identity = def id<T>(x: T) -> T = x class Main = def main() = let first = Identity.id(4) in if Identity.id(true) then first else 0",
                "4",
            ),
            (
                "class Base = x: Int32 def get(self) = self.x class Child extends Base = y: Int32 class Main = def main() = Child {x=3,y=4}.get()",
                "3",
            ),
            (
                "class A = x: Int32 class B = x: Int32 class Main = def main() = if b: B = A {x=3} then b.x else 9",
                "9",
            ),
            (
                "class A = x: Int32 class Main = def main() = if a: A = A {x=3} then a.x else 9",
                "3",
            ),
        )
        for text, expected in cases:
            with self.subTest(text=text):
                self.assertEqual(execute(compile_text(text)), expected)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_utf8_runtime_bundles_and_cli(self) -> None:
        text = 'class Main = def main() = Print.print_utf8("héllo 🌍\\n".utf8()); Print.print_utf8("done".utf8()) class Print = extern print_utf8(text: Array(UInt8)) from "snail_runtime__print_utf8"'
        module = compile_text(text)
        assert NODE is not None
        with tempfile.TemporaryDirectory() as directory:
            targets: tuple[vocab.Target, ...] = ("nodejs", "browser")
            for target in targets:
                bundle = dist.build(
                    wasm.emit(module), Path(directory) / target, target, module.loc
                )
                command = (NODE, str(bundle.script))
                if target == "browser":
                    harness = (
                        'const {readFile} = await import("node:fs/promises");'
                        "globalThis.fetch = async url => new Response(await readFile(url));"
                        "globalThis.document = {getElementById: () => ({append: text => process.stdout.write(text)}), createTextNode: text => text};"
                        f"await import({str(bundle.script)!r});"
                    )
                    command = (NODE, "--input-type=module", "-e", harness)
                result = subprocess.run(
                    command, capture_output=True, text=True, check=True
                )
                self.assertEqual(result.stdout, "héllo 🌍\ndone")
                runtime_script = bundle.script.with_name(f"{target}.min.mjs")
                runtime_map = bundle.script.with_name(f"{target}.min.js.map")
                self.assertIn(
                    f"sourceMappingURL={target}.min.js.map", runtime_script.read_text()
                )
                mapping = cast(dict[str, object], json.loads(runtime_map.read_text()))
                sources = cast(list[str], mapping["sources"])
                contents = cast(list[str], mapping["sourcesContent"])
                self.assertTrue(any(name.endswith("common.ts") for name in sources))
                self.assertTrue(any(name.endswith(f"{target}.ts") for name in sources))
                self.assertTrue(
                    any("snail_runtime__print_utf8" in text for text in contents)
                )
                if target == "browser":
                    self.assertNotIn("node:fs", runtime_script.read_text())
                else:
                    self.assertNotIn("document", runtime_script.read_text())
                if target == "browser":
                    assert bundle.html is not None
                    self.assertIn('src="./browser.mjs"', bundle.html.read_text())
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
            self.assertTrue(Path(result.stdout.strip()).with_suffix(".wasm").is_file())

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_run_command(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "hello.snail"
            path.write_text(
                'class Main = def main() = Print.print_utf8("hello".utf8()) class Print = extern print_utf8(text: Array(UInt8)) from "snail_runtime__print_utf8"'
            )
            command = [sys.executable, "-m", "snail.cli", "run", str(path), "Main"]
            result = subprocess.run(
                command, cwd=directory, capture_output=True, text=True
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, "hello")
            path.write_text("class Main = def main() = 1 / 0")
            result = subprocess.run(
                command, cwd=directory, capture_output=True, text=True
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("RuntimeError", result.stderr)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_runtime_linking_and_signature_validation(self) -> None:
        module = compile_text(
            'class Main = extern answer() -> Int32 from "answer" def main() = Main.answer()'
        )
        assert WASM_AS is not None and NODE is not None
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            runtime = path / "runtime.wat"
            binary = path / "runtime.wasm"
            runtime.write_text(
                '(module (func (export "answer") (result i32) (i32.const 42)))'
            )
            subprocess.run(
                (WASM_AS, str(runtime), "-o", str(binary), "--all-features"),
                check=True,
                capture_output=True,
            )
            javascript = (
                Path(dist.__file__).with_name("runtime") / "nodejs.min.js"
            ).read_text()
            self.enterContext(
                patch.object(
                    dist, "build_runtime", return_value=dist.Runtime(javascript, binary)
                )
            )
            bundle = dist.build(
                wasm.emit(module), path / "linked", "nodejs", module.loc
            )
            result = subprocess.run(
                (
                    NODE,
                    "--input-type=module",
                    "-e",
                    f"const m = await import({str(bundle.script)!r}); console.log(m.main());",
                ),
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.stdout.strip(), "42")
            runtime.write_text(
                '(module (func (export "answer") (result f64) (f64.const 42)))'
            )
            subprocess.run(
                (WASM_AS, str(runtime), "-o", str(binary), "--all-features"),
                check=True,
                capture_output=True,
            )
            with self.assertRaises(UserError):
                dist.build(wasm.emit(module), path / "bad", "nodejs", module.loc)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_linked_gc_array_abi(self) -> None:
        module = compile_text(
            'class Main = extern length(bytes: Array(UInt8)) -> Int32 from "length" def main() = let record = {text="hello"} in Main.length(record.text.utf8())'
        )
        assert WASM_AS is not None and NODE is not None
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            runtime = path / "runtime.wat"
            binary = path / "runtime.wasm"
            runtime.write_text(
                '(module (type $bytes (array i8)) (func (export "length") (param $value (ref null $bytes)) (result i32) (array.len (local.get $value))))'
            )
            subprocess.run(
                (WASM_AS, str(runtime), "-o", str(binary), "--all-features"),
                check=True,
                capture_output=True,
            )
            javascript = (
                Path(dist.__file__).with_name("runtime") / "nodejs.min.js"
            ).read_text()
            self.enterContext(
                patch.object(
                    dist, "build_runtime", return_value=dist.Runtime(javascript, binary)
                )
            )
            bundle = dist.build(
                wasm.emit(module), path / "linked", "nodejs", module.loc
            )
            result = subprocess.run(
                (
                    NODE,
                    "--input-type=module",
                    "-e",
                    f"const m = await import({str(bundle.script)!r}); console.log(m.main());",
                ),
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.stdout.strip(), "5")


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
        script = f'const fs = await import("node:fs/promises"); const {{instance}} = await WebAssembly.instantiate(await fs.readFile({str(binary)!r})); console.log(instance.exports.main());'
        result = subprocess.run(
            (NODE, "--input-type=module", "-e", script),
            check=True,
            capture_output=True,
            text=True,
        )
        return result.stdout.strip()


def compile_text(text: str) -> lir.Module:
    return lower.lower(typer.check((parse(text),)), "Main")


def parse(text: str) -> ast.File:
    return parser.Parser().parse(source.File(Path("backend.snail"), text))


if __name__ == "__main__":
    unittest.main()
