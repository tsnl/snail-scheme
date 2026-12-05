import itertools
import math
import shutil
import struct
import subprocess
import sys
import tempfile
import textwrap
import unittest
from contextlib import nullcontext
from fractions import Fraction
from pathlib import Path
from types import SimpleNamespace
from typing import cast
from unittest.mock import Mock, patch

from snail import ast, dist, lir, lower, modules, parser, source, vocab, wasm
from snail.excepts import UserError
from snail.parser import ParseError

__all__ = ["BackendTests"]


WASM_AS = shutil.which("wasm-as")
NODE = shutil.which("node")
HAS_TOOLS = all(shutil.which(name) for name in ("wasm-as", "wasm-opt", "node"))
ARCHES: tuple[vocab.Arch, ...] = ("wasm32", "wasm64")

#
# Compiler and integration tests
#


class BackendTests(unittest.TestCase):
    def test_browser_runner(self) -> None:
        loc = parse("struct Main impl Main = def main() = 0").loc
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
            'struct Print impl Print = extern def print_utf8(text: Span<UInt8>) from "print" struct Main impl Main = def main() = Print.print_utf8("hello".utf8())'
        )
        _, print_impl, _, main_impl = file.definitions
        assert isinstance(print_impl, ast.Impl)
        assert isinstance(main_impl, ast.Impl)
        self.assertEqual(print_impl.def_list[0].link_name, "print")
        self.assertIsNone(print_impl.def_list[0].body)
        self.assertIsInstance(main_impl.def_list[0].body, ast.StaticMethodCallExpr)
        module = lower.lower((modules.Source("main", file),), "Main")
        extern = next(f for f in module.functions if f.link_name is not None)
        self.assertEqual(extern.result, lir.Empty())
        # A struct holds fields alone, and a trait declares no imports.
        for text in (
            'struct A { extern def f() from "f" }',
            'trait T = extern def f() from "f"',
            'struct A impl A = extern def f(x) from "f"',
            'struct A impl A = extern f(x: Int32) from "f"',
            "struct A impl A = def f() = A.field",
            "extern Print = print(text: Text)",
        ):
            with self.subTest(text=text), self.assertRaises(ParseError):
                parse(text)
        # The host supplies one function for an import, not one per type.
        for text in (
            'struct A impl A = extern def f<T: Any>(x: T) from "f"',
            'struct A<T: Any> { x: T } for<T: Any> impl A<T> = extern def f() from "f"',
        ):
            with self.subTest(text=text), self.assertRaises(UserError) as raised:
                compile_text(text + " struct Main impl Main = def main() = ()")
            self.assertEqual(raised.exception.id, "extern-signature")

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_an_extern_def_is_a_method(self) -> None:
        # It may take `self`, sit beside defined methods, and satisfy a trait.
        declarations = textwrap.dedent("""\
            trait Sink =
                def write(self, text: Text)
                def line(self, text: Text) = self.write(fmt("{}\\n", text))
            struct Console { tag: Int32 }
            impl Console: Sink =
                extern def write(self, text: Text) from "snail_runtime__write_to"
            struct Null
            impl Null: Sink =
                extern def write(self, text: Text) from "snail_runtime__print_utf8"
            struct G
            impl G =
                def twice<S: Sink>(sink: S, text: Text) = sink.line(text); sink.line(text)
            """)
        text = main_program('G.twice(Null {}, "to a trait")', declarations)
        self.assertEqual(run(text), "to a trait\nto a trait\n")
        # The host is handed `self` first, then the text, each by its address.
        wat = wasm.emit(
            compile_text(main_program('Console { tag = 1 }.line("x")', declarations))
        )
        self.assertIn(
            '(import "snail_runtime" "snail_runtime__write_to" (func $"main.Console as main.Sink.write" (param $"self" i32) (param $"text" i32)))',
            wat,
        )
        failures = {
            # An extern def is held to the trait's signature like any method.
            'trait Tr =\n    def f(self) -> Int32\nstruct S\nimpl S: Tr =\n    extern def f(self) -> Text from "f"': "signature-mismatch",
            'trait Tr =\n    def f(self) -> Int32 = 1\nstruct S\nimpl S: Tr =\n    extern def f(self) -> Int32 from "f"': "override",
        }
        for extra, id_ in failures.items():
            with self.subTest(extra=extra):
                with self.assertRaises(UserError) as raised:
                    compile_text(main_program('Print.print("x")', extra))
                self.assertEqual(raised.exception.id, id_)

    def test_only_reachable_specializations_are_lowered(self) -> None:
        module = compile_text(
            textwrap.dedent("""\
            struct Main
            impl Main =
                def main() -> Int32 = Identity.id(1) + Identity.id(2)
                def unused() -> Text = Identity.id("never lowered")
            struct Identity
            impl Identity =
                def id<T: Any>(value: T) -> T = value
            """)
        )
        self.assertEqual(
            [f.name for f in module.functions],
            ["main.Main.main", "main.Identity.id<Int32>"],
        )
        text = lir.format_lir(module)
        self.assertIn("(call main.Identity.id<Int32> 1)", text)
        self.assertIn('(func $"main.Identity.id<Int32>"', wasm.emit(module))

    def test_rule_diagnostics(self) -> None:
        cases = (
            (
                "struct Main impl Main = def main(self) = ()",
                "invalid-entry",
            ),
            (
                "struct Main impl Main = def main(x: Int32) = ()",
                "invalid-entry",
            ),
            (
                "struct Main<T: Any> { value: T } for<T: Any> impl Main<T> = def main() = ()",
                "invalid-entry",
            ),
            (
                "struct Main impl Main = def main() = 1.5 & 2.5",
                "undefined-operator",
            ),
            (
                "struct Main impl Main = def main() = -true",
                "undefined-operator",
            ),
            (
                'struct Main impl Main = def main() = "a" + "b"',
                "undefined-operator",
            ),
            (
                "struct Main impl Main = def main() = Int32(true)",
                "invalid-conversion",
            ),
            (
                "struct Main impl Main = def main() = let x: UInt8 = 256 in ()",
                "literal-out-of-range",
            ),
            (
                "struct Main impl Main = def main() = let x = [1].span() in let y = x[Int32(0)] in ()",
                "type-mismatch",
            ),
            (
                "struct Main impl Main = def main() = []",
                "missing-annotation",
            ),
            (
                "struct Main impl Main = def main() = let x = if true then 1 else false in ()",
                "type-mismatch",
            ),
            (
                "trait I = def f(self) -> Int32 def g(self) -> Int32 = 1 "
                "struct S impl S: I = def f(self) -> Int32 = 2 def g(self) -> Int32 = 3",
                "override",
            ),
            (
                "trait I = def f(self) -> Int32 struct S impl S: I",
                "missing-implementation",
            ),
            (
                "trait I = def f(self) -> Int32 struct S impl S: I = def h(self) = ()",
                "not-a-trait-method",
            ),
            ("struct S impl S: Int32", "not-a-trait"),
            (
                "struct Main impl Main = def main() = let a: Span<Int32> = [1, 2] in ()",
                "type-mismatch",
            ),
            (
                "struct Box<T> { value: T }",
                "unbounded-type-parameter",
            ),
            # Bounds hold wherever a type is written, used or not.
            (
                "trait Shape = def area(self) -> Int32 struct Inner<U: Shape> { u: U } struct Box<T: Any> { inner: Inner<T> }",
                "unsatisfied-bound",
            ),
            (
                "trait Shape = def area(self) -> Int32 struct Inner<U: Shape> { u: U } enum E<T: Any> = A { value: Inner<T> }",
                "unsatisfied-bound",
            ),
            (
                "trait Shape = def area(self) -> Int32 struct Inner<U: Shape> { u: U } struct S impl S = def f(x: Inner<Int32>) = ()",
                "unsatisfied-bound",
            ),
            (
                "trait Shape = def area(self) -> Int32 struct Inner<U: Shape> { u: U } for<T: Any> impl Inner<T> = def f(self) = ()",
                "unsatisfied-bound",
            ),
            (
                "trait Shape = def area(self) -> Int32 struct Inner<U: Shape> { u: U } trait K = def f(self) -> Inner<Bool>",
                "unsatisfied-bound",
            ),
            ("struct S derive(Show)", "not-derivable"),
            (
                "struct S struct Main impl Main = def main() = let b = S {} == S {} in ()",
                "undefined-operator",
            ),
            (
                "struct Main impl Main = def main() = let r = {a = 1} == {a = 1} in ()",
                "undefined-operator",
            ),
            (
                "struct Main impl Main = def same<T: Any>(a: T, b: T) -> Bool = a == b "
                "def main() = let b = Main.same(1, 1) in ()",
                "undefined-operator",
            ),
            (
                "struct S derive(Eq) struct Main impl Main = def main() = let b = S {} == S {} in ()",
                "unsatisfied-bound",
            ),
            ("trait E: Missing", "missing-symbol"),
            (
                "trait P = def p(self) -> Int32 trait E: P struct S impl S: E "
                "struct Main impl Main = def g<T: E>(x: T) = () def main() = Main.g(S {})",
                "unsatisfied-bound",
            ),
            (
                "trait A = def a(self) -> Int32 trait B = def b(self) -> Int32 for<T: B> impl T: A = def a(self) -> Int32 = self.b() for<T: A> impl T: B = def b(self) -> Int32 = self.a() struct Main impl Main = def main() = let x = 1.a() in ()",
                "bound-cycle",
            ),
            (
                "struct Main impl Main = def main() = let a: Arr<Int32, 2> = [1, 2, 3] in ()",
                "type-mismatch",
            ),
            (
                "struct Main impl Main = def main() = let a = [1].span() in let b: Arr<Int32, 1> = a in ()",
                "type-mismatch",
            ),
            (
                "struct S for<T: Any> impl S",
                "unconstrained-type-parameter",
            ),
            ("struct S<T: Int32> { x: T }", "not-a-trait"),
            (
                "trait I = def f(self) -> Int32 struct S impl S: I = def f(self) = () "
                "struct Main impl Main = def main() = let x = S {}.f() in ()",
                "signature-mismatch",
            ),
            (
                "trait I = def f(self) -> Int32 struct S "
                "impl S: I = def f(self) -> Int32 = 1 for<T: Any> impl T: I = def f(self) -> Int32 = 2 "
                "struct Main impl Main = def main() = let x = S {}.f() in ()",
                "overlapping-impls",
            ),
            (
                # Blanket impls that share only some types meet at a call.
                "trait A trait B trait I = def f(self) -> Int32 struct S "
                "impl S: A impl S: B "
                "for<T: A> impl T: I = def f(self) -> Int32 = 1 for<T: B> impl T: I = def f(self) -> Int32 = 2 "
                "struct Main impl Main = def main() = let x = S {}.f() in ()",
                "ambiguous-method",
            ),
            (
                "trait I = def f(self) -> Int32 struct S struct Main "
                "impl Main = def g<T: I>(x: T) = () def main() = Main.g(S {})",
                "unsatisfied-bound",
            ),
            (
                "trait I = def f(self) -> Int32 struct S struct B<T: I> { x: T } "
                "struct Main impl Main = def main() = let b = B { x = S {} } in ()",
                "unsatisfied-bound",
            ),
            (
                "trait I = def f(self) -> Int32 struct S "
                "struct Main impl Main = def main() = let i: I = S {} in ()",
                "trait-as-type",
            ),
            (
                "enum C = A | B { value: Int32 } struct Main impl Main = def f(c: C) -> Int32 = match c with | C.A -> 1 "
                "def main() = let x = Main.f(C.A) in ()",
                "non-exhaustive-match",
            ),
            (
                "enum C = A | B { value: Int32 } struct Main impl Main = def f(c: C) -> Int32 = match c with | C.A -> 1 | C.B { value = 0 } -> 2 "
                "def main() = let x = Main.f(C.A) in ()",
                "non-exhaustive-match",
            ),
            (
                "enum C = A | B { value: Int32 } struct Main impl Main = def main() = let x = C.D in ()",
                "missing-case",
            ),
            (
                "enum C = A | B { value: Int32 } struct Main impl Main = def main() = let x = C.B in ()",
                "field-mismatch",
            ),
            (
                "enum C = A | B { value: Int32 } struct Main impl Main = def main() = let x = C.A == C.A in ()",
                "undefined-operator",
            ),
            (
                "enum C = A | B { value: Int32 } struct Main impl Main = def main() = match 1 with | C.A -> () | _ -> ()",
                "pattern-mismatch",
            ),
            (
                "enum L<T: Any> = E | N { value: T } struct Main impl Main = def main() = let x = L.E in ()",
                "cannot-infer",
            ),
            (
                "struct Main impl Main = def main() = let f = |x| x in ()",
                "missing-annotation",
            ),
            (
                "enum C = A | B { value: Int32 } struct Main impl Main = def main() = let C.A = C.A in ()",
                "refutable-pattern",
            ),
            (
                "struct Main impl Main = def main() = let { a = 1 } = { a = 2 } in ()",
                "refutable-pattern",
            ),
            (
                "struct Main impl Main = def main() = let { a } = 1 in ()",
                "pattern-mismatch",
            ),
            (
                "struct Main impl Main = def main() = let { z } = { a = 1 } in ()",
                "missing-field",
            ),
            (
                "struct Main impl Main = def main() = let x = 1 in let y = x(2) in ()",
                "not-a-closure",
            ),
            (
                "struct Main impl Main = def main() = let f = |x: Int32| x in let y = f() in ()",
                "argument-count",
            ),
            (
                "struct Main impl Main = def main() = let f: Fn(Int32) -> Bool = |x| x in ()",
                "type-mismatch",
            ),
            # A type parameter is opaque: it has its bounds' methods alone.
            (
                "trait I = def f(self) -> Int32 struct S { x: Int32 } impl S: I = def f(self) -> Int32 = x struct Main impl Main = "
                "def g<T: I>(v: T) -> Int32 = v.x def main() = let y = Main.g(S { x = 1 }) in ()",
                "missing-field",
            ),
            (
                "trait I = def f(self) -> Int32 struct S { x: Int32 } impl S: I = def f(self) -> Int32 = x struct Main impl Main = "
                "def g<T: I>(v: T) -> Int32 = v def main() = let y = Main.g(S { x = 1 }) in ()",
                "type-mismatch",
            ),
            (
                "trait I = def f(self) -> Int32 struct S { x: Int32 } impl S: I = def f(self) -> Int32 = x struct Main impl Main = "
                "def g<T: Any>(v: T) -> Int32 = v.f() def main() = let y = Main.g(S { x = 1 }) in ()",
                "missing-method",
            ),
            (
                "struct Box<T: Any> { value: T } for<T: Any> impl Box<T> = def make<U: Any>() -> Int32 = 1 "
                "struct Main impl Main = def main() = let b = Box<Int32>.make() in ()",
                "cannot-infer",
            ),
            (
                "struct Box<T: Any> { value: T } "
                "struct Main impl Main = def grow<T: Any>(x: T) = Main.grow(Box { value = x }) "
                "def main() = Main.grow(1)",
                "specialization-limit",
            ),
        )
        for text, id_ in cases:
            with self.subTest(text=text):
                with self.assertRaises(UserError) as raised:
                    compile_text(text)
                self.assertEqual(raised.exception.id, id_)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_numeric_control_flow_and_recursion(self) -> None:
        cases = (
            (
                "struct Main impl Main = def main() -> Int32 = 2 + 3 * 4",
                "14",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = let x = 1 in (let x = 2 in x) + x",
                "3",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = let x = 1 in (if false then let x = 2 in x else x) + x",
                "2",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = if !(1.5 > 2.0) then 1 else 0",
                "1",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = if false then 7 else if true then 9 else 11",
                "9",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = if false and (1 / 0 == 0) then 7 else 9",
                "9",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = if true or (1 / 0 == 0) then 7 else 9",
                "7",
            ),
            (
                "struct Main impl Main = def fib(n: Int32) -> Int32 = if n <= 1 then n else Main.fib(n - 1) + Main.fib(n - 2) def main() -> Int32 = Main.fib(10)",
                "55",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = let x = if true then 4 else 5 in x * 2",
                "8",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = Int32(UInt8(300))",
                "44",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = let x: USize = 3 in Int32(x * 2 - 1)",
                "5",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = let b: UInt8 = 200 in Int32(b + 100)",
                "44",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = if 2 == USize(2) then 1 else 0",
                "1",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = Int32(Int8(200))",
                "-56",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = Int32(Float64(7) / 2.0)",
                "3",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = Int32(Int64(1) << Int64(40) >> Int64(38))",
                "4",
            ),
            # Tail calls keep a deep loop from exhausting the stack.
            (
                "struct Main impl Main = def loop(n: Int32, acc: Int32) -> Int32 = if n == 0 then acc else Main.loop(n - 1, acc + 1) def main() -> Int32 = Main.loop(1000000, 0)",
                "1000000",
            ),
        )
        for text, expected in cases:
            with self.subTest(text=text):
                self.assertEqual(execute(compile_text(text)), expected)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_zero_size_types_are_erased(self) -> None:
        program = textwrap.dedent("""\
            struct Marker
            struct Wrapped { marker: Marker, nothing: Unit }
            struct Mixed { a: Unit, b: Int32, c: Marker, d: Int32 }
            enum Maybe<T: Any> = None | Some { value: T }
            impl Mixed =
                def sum(self) -> Int32 = b + d
            struct Main
            impl Main =
                def id<T: Any>(x: T) -> T = x
                def count(xs: Span<Unit>) -> Int32 = Int32(xs.len())
                def payload(m: Maybe<Unit>) -> Int32 =
                    match m with
                    | Maybe.Some { value = () } -> 7
                    | Maybe.None -> 0
                def main() -> Int32 =
                    let u = () in
                    let w = Wrapped { marker = Marker {}, nothing = Main.id(u) } in
                    let m = Mixed { d = 4, c = w.marker, b = 3, a = w.nothing } in
                    let units: Arr<Unit, 3> = [(), (), ()] in
                    let none: Arr<Int32, 0> = [] in
                    m.sum() * 1000 + Main.count(units.span()) * 100 + Main.payload(Maybe.Some { value = () }) * 10 + Int32(none.len())
            """)
        module = compile_text(program)
        self.assertEqual(execute(module), "7370")
        # In a Mixed, `d` sits right after `b`: `a` and `c` take no room.
        wat = wasm.emit(module)
        total = next(
            f for f in wat.split("(func ") if f.startswith('$"main.Mixed.sum"')
        )
        self.assertIn("(i32.load offset=4 ", total)
        self.assertNotIn("offset=8", total)
        self.assertNotIn("Marker", wat)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_closures(self) -> None:
        program = textwrap.dedent("""\
            struct Point { x: Int32, y: Int32 }
            impl Point =
                def scaler(self) -> Fn(Int32) -> Int32 = |k| k * x + y
            struct Main
            impl Main =
                def apply(f: Fn(Int32) -> Int32, x: Int32) -> Int32 = f(x)
                def twice<T: Any>(f: Fn(T) -> T, x: T) -> T = f(f(x))
                def compose(f: Fn(Int32) -> Int32, g: Fn(Int32) -> Int32) -> Fn(Int32) -> Int32 = |x| g(f(x))
                def count(n: Int32, step: Fn(Int32) -> Int32) -> Int32 = if n == 0 then 0 else step(Main.count(n - 1, step))
                def main() -> Int32 =
                    let k = 3 in
                    let add = |x: Int32| x + k in
                    let unit = || () in
                    let u = unit() in
                    let both = Main.compose(add, |x| x * 10) in
                    Main.apply(|y| y * 2, 5) * 100000 + add(1) * 10000 + both(1) * 100
                        + Main.twice(add, 1) + Point { x = 2, y = 1 }.scaler()(4) * 1000000
            """)
        self.assertEqual(execute(compile_text(program)), "10044007")

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_equality_and_derive(self) -> None:
        program = textwrap.dedent("""\
            struct Point
            { x: Int32
            , y: Int32 }
            derive(PartialEq, Eq)

            enum Shape =
            | Circle { center: Point, radius: Float64 }
            | Square { corner: Point, side: Int32 }
            | Empty
            derive(PartialEq)

            enum List<T: Any> = Nil | Cons { head: T, tail: &List<T> }
            derive(PartialEq, Eq)

            struct Pair<A: Any, B: Any>
            { left: A
            , right: B }
            derive(PartialEq, Eq)

            struct Main

            impl Main =
                def same<T: PartialEq>(a: T, b: T) -> Bool = a == b
                def bit(b: Bool, place: Int32) -> Int32 = if b then place else 0
                def main() -> Int32 =
                    let p = Point { x = 1, y = 2 } in
                    let l = List.Cons { head = 1, tail = &List.Cons { head = 2, tail = &List<Int32>.Nil } } in
                    Main.bit(p == Point { y = 2, x = 1 }, 1)
                        + Main.bit(p != Point { x = 1, y = 3 }, 2)
                        + Main.bit(Shape.Circle { center = p, radius = 1.5 } == Shape.Circle { radius = 1.5, center = p }, 4)
                        + Main.bit(Shape.Circle { center = p, radius = 1.5 } == Shape.Square { corner = p, side = 1 }, 8)
                        + Main.bit(l == List.Cons { head = 1, tail = &List.Cons { head = 2, tail = &List.Nil } }, 16)
                        + Main.bit(l == List.Cons { head = 1, tail = &List.Nil }, 32)
                        + Main.bit("héllo" == "héllo", 64)
                        + Main.bit("a" != "b", 128)
                        + Main.bit([1, 2, 3].span() == [1, 2, 3].span(), 256)
                        + Main.bit(Main.same(Pair { left = p, right = "x" }, Pair { left = p, right = "x" }), 512)
                        + Main.bit(() == (), 1024)
                        + Main.bit(Shape.Empty == Shape.Empty, 2048)
            """)
        # Each comparison that holds sets its bit; the 8 and 32 ones must not.
        self.assertEqual(execute(compile_text(program)), "4055")

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_arrays_compare(self) -> None:
        declarations = textwrap.dedent("""\
            struct P { x: Int32, name: Text }
            derive(PartialEq, Eq)

            struct Grid { cells: Arr<Int32, 4>, at: P }
            derive(PartialEq)

            struct Never

            impl Never: PartialEq =
                def eq(self, other: Never) -> Bool = false

            struct Ask

            impl Ask =
                def same<T: PartialEq>(a: T, b: T) -> Bool = a == b
                def differ<T: Eq>(a: T, b: T) -> Bool = a != b
                def both(a: Arr<P, 2>, b: Arr<P, 2>) -> Bool = a == b
                def points(a: Arr<Pt, 3>, b: Arr<Pt, 3>) -> Bool = a == b
                def three(n: Int32) -> Arr<Pt, 3> =
                    [Pt { x = n, y = 1 }, Pt { x = 2, y = 2 }, Pt { x = 3, y = n }]

            struct Pt { x: Int32, y: Int32 }
            derive(PartialEq)
            """)
        setup = textwrap.dedent("""\
            let a = [1, 2, 3] in
            let b = [1, 2, 4] in
            let ps = [P { x = 1, name = fmt("a{}", 1) }, P { x = 2, name = "b" }] in
            let qs = [P { x = 1, name = "a1" }, P { x = 2, name = "b" }] in
            let rs = [P { x = 1, name = "a1" }, P { x = 2, name = "c" }] in
            let grid = Grid { cells = [1, 2, 3, 4], at = P { x = 0, name = "o" } } in
            let other = Grid { cells = [1, 2, 3, 5], at = P { x = 0, name = "o" } } in
            """)
        cases = {
            # Element by element, in order, by each element's own `==`.
            "a == a": True,
            "a == b": False,
            "a != b": True,
            "a != a": False,
            "a.eq([1, 2, 3])": True,
            "a.ne(b)": True,
            "PartialEq.eq(a, b)": False,
            "ps == qs": True,
            "ps == rs": False,
            '["a", "b"] != ["a", "c"]': True,
            "[[1, 2], [3, 4]] == [[1, 2], [3, 4]]": True,
            "[[1, 2], [3, 4]] == [[1, 2], [3, 5]]": False,
            "[[1, 2].span()] == [[1, 2].span()]": True,
            # NaN equals nothing, itself included.
            "[0.0 / 0.0] == [0.0 / 0.0]": False,
            # Arrays of nothing still ask their elements.
            "[(), ()] == [(), ()]": True,
            "[Never {}] == [Never {}]": False,
            "let none: Arr<Int32, 0> = [] in none == none": True,
            # An array meets a bound its elements meet, and is compared where
            # a struct, a box or a span holds it.
            "Ask.same(a, a)": True,
            "Ask.same(ps, rs)": False,
            "Ask.differ(a, b)": True,
            "Ask.both(ps, qs)": True,
            "Ask.both(ps, rs)": False,
            # Arrays compared as the last thing a method does, their elements
            # values in memory with nothing to count.
            "Ask.points(Ask.three(1), Ask.three(1))": True,
            "Ask.points(Ask.three(1), Ask.three(2))": False,
            "grid == grid": True,
            "grid == other": False,
            "&[[1, 2], [3, 4]] == &[[1, 2], [3, 4]]": True,
            "[a, b].span() == [a, b].span()": True,
            "[a, b].span() == [a, a].span()": False,
        }
        body = setup + "\n".join(f"show({case});" for case in cases) + "\n()"
        expected = "".join(f"{str(answer).lower()}\n" for answer in cases.values())
        program = main_program(body, declarations)
        for arch in ARCHES:
            with self.subTest(arch=arch):
                self.assertEqual(run(program, arch), expected)
        failures = {
            "show([1, 2] == [1, 2, 3])": "type-mismatch",
            "show([Ask {}] == [Ask {}])": "undefined-operator",
            "show([|x: Int32| x] == [|x: Int32| x])": "undefined-operator",
            # Floats are PartialEq only, and so are arrays of them.
            "show(Ask.differ([1.5], [1.5]))": "unsatisfied-bound",
        }
        for body, id_ in failures.items():
            with self.subTest(body=body), self.assertRaises(UserError) as raised:
                compile_text(main_program(body, declarations))
            self.assertEqual(raised.exception.id, id_)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_values_move_by_default(self) -> None:
        # Every case builds its texts as it runs, so each is a block on the
        # heap, and `run` fails a program that ends with a block not freed,
        # or freed twice.
        declarations = textwrap.dedent("""\
            struct K

            impl K =
                def make(n: Int32) -> Text = fmt("text{}", n)
                def eat(t: Text) -> USize = t.utf8().len()
                def both(a: Text, b: Text) -> Text = fmt("{}+{}", a, b)
                def twice(a: Text) -> Text = K.both(a, a)
                def pick(c: Bool, a: Text, b: Text) -> Text = if c then a else b
                def either(c: Bool, a: Text) -> USize = if c then K.eat(a) else 0
                def unused(a: Text, b: Text) -> Text = b
                def skip(c: Bool, a: Text) -> Bool = c and K.eat(a) == 5
                def later(a: Text) -> Text = a.concat(K.both(a, a))
                def all(n: Int32) -> Span<Text> = [K.make(n), K.make(n + 1)].span()
                def count(xs: Span<Text>) -> USize = xs.len()
                def last(xs: Span<Text>) -> Text = xs[K.count(xs) - 1]
                def loop(n: Int32, a: Text) -> USize =
                    if n == 0 then K.eat(a) else K.loop(n - 1, a)
                def apply(f: Fn(Text) -> Text, a: Text) -> Text = f(a)

            struct Pair { left: Text, right: Text }
            derive(PartialEq)

            impl Pair: Display =
                def display(self) -> Text = left.concat(right)

            impl Pair =
                def first(self) -> Text = left
                def later(self) -> Fn() -> Text = || left
                def other(self) -> Fn() -> Text = || right.concat("!")

            enum Tree = Leaf | Node { left: &Tree, name: Text, right: &Tree }

            impl Tree =
                def names(self, so_far: Text) -> Text =
                    match self with
                    | Tree.Leaf -> so_far
                    | Tree.Node { left, name, right } ->
                        right.names(left.names(fmt("{}{}", so_far, name)))
                def depth(self) -> Int32 =
                    match self with
                    | Tree.Leaf -> 0
                    | Tree.Node { left } -> 1 + left.depth()
            """)
        pair = "Pair { left = K.make(1), right = K.make(2) }"
        tree = (
            "let leaf = &Tree.Leaf in let tree = Tree.Node { left = leaf,"
            " name = K.make(1), right = &Tree.Node { left = leaf, name ="
            " K.make(2), right = leaf } } in "
        )
        cases = {
            # A value used twice is counted once more; its last use hands it on.
            "K.twice(K.make(1))": "text1+text1",
            "let a = K.make(1) in let a = a.concat(a) in a": "text1text1",
            # What a branch does not use, it releases; so does an `and` whose
            # right side does not run; and a parameter nothing uses goes first.
            "K.pick(true, K.make(1), K.make(2))": "text1",
            "K.pick(false, K.make(1), K.make(2))": "text2",
            "K.either(true, K.make(1))": "5",
            "K.either(false, K.make(1))": "0",
            "K.skip(true, K.make(1))": "true",
            "K.skip(false, K.make(1))": "false",
            "K.unused(K.make(1), K.make(2))": "text2",
            # What is read out of a variable outlives a later operand that
            # hands the variable away.
            "K.later(K.make(1))": "text1text1+text1",
            "K.last(K.all(1))": "text2",
            "let a = K.make(1) in let b = K.make(2) in"
            " K.both(if a == b then a else b, a)": "text2+text1",
            # A loop hands its parameter on at every step.
            "K.loop(100000, K.make(7))": "5",
            # A closure owns what it captures, and its code owns its arguments.
            "let a = K.make(1) in let f = |b: Text| K.both(a, b) in f(K.make(2))": "text1+text2",
            'let f = |b: Text| b.concat("!") in K.both(f("a"), f("b"))': "a!+b!",
            'K.apply(|t| t.concat("?"), K.make(4))': "text4?",
            # The parts of a value: read, bound by a pattern, or left unused.
            f"let p = {pair} in p == p": "true",
            f"let p = {pair} in K.both(p.left, p.right)": "text1+text2",
            f"let Pair {{ left, right }} = {pair} in K.both(right, left)": "text2+text1",
            f"let Pair {{ left, right = _ }} = {pair} in left": "text1",
            f"let _ = {pair} in 0": "0",
            # A field of `self` read by its name is a use of `self`.
            f"{pair}.first()": "text1",
            f"let f = {pair}.later() in let g = {pair}.other() in K.both(f(), g())": "text1+text2!",
            # Each value of a format is worked out before any is spelled.
            f'let p = {pair} in fmt("{{}} {{}}", p, p)': "text1text2 text1text2",
            tree + 'tree.names("")': "text1text2",
            tree + "tree.depth() + tree.depth()": "2",
        }
        body = "\n".join(f"show({case});" for case in cases) + "\n()"
        expected = "".join(f"{answer}\n" for answer in cases.values())
        program = main_program(body, declarations)
        for arch in ARCHES:
            with self.subTest(arch=arch):
                self.assertEqual(run(program, arch), expected)
        # Handing a value on counts nothing: a loop that passes its text along
        # neither counts an owner of it nor gives one up.
        loop = wasm.emit(
            compile_text(main_program("show(K.loop(3, K.make(7)))", declarations))
        )
        start = loop.index('(func $"main.K.loop"')
        code = loop[start : loop.index("(func ", start + 1)]
        self.assertIn("return_call", code)
        self.assertNotIn("@retain", code)
        self.assertNotIn("@release", code)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_a_span_is_set_where_it_is_unless_it_is_shared(self) -> None:
        # `set` writes into a span's array when the call owns the span and
        # nothing else refers to the array, and the answer is the span where
        # it was: a loop that sets one value each time copies nothing. A span
        # that is used again afterwards is as it was. Each case ends with no
        # block left allocated.
        declarations = textwrap.dedent("""\
            struct V

            impl V =
                def texts(n: USize) -> Span<Text> = Span<Text>.make(n, |i| fmt("s{}", i))
                def all(xs: Span<Text>, i: USize, acc: Text) -> Text =
                    if i == xs.len() then acc else V.all(xs, i + 1, acc.concat(xs[i]))
                def bump(n: Int32, v: Span<Int32>) -> Span<Int32> =
                    if n == 0 then v else V.bump(n - 1, v.set(0, v[0] + 1))
                def ints(n: USize) -> Span<Int32> = Span<Int32>.make(n, |i| Int32(i) + 5)
                def sum(v: Span<Int32>) -> Int32 = v[0] * 10 + v[1]
                def marked(n: USize, v: Span<Text>) -> Span<Text> =
                    if n == 0 then v else V.marked(n - 1, v.set(n - 1, v[n - 1].concat("!")))
                def count(n: Int32, seed: UInt32, c: Span<Int32>) -> Span<Int32> =
                    if n == 0 then c
                    else
                        let next = seed * 1664525 + 1013904223 in
                        let at = USize((next >> 8) % 4) in
                        V.count(n - 1, next, c.set(at, c[at] + 1))
            """)
        cases = {
            "V.bump(100000, Span<Int32>.make(1, |i| 0))[0]": "100000",
            "(let v = Span<Int32>.make(3, |i| Int32(i)) in let w = v.set(0, 9) in v[0] + w[0] + w[2])": "11",
            'V.all(V.texts(3).set(1, "new"), 0, "")': "s0news2",
            # The new value is worked out before the old one is let go of.
            'V.all(V.marked(2, V.texts(2)), 0, "")': "s0!s1!",
            '(let v = V.texts(2) in let w = v.set(0, "new") in fmt("{}{}{}", V.all(v, 0, ""), w[0], w[1]))': "s0s1news1",
            # A part of a span is set in the array the whole span refers to.
            'V.all(V.texts(4).subspan(1, 2).set(0, "new"), 0, "")': "news2",
            '(let v = V.texts(3) in V.all(v.subspan(1, 2).set(0, "new"), 0, "").concat(V.all(v, 0, "")))': "news2s0s1s2",
            # A span used again holds a span of its own, which a later `set`
            # of the other does not rewrite: here, in a callee, in a closure.
            '(let s = V.texts(2) in let keep = s in let t = s.set(0, "x") in V.all(keep, 0, "").concat(V.all(t, 0, "")))': "s0s1xs1",
            '(let s = V.texts(2) in let t = V.marked(2, s) in V.all(s, 0, "").concat(V.all(t, 0, "")))': "s0s1s0!s1!",
            '(let s = V.texts(2) in let t = s.set(0, "x") in let u = s.set(1, "y") in V.all(t, 0, "").concat(V.all(u, 0, "")))': "xs1s0y",
            '(let s = V.texts(2) in let f = || V.all(s.set(0, "c"), 0, "") in f().concat(f()))': "cs1cs1",
            '(let empty = Span<Int32>.make(4, |i| 0) in let first = V.count(1000, 1, empty) in let snapshot = first in let second = V.count(1000, 7, first) in fmt("{} {} {}", empty[0], snapshot[0], second[0]))': "0 251 501",
            # A span mentioned before a later operand hands it away is a
            # copy with a span of its own, however the mention is written.
            "(let v = V.ints(2) in let k = |s: Span<Int32>| V.sum(s.set(0, 100)) in k(v) + V.sum(v))": "1062",
            "(let v = V.ints(2) in V.sum((v).set(0, 100)) + V.sum(v))": "1062",
            "(let v = V.ints(2) in V.sum((let w = v in w.set(0, 100))) + V.sum(v))": "1062",
            "(let v = V.ints(2) in V.sum((if true then v else v).set(0, 100)) + V.sum(v))": "1062",
            "(let v = V.ints(2) in V.sum((match v with | w -> w.set(0, 100))) + V.sum(v))": "1062",
            # A closure that passes what it captures on as its last call.
            '(let v = V.texts(3) in (|i: USize| V.all(v, i, ""))(1))': "s1s2",
            '(let v = V.texts(3) in let f = |i: USize| V.all(v, i, "") in f(0).concat(f(2)))': "s0s1s2s2",
        }
        for case, answer in cases.items():
            program = main_program(f"show({case})", declarations)
            for arch in ARCHES:
                with self.subTest(case=case, arch=arch):
                    self.assertEqual(run(program, arch), f"{answer}\n")

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_a_part_of_a_value_at_its_last_use_is_not_lent(self) -> None:
        # A call is lent a variable that is used again later. A first field,
        # or the bytes of a text, stands at its owner's own address, and the
        # owner is released before the call: such a part is handed over as a
        # copy. So is a field read by its name in a method, which is a part
        # of `self` and leaves the rest for the operands after it.
        declarations = textwrap.dedent("""\
            struct Person { name: Text, title: Text }

            struct Acct { id: Int32, name: Text }

            struct M

            impl M =
                def greet(name: Text) -> Text = fmt("hello {} and {}!", fmt("{}", 12345678), name)
                def last_arg(p: Person) -> Text = M.greet(p.name)
                def two(a: Text, b: Text) -> Text = fmt("{}/{}", a, b)
                def swapped(p: Person) -> Text = M.two(p.title, p.name)
                def person(n: Int32) -> Person =
                    Person { name = fmt("name-number-{}", n), title = fmt("title-number-{}", n) }
                def count(bytes: Span<UInt8>) -> Text = fmt("{}:{}", fmt("{}", 12345678), bytes[0])
                def both(bytes: Span<UInt8>, t: Text) -> Text =
                    let n = M.count(t.utf8()) in fmt("{}{}", n, bytes[0])
                def mk(n: Int32) -> Acct = Acct { id = n, name = fmt("account-number-{}", n) }
                def numbered(n: Int32, t: Text) -> Text = fmt("{}:{}", n, t)

            impl Person =
                def describe(self) -> Text = M.two(name, title)
                def describe2(self) -> Text = M.two(title, name)

            impl Acct =
                def renamed(self, suffix: Text) -> Acct = Acct { id = id, name = fmt("{}{}", name, suffix) }
                def shown(self) -> Text = M.numbered(id, name)
                def plus(self) -> Text = fmt("{}", id + Int32(name.utf8().len()))
            """)
        cases = {
            "show(M.last_arg(M.person(1)))": "hello 12345678 and name-number-1!",
            "show(M.swapped(M.person(2)))": "title-number-2/name-number-2",
            "let p = M.person(4) in show(M.last_arg(p).concat(M.swapped(p)))": "hello 12345678 and name-number-4!title-number-4/name-number-4",
            "show(M.person(1).describe())": "name-number-1/title-number-1",
            "show(M.person(2).describe2())": "title-number-2/name-number-2",
            'let t = fmt("abcdefghij{}", 1) in show(M.count(t.utf8()))': "12345678:97",
            'let t = fmt("abcdefghij{}", 1) in show(M.both(t.utf8(), t))': "12345678:9797",
            'show(fmt("abcdefghij{}", 1) == fmt("abcdefghiJ{}", 1))': "false",
            'show(M.mk(2).renamed(fmt("-{}", 7)).name)': "account-number-2-7",
            "show(M.mk(2).shown())": "2:account-number-2",
            "show(M.mk(2).plus())": "18",
            'let a = M.mk(2) in show(a.renamed("x").name.concat(a.shown()))': "account-number-2x2:account-number-2",
        }
        for body, answer in cases.items():
            program = main_program(body, declarations)
            for arch in ARCHES:
                with self.subTest(body=body, arch=arch):
                    self.assertEqual(run(program, arch), f"{answer}\n")

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_a_kept_block_no_box_takes_is_freed_before_a_last_call(self) -> None:
        # A block kept at a match that no box in the arm takes, for being of
        # another size, is freed on entry to the arm: the arm's last call is
        # then still the function's last, and a million cells are walked in
        # constant stack. A call that fills the last field of a box of
        # another size is the function's last call too.
        declarations = textwrap.dedent("""\
            enum List<T: Any> = Nil | Cons { head: T, tail: &List<T> }

            enum Tree = Leaf | Node { left: &Tree, key: Int32, right: &Tree }

            struct G

            impl G =
                def build(n: Int32, acc: &List<Int32>) -> &List<Int32> =
                    if n == 0 then acc else G.build(n - 1, &List.Cons { head = n, tail = acc })
                def len<T: Any>(xs: &List<T>, acc: Int32) -> Int32 =
                    match xs with
                    | List.Nil -> acc
                    | List.Cons { head = _, tail } -> G.len(tail, acc + 1)
                def widen(xs: &List<Int32>, acc: &List<Int64>) -> &List<Int64> =
                    match xs with
                    | List.Nil -> acc
                    | List.Cons { head, tail } ->
                        G.widen(tail, &List.Cons { head = Int64(head), tail = acc })
                def into_tree(xs: &List<Int32>, t: &Tree) -> &Tree =
                    match xs with
                    | List.Nil -> t
                    | List.Cons { head, tail } ->
                        G.into_tree(tail, &Tree.Node { left = t, key = head, right = &Tree.Leaf })
                def depth(t: &Tree, acc: Int32) -> Int32 =
                    match t with
                    | Tree.Leaf -> acc
                    | Tree.Node { left, key = _, right = _ } -> G.depth(left, acc + 1)
                def map64(xs: &List<Int32>) -> &List<Int64> =
                    match xs with
                    | List.Nil -> &List.Nil
                    | List.Cons { head, tail } ->
                        &List.Cons { head = Int64(head), tail = G.map64(tail) }
            """)
        cases = {
            "G.len(G.widen(G.build(1000000, &List.Nil), &List.Nil), 0)": "1000000",
            "G.depth(G.into_tree(G.build(1000000, &List.Nil), &Tree.Leaf), 0)": "1000000",
            "(let xs = G.build(1000000, &List.Nil) in G.len(G.widen(xs, &List.Nil), 0) + G.len(xs, 0))": "2000000",
            "G.len(G.map64(G.build(1000000, &List.Nil)), 0)": "1000000",
        }
        for case, answer in cases.items():
            program = main_program(f"show({case})", declarations)
            with self.subTest(case=case):
                self.assertEqual(run(program), f"{answer}\n")

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_a_box_with_one_owner_is_reused(self) -> None:
        # Each case ends with no block left allocated, whether the boxes it
        # takes apart have one owner, and are reused, or several, and are not.
        declarations = textwrap.dedent("""\
            enum List = Nil | Cons { head: Int32, tail: &List }

            enum Tree = Leaf | Node { left: &Tree, name: Text, right: &Tree }

            struct L

            impl L =
                def build(n: Int32, acc: &List) -> &List =
                    if n == 0 then acc else L.build(n - 1, &List.Cons { head = n, tail = acc })
                def map(xs: &List) -> &List =
                    match xs with
                    | List.Nil -> &List.Nil
                    | List.Cons { head, tail } -> &List.Cons { head = head * 10, tail = L.map(tail) }
                def sum(xs: &List, acc: Int32) -> Int32 =
                    match xs with
                    | List.Nil -> acc
                    | List.Cons { head, tail } -> L.sum(tail, acc + head)
                def shared(xs: &List) -> Int32 = L.sum(L.map(xs), 0) + L.sum(xs, 0)
                def tails(xs: &List) -> &List =
                    match xs with
                    | List.Nil -> &List.Nil
                    | List.Cons { tail } -> tail
                def firsts(xs: &List) -> &List =
                    match xs with
                    | List.Cons { head, tail = _ } -> &List.Cons { head = head, tail = &List.Nil }
                    | _ -> &List.Nil
                def rename(tree: &Tree, to: Text) -> &Tree =
                    match tree with
                    | Tree.Leaf -> &Tree.Leaf
                    | Tree.Node { left, name = _, right } ->
                        &Tree.Node { left = L.rename(left, to), name = to, right = L.rename(right, to) }
                def names(tree: &Tree, so_far: Text) -> Text =
                    match tree with
                    | Tree.Leaf -> so_far
                    | Tree.Node { left, name, right } -> L.names(right, L.names(left, so_far).concat(name))
                def sets(n: Int32, xs: Span<Text>) -> Span<Text> =
                    if n == 0 then xs else L.sets(n - 1, xs.set(USize(n - 1), fmt("t{}", n)))
                def join(xs: Span<Text>, i: USize, acc: Text) -> Text =
                    if i == xs.len() then acc else L.join(xs, i + 1, acc.concat(xs[i]))
            """)

        def node(name: str) -> str:
            return f'&Tree.Node {{ left = &Tree.Leaf, name = fmt("{name}{{}}", 1), right = &Tree.Leaf }}'

        cases = {
            "L.sum(L.map(L.build(5, &List.Nil)), 0)": "150",
            "L.shared(L.build(5, &List.Nil))": "165",
            "let xs = L.build(4, &List.Nil) in L.sum(L.map(xs), 0) + L.sum(L.map(xs), 0)": "200",
            "L.sum(L.tails(L.build(5, &List.Nil)), 0)": "14",
            "L.sum(L.firsts(L.build(5, &List.Nil)), 0)": "1",
            f'L.names(L.rename(&Tree.Node {{ left = {node("a")}, name = fmt("b{{}}", 2), right = {node("c")} }}, fmt("x{{}}", 0)), "")': "x0x0x0",
            f'let t = {node("a")} in L.names(L.rename(t, "z"), "").concat(L.names(t, ""))': "za1",
            'let xs = Span<Text>.make(3, |i| fmt("s{}", i)) in L.join(L.sets(3, xs), 0, "")': "t1t2t3",
            'let xs = Span<Text>.make(3, |i| fmt("s{}", i)) in L.join(L.sets(2, xs), 0, "").concat(L.join(xs, 0, ""))': "t1t2s2s0s1s2",
            'let xs = Span<Text>.make(4, |i| fmt("s{}", i)) in L.join(xs.subspan(1, 2).set(0, "new"), 0, "").concat(L.join(xs, 0, ""))': "news2s0s1s2s3",
        }
        body = "\n".join(f"show({case});" for case in cases) + "\n()"
        expected = "".join(f"{answer}\n" for answer in cases.values())
        program = main_program(body, declarations)
        for arch in ARCHES:
            with self.subTest(arch=arch):
                self.assertEqual(run(program, arch), expected)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_a_box_is_rebuilt_where_it_was_taken_apart(self) -> None:
        # A box with one owner is rebuilt in its own block, and a call whose
        # answer fills its last field writes it there itself, as a tail call:
        # `ones` walks a million cells in constant stack. Each case ends with
        # no block left allocated.
        declarations = textwrap.dedent("""\
            enum List = Nil | Cons { head: Int32, tail: &List }

            struct Node { left: Option<&Node>, key: Int32, right: Option<&Node> }

            struct W

            impl W =
                def build(n: Int32, acc: &List) -> &List =
                    if n == 0 then acc else W.build(n - 1, &List.Cons { head = n, tail = acc })
                def eat(xs: &List, acc: Int32) -> Int32 =
                    match xs with
                    | List.Nil -> acc
                    | List.Cons { head, tail } -> W.eat(tail, acc + head)
                def ones(xs: &List) -> &List =
                    match xs with
                    | List.Nil -> &List.Nil
                    | List.Cons { head = _, tail } -> &List.Cons { head = 1, tail = W.ones(tail) }
                def keep_if(xs: &List, keep: Bool) -> &List =
                    match xs with
                    | List.Nil -> &List.Nil
                    | List.Cons { head, tail } ->
                        if keep then &List.Cons { head = head + 10, tail = tail } else tail
                def check(xs: &List, look: Bool) -> Bool =
                    match xs with
                    | List.Nil -> false
                    | List.Cons { head, tail } ->
                        look and W.eat(&List.Cons { head = head, tail = tail }, 0) > 5
                def twin(xs: &List) -> &List =
                    match xs with
                    | List.Nil -> &List.Nil
                    | List.Cons { head, tail } ->
                        &List.Cons { head = head, tail = &List.Cons { head = head, tail = tail } }
                def total(xs: &List) -> &List =
                    match xs with
                    | List.Nil -> &List.Nil
                    | List.Cons { head, tail } -> &List.Cons { head = W.eat(tail, head), tail = &List.Nil }
                def insert(tree: Option<&Node>, key: Int32) -> Option<&Node> =
                    match tree with
                    | Option.None ->
                        Option.Some { value = &Node { left = Option.None, key = key, right = Option.None } }
                    | Option.Some { value } -> W.inserted(value, key)
                def inserted(node: &Node, key: Int32) -> Option<&Node> =
                    match node with
                    | Node { left, key = at, right } ->
                        if key < at then
                            Option.Some { value = &Node { left = W.insert(left, key), key = at, right = right } }
                        else
                            Option.Some { value = &Node { left = left, key = at, right = W.insert(right, key) } }
                def fill(n: Int32, tree: Option<&Node>) -> Option<&Node> =
                    if n == 0 then tree else W.fill(n - 1, W.insert(tree, (n * 37) % 101))
                def keys(tree: Option<&Node>, so_far: Int32) -> Int32 =
                    match tree with
                    | Option.None -> so_far
                    | Option.Some { value } -> W.keys_of(value, so_far)
                def keys_of(node: &Node, so_far: Int32) -> Int32 =
                    match node with
                    | Node { left, key, right } -> W.keys(right, W.keys(left, so_far) * 3 % 1000003 + key)
            """)
        cases = {
            "W.eat(W.ones(W.build(1000000, &List.Nil)), 0)": "1000000",
            "W.eat(W.keep_if(W.build(3, &List.Nil), true), 0)": "16",
            "W.eat(W.keep_if(W.build(3, &List.Nil), false), 0)": "5",
            "if W.check(W.build(3, &List.Nil), true) then 1 else 0": "1",
            "if W.check(W.build(3, &List.Nil), false) then 1 else 0": "0",
            "W.eat(W.twin(W.build(2, &List.Nil)), 0)": "4",
            "W.eat(W.total(W.build(4, &List.Nil)), 0)": "10",
            "W.keys(W.fill(100, Option.None), 0)": "642264",
        }
        body = "\n".join(f"show({case});" for case in cases) + "\n()"
        expected = "".join(f"{answer}\n" for answer in cases.values())
        program = main_program(body, declarations)
        for arch in ARCHES:
            with self.subTest(arch=arch):
                self.assertEqual(run(program, arch), expected)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_memory_values_are_passed_where_they_are(self) -> None:
        declarations = textwrap.dedent("""\
            struct Pt { x: Int32, y: Int32 }

            struct Named { name: Text, at: Pt }

            struct C

            impl C =
                def inner(p: Pt) -> Int32 = p.x * 10 + p.y
                def outer(p: Pt) -> Int32 = C.inner(p) + 1
                def deep(n: Int32, p: Pt) -> Int32 = if n == 0 then C.inner(p) else C.deep(n - 1, p) + 0
                def loop(n: Int32, p: Pt) -> Int32 = if n == 0 then C.inner(p) else C.loop(n - 1, p)
                def swap(n: Int32, a: Pt, b: Pt) -> Int32 =
                    if n == 0 then a.x * 10 + b.x else C.swap(n - 1, b, a)
                def grow(n: Int32, p: Pt) -> Int32 =
                    if n == 0 then p.x else C.grow(n - 1, Pt { x = p.x + 1, y = n })
                def mixed(n: Int32, kept: Named, other: Named) -> USize =
                    if n == 0 then kept.name.utf8().len() + other.name.utf8().len()
                    else C.mixed(n - 1, kept, Named { name = fmt("{}!", other.name), at = other.at })
                def first(a: Pt, b: Text) -> USize = C.second(b, a)
                def second(b: Text, a: Pt) -> USize = b.utf8().len() + USize(a.x)
                def later(f: Fn(Pt, Pt) -> Int32, a: Pt, b: Pt) -> Int32 = f(b, a)
            """)
        setup = "let p = Pt { x = 1, y = 2 } in let q = Pt { x = 3, y = 4 } in\n"
        cases = {
            # A call reads a value where its caller has it; so does a deep one.
            "C.outer(p)": "13",
            "C.deep(1000, p)": "12",
            # A loop hands its parameter on, in the frame it reuses.
            "C.loop(100000, p)": "12",
            # A tail call moves what would not outlive its caller's frame:
            # parameters that change places, and values made on the way.
            "C.swap(0, p, q)": "13",
            "C.swap(1, p, q)": "31",
            "C.swap(2, p, q)": "13",
            "C.swap(100001, p, q)": "31",
            "C.grow(100000, p)": "100001",
            'C.mixed(3, Named { name = "kept", at = p }, Named { name = "o", at = q })': "8",
            'C.first(p, fmt("{}", 12345))': "6",
            "C.later(|a, b| a.x * 10 + b.x, p, q)": "31",
            "p.x + q.y": "5",
        }
        body = setup + "\n".join(f"show({case});" for case in cases) + "\n()"
        expected = "".join(f"{answer}\n" for answer in cases.values())
        program = main_program(body, declarations)
        for arch in ARCHES:
            with self.subTest(arch=arch):
                self.assertEqual(run(program, arch), expected)
        wat = wasm.emit(compile_text(program))

        def code(name: str) -> str:
            start = wat.index(f'(func $"main.C.{name}"')
            end = wat.find("(func ", start + 1)
            return wat[start : end if end > 0 else len(wat)]

        # Nothing is copied to pass a value on, in a call or in a loop; a
        # tail call that changes a value's place copies it.
        self.assertNotIn("memory.copy", code("outer"))
        self.assertNotIn("memory.copy", code("deep"))
        self.assertNotIn("memory.copy", code("loop"))
        self.assertIn("return_call", code("loop"))
        self.assertIn("memory.copy", code("swap"))

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_spans_are_made(self) -> None:
        declarations = textwrap.dedent("""\
            struct Pt { x: Int32, y: Int32 }
            derive(PartialEq)

            struct S

            impl S =
                def squares(n: USize) -> Span<Int32> = Span<Int32>.make(n, |i| Int32(i * i))
                def joined(a: Span<Int32>, b: Span<Int32>) -> Span<Int32> =
                    Span<Int32>.make(
                        a.len() + b.len(),
                        |i| if i < a.len() then a[i] else b[i - a.len()],
                    )
                def sum(xs: Span<Int32>, at: USize, total: Int32) -> Int32 =
                    if at == xs.len() then total else S.sum(xs, at + 1, total + xs[at])
                def texts(n: USize) -> Span<Text> = Span<Text>.make(n, |i| fmt("t{}", i))
            """)
        cases = {
            # A span of a length worked out as the program runs, each value
            # what the closure answers for its index.
            "S.squares(5)[4]": "16",
            "S.squares(5).len()": "5",
            "S.squares(0).len()": "0",
            "S.sum(S.squares(100000), 0, 0)": "216474736",
            "S.sum(S.joined(S.squares(3), S.squares(4)), 0, 0)": "19",
            "S.joined(S.squares(3), S.squares(4)) == [0, 1, 4, 0, 1, 4, 9].span()": "true",
            # Values that hold blocks, values in memory, and values of nothing.
            "S.texts(3)[2]": "t2",
            'S.texts(2) == ["t0", "t1"].span()': "true",
            "Span<Pt>.make(3, |i| Pt { x = Int32(i), y = 2 })[1] == Pt { x = 1, y = 2 }": "true",
            "Span<Unit>.make(3, |i| ()).len()": "3",
            "Span<Span<Int32>>.make(3, |i| S.squares(i + 1))[2][2]": "4",
            # The closure may be any, and hold what it likes.
            "let k = 10 in Span<Int32>.make(4, |i: USize| Int32(i) + k)[3]": "13",
            "let f = |i: USize| Int32(i) * 2 in Span<Int32>.make(3, f)[2] + f(1)": "6",
        }
        body = "\n".join(f"show({case});" for case in cases) + "\n()"
        expected = "".join(f"{answer}\n" for answer in cases.values())
        program = main_program(body, declarations)
        for arch in ARCHES:
            with self.subTest(arch=arch):
                self.assertEqual(run(program, arch), expected)
        # An index past the end traps, as on any span, and so does a count
        # of more bytes than a memory can hold.
        for body in (
            "show(S.squares(3)[3])",
            "show(Span<Int64>.make(4294967295, |i| 0).len())",
        ):
            with (
                self.subTest(body=body),
                self.assertRaises(subprocess.CalledProcessError),
            ):
                run(main_program(body, declarations))
        failures = {
            "show(S.squares(3).make(1, |i| 0).len())": "argument-count",
            "show(Span<Int32>.make(3).len())": "argument-count",
            "show(Span<Int32>.make(3, 0).len())": "type-mismatch",
            "show(Span<Int32>.make(3, |i| true).len())": "type-mismatch",
            'show(Span<Int32>.make("3", |i| 0).len())': "type-mismatch",
        }
        for body, id_ in failures.items():
            with self.subTest(body=body), self.assertRaises(UserError) as raised:
                compile_text(main_program(body, declarations))
            self.assertEqual(raised.exception.id, id_)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_const_parameters(self) -> None:
        declarations = textwrap.dedent("""\
            const n: USize = 1000

            trait Label =
                def label(self) -> Text

            impl Int32: Label =
                def label(self) -> Text = fmt("<{}>", self)

            ## Every array of things with labels, whatever its length.
            for<T: Label, n: USize>
            impl Arr<T, n>: Label =
                def label(self) -> Text = Lists.labels(self, 0, fmt("{}:", n))

            struct Lists

            impl Lists =
                def labels<T: Label, n: USize>(values: Arr<T, n>, at: USize, so_far: Text) -> Text =
                    if at == n then so_far
                    else Lists.labels(values, at + 1, fmt("{} {}", so_far, values[at].label()))

                def sum<n: USize>(values: Arr<Int32, n>) -> Int32 = Lists.sum_from(values, 0)

                def sum_from<n: USize>(values: Arr<Int32, n>, at: USize) -> Int32 =
                    if at == n then 0 else values[at] + Lists.sum_from(values, at + 1)

                def twice<m: USize>(values: Arr<Int32, m>) -> Int32 = Lists.sum(values) * 2
                def first<T: Any, n: USize>(values: Arr<T, n>) -> T = values[0]
                def double<n: USize>() -> USize = n * 2
                def later<n: USize>(by: USize) -> USize = (|i: USize| i + n)(by)
                def hidden<n: USize>(n: Int32) -> Int32 = let n = n + 1 in n
                def outer() -> USize = n

            struct Matrix<T: Any, rows: USize, cols: USize> { cells: Arr<Arr<T, cols>, rows> }
            derive(PartialEq)

            for<T: Any, rows: USize, cols: USize>
            impl Matrix<T, rows, cols> =
                def size(self) -> USize = rows * cols
                def row(self, at: USize) -> Arr<T, cols> = cells[at]
            """)
        setup = textwrap.dedent("""\
            let m = Matrix { cells = [[1, 2, 3], [4, 5, 6]] } in
            let none: Arr<Int32, 0> = [] in
            """)
        cases = {
            # An impl and a method for every length, the length read off the
            # argument; an array of arrays goes through the same impl twice.
            "[1, 2, 3].label()": "3: <1> <2> <3>",
            "[[1], [2]].label()": "2: 1: <1> 1: <2>",
            "Lists.sum([4, 5])": "9",
            "Lists.sum([1, 2, 3, 4])": "10",
            "Lists.sum(none)": "0",
            "Lists.twice([1, 2, 3])": "12",
            'Lists.first(["a", "b"])': "a",
            # A length written out, and a const parameter as a value: in a
            # body, in a closure, and under a parameter or a `let` of its name.
            "Lists.double<21>()": "42",
            "Lists.double<0>()": "0",
            "Lists.later<40>(2)": "42",
            "Lists.hidden<9>(1)": "2",
            # A const of the module is a value there; a const parameter of
            # the same name comes first where it is declared.
            "Lists.outer()": "1000",
            # A struct with const parameters, and what derives from it.
            "m.size()": "6",
            "m.row(1)[2]": "6",
            "m == m": "true",
            "m == Matrix { cells = [[1, 2, 3], [4, 5, 7]] }": "false",
            # An array is Eq and Pod by impls the prelude writes for every length.
            "[1, 2].cast::<UInt64>()": "8589934593",
        }
        body = setup + "\n".join(f"show({case});" for case in cases) + "\n()"
        expected = "".join(f"{answer}\n" for answer in cases.values())
        program = main_program(body, declarations)
        for arch in ARCHES:
            with self.subTest(arch=arch):
                self.assertEqual(run(program, arch), expected)
        # A method is lowered once for each length it is used at.
        wat = wasm.emit(compile_text(program))
        for name in ("main.Lists.sum<2>", "main.Lists.sum<4>", "main.Lists.double<21>"):
            with self.subTest(name=name):
                self.assertIn(f'(func $"{name}"', wat)
        failures = {
            # A const parameter takes a length and a type parameter a type.
            "show(Lists.first<3, Int32>([1]))": "type-mismatch",
            "show(Lists.double<Int32>())": "type-mismatch",
            "let p: Option<3> = Option.None in ()": "type-mismatch",
            "show(Lists.double<k>())": "missing-symbol",
            "let a: Arr<Int32, k> = [1] in ()": "missing-symbol",
            # A length is read off the arguments or written, and is one length.
            "show(Lists.double())": "cannot-infer",
            "show(Lists.first<Int32, 3>([1, 2]))": "type-mismatch",
            "show(Lists.sum([1.5]))": "type-mismatch",
            "show([true].label())": "missing-method",
        }
        for body, id_ in failures.items():
            with self.subTest(body=body), self.assertRaises(UserError) as raised:
                compile_text(main_program(body, declarations))
            self.assertEqual(raised.exception.id, id_)
        declared = {
            # In its own body a const parameter is no number in particular.
            "struct S impl S = def f<n: USize>() -> Arr<Int32, n> = [1, 2]": "type-mismatch",
            "struct S impl S = def f<n: USize, m: USize>(a: Arr<Int32, n>) -> Arr<Int32, m> = a": "type-mismatch",
            # It is a USize, it is used, and it has a name of its own.
            "struct S<n: Int32> { a: Arr<Int32, n> }": "type-mismatch",
            "struct S for<n: USize> impl S = def f() = ()": "unconstrained-type-parameter",
            "struct S impl S = def f<n: USize, n: USize>() = ()": "duplicate-name",
            # An impl for every length takes in the impl for one.
            "trait Tr = def f(self) -> USize\nfor<n: USize>\nimpl Arr<Int32, n>: Tr =\n"
            "    def f(self) -> USize = n\nimpl Arr<Int32, 3>: Tr =\n"
            "    def f(self) -> USize = 0": "overlapping-impls",
        }
        for text, id_ in declared.items():
            with self.subTest(text=text), self.assertRaises(UserError) as raised:
                compile_text(f"struct Main impl Main = def main() = () {text}")
            self.assertEqual(raised.exception.id, id_)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_pod_and_casts(self) -> None:
        declarations = textwrap.dedent("""\
            struct Rgba { r: UInt8, g: UInt8, b: UInt8, a: UInt8 }
            derive(Pod, PartialEq)

            struct Pair { low: UInt32, high: UInt32 }
            derive(Pod)

            struct Bits

            impl Bits =
                def of<T: Pod>(value: T) -> UInt64 = value.cast::<UInt64>()
                def halves<T: Pod>(value: T) -> Arr<UInt32, 2> = value.cast::<Arr<UInt32, 2>>()
            """)
        setup = textwrap.dedent("""\
            let one: Float64 = 1.0 in
            let tenth: Float32 = 0.1 in
            let packed: UInt32 = 4278255360 in
            let raw: UInt64 = 4607182418800017408 in
            let byte: UInt8 = 200 in
            let colour = packed.cast::<Rgba>() in
            let quad: Arr<UInt8, 4> = [0, 255, 0, 255] in
            """)
        cases = {
            # A float and the integer of its bits, each way.
            "one.cast::<UInt64>()": "4607182418800017408",
            "tenth.cast::<UInt32>()": "1036831949",
            "raw.cast::<Float64>()": "1",
            "(-one).cast::<Int64>()": "-4616189618054758400",
            # Two integers of one size, where a narrow one fills its i32 anew.
            "byte.cast::<Int8>()": "-56",
            "Pod.cast<Int8>(byte)": "-56",
            "byte.cast::<Int8>().cast::<UInt8>()": "200",
            "(-1).cast::<UInt32>()": "4294967295",
            # A number and a value in memory, each way, and two values in
            # memory, which share their bytes. The least byte comes first.
            "colour.g": "255",
            "colour.b": "0",
            "colour.cast::<UInt32>()": "4278255360",
            "colour.cast::<Arr<UInt8, 4>>()[3]": "255",
            "[1, 2].cast::<Int64>()": "8589934593",
            "raw.cast::<Pair>().high": "1072693248",
            "{ x = tenth, y = tenth }.cast::<Arr<UInt32, 2>>()[1]": "1036831949",
            "[byte, byte].cast::<UInt16>()": "51400",
            "[[1, 2], [3, 4]].cast::<Arr<Int32, 4>>()[2]": "3",
            "colour == quad.cast::<Rgba>()": "true",
            # Nothing is as large as nothing.
            "let none: Arr<Int32, 0> = [] in none.cast::<Arr<UInt8, 0>>().len()": "0",
            # A type parameter that is Pod casts as what it stands for.
            "Bits.of(one)": "4607182418800017408",
            "Bits.halves(raw)[1]": "1072693248",
        }
        body = setup + "\n".join(f"show({case});" for case in cases) + "\n()"
        expected = "".join(f"{answer}\n" for answer in cases.values())
        program = main_program(body, declarations)
        for arch in ARCHES:
            with self.subTest(arch=arch):
                self.assertEqual(run(program, arch), expected)
        failures = {
            # Every byte is kept, so the sizes are equal; they are known
            # where a generic method is lowered.
            "show(one.cast::<UInt32>())": "size-mismatch",
            "show(byte.cast::<Arr<UInt8, 2>>())": "size-mismatch",
            "show(Bits.of(tenth))": "size-mismatch",
            # Only Pod types cast, and only to Pod types.
            "show(one.cast::<Bool>())": "unsatisfied-bound",
            "show(true.cast::<UInt8>())": "missing-method",
            'show("text".cast::<Arr<UInt32, 3>>())': "missing-method",
            "show(one.cast())": "type-argument-count",
            "show(one.cast::<UInt64, UInt64>())": "type-argument-count",
            "show(one.cast::<UInt64>(1))": "argument-count",
        }
        for body, id_ in failures.items():
            with self.subTest(body=body), self.assertRaises(UserError) as raised:
                compile_text(main_program(setup + body, declarations))
            self.assertEqual(raised.exception.id, id_)
        # A struct is Pod when it says so, every field is, and no byte of it
        # is padding. A record is Pod by the same rule, without saying so.
        claims = {
            "struct S { a: UInt32, flag: Bool } derive(Pod)": "not-pod",
            "struct S { a: UInt8, b: UInt32 } derive(Pod)": "not-pod",
            "struct S { a: UInt32, b: UInt8 } derive(Pod)": "not-pod",
            "struct S { name: Text } derive(Pod)": "not-pod",
            "struct S<T: Pod> { a: T } derive(Pod)": "not-pod",
            "enum E = A | B derive(Pod)": "not-pod",
            "struct S { a: UInt8, b: UInt32 } impl S: Pod": "not-pod",
            "struct U impl U = def f(r: { a: UInt8, b: UInt32 }) -> UInt64 = r.cast::<UInt64>()": "missing-method",
            "struct U impl U = def f(r: { a: UInt32, b: Bool }) -> UInt64 = r.cast::<UInt64>()": "missing-method",
        }
        for text, id_ in claims.items():
            with self.subTest(text=text), self.assertRaises(UserError) as raised:
                compile_text(f"struct Main impl Main = def main() = () {text}")
            self.assertEqual(raised.exception.id, id_)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_consts(self) -> None:
        declarations = textwrap.dedent("""\
            ## A full turn.
            const tau: Float64 = 6.283185307179586

            const powers: Arr<UInt64, 4> = [1, 10, 100, 18446744073709551615]

            const grid: Arr<Arr<Int8, 3>, 2> = [[1, -2, 3], [-4, 5, -128]]

            const origin: { x: Float32, y: Float32 } = { x = 1.5, y = -2.25 }

            const marks: Arr<{ at: UInt16, weight: Int16 }, 2> =
                [{ at = 7, weight = -3 }, { weight = 9, at = 65535 }]

            const small: UInt8 = 200

            const least: Int64 = -9223372036854775808

            const width: USize = 4096

            const none: Arr<Float64, 0> = []

            struct Use

            impl Use =
                def sum(index: USize, total: UInt64) -> UInt64 =
                    if index == 3 then total else Use.sum(index + 1, total + powers[index])
                def shadowed(small: Int32) -> Int32 = small
                def scaled<T: Display>(value: T) -> Text = fmt("{}x{}", value, small)
            """)
        cases = {
            "tau": "6.283185307179586",
            "powers[3]": "18446744073709551615",
            "Use.sum(0, 0)": "111",
            "grid[1][2]": "-128",
            "grid[0].span()[1]": "-2",
            "origin.x + origin.y": "-0.75",
            "marks[0].weight": "-3",
            "marks[1].at": "65535",
            "small": "200",
            "least": "-9223372036854775808",
            "width": "4096",
            "none.len()": "0",
            "powers == [1, 10, 100, 18446744073709551615]": "true",
            # A const is read where it is: the same bytes every time.
            "powers.cast::<Arr<UInt8, 32>>()[8]": "10",
            # A parameter, a `let` or a closure's own name comes first, and a
            # closure reads a const without holding a copy.
            "Use.shadowed(3)": "3",
            "let small = 1 in small": "1",
            "let add = |i: USize| powers[i] + UInt64(small) in add(1)": "210",
            "Use.scaled(2)": "2x200",
        }
        body = "\n".join(f"show({case});" for case in cases) + "\n()"
        expected = "".join(f"{answer}\n" for answer in cases.values())
        program = main_program(body, declarations)
        for arch in ARCHES:
            with self.subTest(arch=arch):
                self.assertEqual(run(program, arch), expected)
        # A const that is never read costs nothing, and one that is read is
        # in the module's data once.
        wat = wasm.emit(compile_text(main_program("show(powers[1])", declarations)))
        self.assertEqual(wat.count("\\ff\\ff\\ff\\ff\\ff\\ff\\ff\\ff"), 1)
        failures = {
            # For now a const is a literal, and its type is Pod.
            "const x: Int32 = 1 + 2": "not-constant",
            "const x: Arr<Int32, 2> = [1, Int32(2)]": "not-constant",
            "const x: Float64 = tau": "not-constant",
            "const x: Bool = true": "not-pod",
            'const x: Text = "text"': "not-pod",
            "const x: Span<Int32> = [1, 2]": "not-pod",
            "const x: { a: UInt8, b: UInt32 } = { a = 1, b = 2 }": "not-pod",
            # It is checked against its type as any literal is, used or not.
            "const x: UInt8 = 256": "literal-out-of-range",
            "const x: Arr<Int32, 2> = [1, 2, 3]": "type-mismatch",
            "const x: Float64 = 1": "type-mismatch",
            "const x: { a: Int32 } = { b = 1 }": "type-mismatch",
            "const x: Int32 = 1 const x: Int32 = 2": "duplicate-name",
        }
        for text, id_ in failures.items():
            with self.subTest(text=text), self.assertRaises(UserError) as raised:
                compile_text(
                    f"const tau: Float64 = 6.28 struct Main impl Main = def main() = () {text}"
                )
            self.assertEqual(raised.exception.id, id_)
        # A module exports a const by name, and another imports it.
        files = {
            "tables.snail": """\
                export { powers, Table }
                const powers: Arr<Int32, 3> = [1, 10, 100]
                const hidden: Int32 = 7
                struct Table
                impl Table =
                    def last() -> Int32 = powers[2] + hidden
                """,
            "main.snail": """\
                import { tables { powers, Table } }
                const hidden: Int32 = 1000
                struct Main
                impl Main =
                    def main() -> Int32 = powers[1] + Table.last() + hidden
                """,
        }
        self.assertEqual(execute(load_program(files)), "1117")
        mistakes = {
            "import { tables { hidden } } struct Main": "missing-symbol",
            "export { nothing } struct Main": "missing-symbol",
            "import { tables { powers } } const powers: Int32 = 1 struct Main": "duplicate-name",
        }
        for main, id_ in mistakes.items():
            with self.subTest(main=main), self.assertRaises(UserError) as raised:
                load_program({**files, "main.snail": main})
            self.assertEqual(raised.exception.id, id_)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_span_index_is_checked(self) -> None:
        program = (
            "struct Main impl Main = def main() -> Int32 = let a = [1].span() in a[1]"
        )
        with self.assertRaises(subprocess.CalledProcessError):
            execute(compile_text(program))

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_subspans(self) -> None:
        prefix = "struct Main impl Main = def main() -> Int32 = let a = [1, 2, 3, 4, 5].span() in "
        cases = (
            (
                "let b = a.subspan(1, 3) in b[0] * 100 + b[2] * 10 + Int32(b.len())",
                "243",
            ),
            ("let b = a.subspan(1, 3).subspan(2, 1) in b[0]", "4"),
            ("Int32(a.subspan(5, 0).len())", "0"),
            ("let b = a.subspan(0, 5) in if b == a then 1 else 0", "1"),
        )
        for main, expected in cases:
            with self.subTest(main=main):
                self.assertEqual(execute(compile_text(prefix + main)), expected)
        for main in ("a.subspan(1, 3)[3]", "a.subspan(6, 0)[0]", "a.subspan(2, 4)[0]"):
            with (
                self.subTest(main=main),
                self.assertRaises(subprocess.CalledProcessError),
            ):
                execute(compile_text(prefix + main))

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_records_arrays_and_specializations(self) -> None:
        cases = (
            (
                "struct Main impl Main = def main() -> Int32 = [4, 8][1]",
                "8",
            ),
            (
                "struct Main impl Main = def first(xs: Span<Int32>) -> Int32 = xs[0] def main() -> Int32 = let a = [4, 8, 15].span() in a[2] + Int32(a.len())",
                "18",
            ),
            (
                "struct Main impl Main = def first(xs: Span<Int32>) -> Int32 = xs[0] def main() -> Int32 = Int32([4, 8].len())",
                "2",
            ),
            (
                "struct Main impl Main = def first(xs: Span<Int32>) -> Int32 = xs[0] def main() -> Int32 = Main.first([7, 9].span())",
                "7",
            ),
            (
                "struct Main impl Main = def first(xs: Span<Int32>) -> Int32 = xs[0] def main() -> Int32 = let a: Arr<Int32, 0> = [] in Int32(a.len())",
                "0",
            ),
            (
                'struct Main impl Main = def first(xs: Span<Int32>) -> Int32 = xs[0] def main() -> Int32 = Int32("héllo".utf8().len())',
                "6",
            ),
            (
                "struct Main impl Main = def main() -> Int32 = (if true then {b=2, a=1} else {a=3, b=4}).a",
                "1",
            ),
            (
                "struct Box<T: Any> { value: T } for<T: Any> impl Box<T> = def get(self) -> T = self.value def copy(self, value: T) -> Box<T> = Box<T> {value=value} struct Main impl Main = def main() -> Int32 = Box {value=1}.copy(2).get()",
                "2",
            ),
            (
                "struct Identity impl Identity = def id<T: Any>(x: T) -> T = x struct Main impl Main = def main() -> Int32 = let first = Identity.id(4) in if Identity.id(true) then first else 0",
                "4",
            ),
            (
                "struct Pair { left: Int32, right: Int32 } impl Pair = def sum(self) -> Int32 = left + right struct Main impl Main = def main() -> Int32 = Pair {right=4, left=3}.sum()",
                "7",
            ),
        )
        for text, expected in cases:
            with self.subTest(text=text):
                self.assertEqual(execute(compile_text(text)), expected)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_traits_and_impls(self) -> None:
        shapes = textwrap.dedent("""\
            trait Shape =
                def area(self) -> Int32
                def twice(self) -> Int32 = self.area() * 2
            trait Describe =
                def size(self) -> Int32
            struct Square { side: Int32 }
            struct Rect { w: Int32, h: Int32 }
            struct Box<T: Shape> { value: T }
            impl Square: Shape =
                def area(self) -> Int32 = side * side
            impl Rect: Shape =
                def area(self) -> Int32 = w * h
            impl Rect =
                def square(side: Int32) -> Rect = Rect { w = side, h = side }
                ## The type's own method wins over the trait's.
                def twice(self) -> Int32 = 7
            ## A blanket impl: every Shape describes itself.
            for<T: Shape>
            impl T: Describe =
                def size(self) -> Int32 = self.area() + 1
            for<T: Shape>
            impl Box<T> =
                def area(self) -> Int32 = value.area()
            trait Sized: Shape
            impl Square: Sized
            struct Main
            impl Main =
                def total<S: Shape>(shape: S) -> Int32 = shape.twice()
                def sized<S: Sized>(shape: S) -> Int32 = shape.area() + 1
            """)
        cases = (
            # A bound of a trait gives its supertraits' methods too.
            ("def main() -> Int32 = Main.sized(Square { side = 2 })", "5"),
            ("def main() -> Int32 = Main.total(Square { side = 3 })", "18"),
            ("def main() -> Int32 = Rect.square(2).twice()", "7"),
            ("def main() -> Int32 = Main.total(Rect.square(2))", "8"),
            (
                "def main() -> Int32 = Box { value = Rect { w = 2, h = 5 } }.area()",
                "10",
            ),
            ("def main() -> Int32 = Square { side = 2 }.size() * 2", "10"),
        )
        for main, expected in cases:
            with self.subTest(main=main):
                self.assertEqual(
                    execute(compile_text(shapes + "    " + main)), expected
                )

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_enums_and_match(self) -> None:
        enums = textwrap.dedent("""\
            enum Color =
            | Red
            | Green
            | Rgb { r: Int32, g: Int32, b: Int32 }
            enum List<T: Any> = Empty | Cons { head: T, tail: &List<T> }
            struct Point { x: Int32, y: Int32 }
            for<T: Any>
            impl List<T> =
                def length(self) -> Int32 =
                    match self with
                    | List.Empty -> 0
                    | List.Cons { tail } -> 1 + tail.length()
            impl Color =
                def score(self) -> Int32 =
                    match self with
                    | Color.Red -> 1
                    | Color.Green -> (2 | 8)
                    | Color.Rgb { r, g = 0, b } -> r + b
                    | Color.Rgb { r, g } -> r * g
            struct Main
            impl Main =
                def at(p: Point) -> Int32 =
                    match p with
                    | Point { x = 0, y } -> y
                    | Point { x, y = 1 } -> x * 10
                    | _ -> -1
            """)
        cases = (
            (
                "List.Cons { head = 1, tail = &List.Cons { head = 2, tail = &List<Int32>.Empty } }.length()",
                "2",
            ),
            ("let empty: List<Bool> = List.Empty in empty.length()", "0"),
            ("Color.Red.score()", "1"),
            ("Color.Green.score()", "10"),
            ("Color.Rgb { r = 2, g = 0, b = 5 }.score()", "7"),
            ("Color.Rgb { r = 2, g = 3, b = 5 }.score()", "6"),
            ("Main.at(Point { x = 0, y = 4 })", "4"),
            ("Main.at(Point { x = 3, y = 1 })", "30"),
            ("Main.at(Point { x = 3, y = 2 })", "-1"),
            ("match true with | true -> 1 | false -> 0", "1"),
            ("match 5 with | 4 -> 0 | n -> n * 2", "10"),
            ("let Point { x, y = b } = Point { x = 4, y = 5 } in x * 10 + b", "45"),
            ("let { a, b = { c } } = { a = 1, b = { c = 2 } } in a * 10 + c", "12"),
            (
                "match { a = 0, b = 7 } with | { a = 0, b } -> b | { a, b = _ } -> a",
                "7",
            ),
            ("let _ = 3 in let () = () in 8", "8"),
        )
        for main, expected in cases:
            with self.subTest(main=main):
                program = enums + "    def main() -> Int32 = " + main
                self.assertEqual(execute(compile_text(program)), expected)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_modules(self) -> None:
        files = {
            "geo/points.snail": """\
                export { Point, Area }
                struct Point { x: Int32, y: Int32 }
                struct Hidden
                trait Area =
                    def area(self) -> Int32
                impl Point =
                    def sum(self) -> Int32 = x + y
                impl Point: Area =
                    def area(self) -> Int32 = x * y
                """,
            "other.snail": """\
                export { Point, Maker }
                ## Another Point, which must not collide with geo.points'.
                struct Point { z: Int64 }
                struct Maker
                impl Maker =
                    def make() -> Point = Point { z = 7 }
                    def z(p: Point) -> Int32 = Int32(p.z)
                """,
            "main.snail": """\
                import {
                    geo.points { Point, Area }
                    other { Maker }
                }
                struct Main
                impl Main =
                    def total<T: Area>(shape: T) -> Int32 = shape.area()
                    def main() -> Int32 =
                        let p = Point { x = 2, y = 3 } in
                        p.sum() * 1000 + Main.total(p) * 10 + Maker.z(Maker.make())
                """,
        }
        self.assertEqual(execute(load_program(files)), "5067")
        failures = {
            "import { geo.points { Hidden } } struct Main": "missing-symbol",
            "import { nowhere { Thing } } struct Main": "missing-module",
            "import { geo.points { Point } } struct Point": "duplicate-name",
            "import { geo.points { Point } } struct Main impl Point = def f() = ()": "orphan-impl",
            # A builtin type belongs to no module.
            "struct Main impl Text = def f() = ()": "orphan-impl",
            # A trait's methods are in scope only where the trait is.
            "import { geo.points { Point } } struct Main "
            "impl Main = def main() = let s = Point { x = 1, y = 2 }.area() in ()": "missing-method",
        }
        for main, id_ in failures.items():
            with self.subTest(main=main), self.assertRaises(UserError) as raised:
                load_program({**files, "main.snail": main})
            self.assertEqual(raised.exception.id, id_)
        # A generic method's parameter types mean what they do where they
        # are written: `Hidden` and `Self` are not the caller's.
        hints = {
            "lib.snail": """\
                export { Lib }
                struct Hidden { n: Int64 }
                struct Lib { n: Int64 }
                impl Lib =
                    def hidden() -> Hidden = Hidden { n = 4 }
                    def sum<U: Any>(self, h: Hidden, other: Self, keep: U) -> Int64 =
                        n + h.n + other.n
                """,
            "main.snail": """\
                import { lib { Lib } }
                struct Main
                impl Main =
                    def main() -> Int32 =
                        Int32(Lib { n = 1 }.sum(Lib.hidden(), Lib { n = 2 }, true))
                """,
        }
        self.assertEqual(execute(load_program(hints)), "7")
        # `common` and the names under it are the library's. A file beside the
        # entry is never read for one, and no module of the program has one;
        # any other name is free, the last part of a library module's too.
        thing = """\
            export { Thing }
            struct Thing
            impl Thing =
                def seven() -> Int32 = 7
            """
        main = """\
            import { %s { Thing } }
            struct Main
            impl Main =
                def main() -> Int32 = Thing.seven()
            """
        self.assertEqual(
            execute(
                load_program({"main.snail": main % "prelude", "prelude.snail": thing})
            ),
            "7",
        )
        with self.assertRaises(UserError) as raised:
            load_program(
                {"main.snail": main % "common.mine", "common/mine.snail": thing}
            )
        self.assertEqual(raised.exception.id, "missing-module")
        for name in ("common", "common.mine", "common.prelude"):
            with self.subTest(name=name), self.assertRaises(UserError) as raised:
                lower.lower((modules.Source(name, parse("struct Main")),), "Main")
            self.assertEqual(raised.exception.id, "duplicate-name")
        # Nor does a declaration or a type parameter take a name a type has.
        for text in (
            "struct Int32 { flag: Bool }",
            "enum Self = A",
            "trait Fn",
            "struct S impl S = def f<Text: Any>(x: Text) = ()",
            "struct P struct S impl S = def f<P: Any>(x: P) = ()",
            "struct B<T: Any> { x: T } for<T: Any> impl B<T> = def f<T: Any>(self, y: T) = ()",
        ):
            with self.subTest(text=text), self.assertRaises(UserError) as raised:
                compile_text(f"struct Main {text}")
            self.assertEqual(raised.exception.id, "duplicate-name")
        # Taking one of the prelude's names is reported where it is declared.
        with self.assertRaises(UserError) as raised:
            compile_text("struct Main\n\nstruct Display")
        self.assertEqual(raised.exception.id, "duplicate-name")
        self.assertEqual(raised.exception.loc.span.beg.line, 2)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_fmt(self) -> None:
        program = textwrap.dedent("""\
            struct P { x: Int32, y: Int32 }
            impl P: Display =
                def display(self) -> Text = fmt("({}, {})", x, y)
            struct Print impl Print = extern def print(text: Text) from "snail_runtime__print_utf8"
            struct Main
            impl Main =
                def main() =
                    let small: UInt8 = 255 in
                    let big: UInt64 = 18446744073709551615 in
                    let point = fmt("{}", P { x = 1, y = -2 }) in
                    Print.print(
                        fmt(
                            "n={} {} {} {} {} {} {}{{}}\\n",
                            -7, small, big, 1 << 4, true, 2.5, point,
                        )
                    );
                    Print.print(fmt("{}{}{}", "é".concat(""), "".concat("ü"), point.concat("!\\n")));
                    let tenth: Float32 = 0.1 in
                    let large: Float32 = 16777217.0 in
                    let third = Float32(1.0 / 3.0) in
                    Print.print(
                        fmt("{} {} {} {} {}\\n", tenth, large, third, -tenth / 0.0, Float64(tenth))
                    )
            """)
        self.assertEqual(
            run(program),
            "n=-7 255 18446744073709551615 16 true 2.5 (1, -2){}\néü(1, -2)!\n"
            "0.1 16777216 0.33333334 -Infinity 0.10000000149011612\n",
        )
        cases = {
            # Braces, no values, one value alone, a trailing comma, a receiver.
            'Print.print(fmt("{{}} and {{{}}}\\n", 1,))': "{} and {1}\n",
            'Print.print(fmt("plain\\n"))': "plain\n",
            'Print.print(fmt("{}", "alone\\n"))': "alone\n",
            'show(fmt("a{}", 12).utf8().len())': "3\n",
            # Values are evaluated once each, left to right.
            'let one = fmt("{}", 1) in show(fmt("{}{}{}", one, fmt("<{}>", one), one))': "1<1>1\n",
        }
        for body, expected in cases.items():
            with self.subTest(body=body):
                self.assertEqual(run(main_program(body)), expected)
        failures = {
            'Print.print(fmt("{} {}", 1))': "argument-count",
            'Print.print(fmt("none", 1))': "argument-count",
            'Print.print(fmt("{}", Main {}))': "unsatisfied-bound",
        }
        for body, id_ in failures.items():
            with self.subTest(body=body):
                with self.assertRaises(UserError) as raised:
                    compile_text(main_program(body))
                self.assertEqual(raised.exception.id, id_)
        for literal in ('"{x}"', '"{"', '"}"', '"{0}"', '"{} }"'):
            with self.subTest(literal=literal):
                with self.assertRaises(ParseError) as raised:
                    parse(main_program(f"Print.print(fmt({literal}, 1))"))
                self.assertEqual(raised.exception.id, "invalid-format")
        # `<<` shifts integers, and nothing else.
        shift = "struct Main impl Main = def main() -> Int32 = 1 << 4"
        self.assertEqual(execute(compile_text(shift)), "16")
        with self.assertRaises(UserError) as raised:
            compile_text(
                "struct S struct Main impl Main = def main() = let x = S {} << 1 in ()"
            )
        self.assertEqual(raised.exception.id, "undefined-operator")

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_integers_are_formatted_in_snail(self) -> None:
        values = {
            "Int8": (-128, -1, 0, 127),
            "Int16": (-32768, 32767),
            "Int32": (-2147483648, -10, 9, 10, 99, 100, 2147483647),
            "Int64": (-9223372036854775808, -1, 0, 9223372036854775807),
            "UInt8": (0, 255),
            "UInt16": (65535,),
            "UInt32": (4294967295,),
            "UInt64": (
                0,
                999999999,
                1000000000,
                9999999999999999999,
                10000000000000000000,
                18446744073709551615,
            ),
            "USize": (0, 4294967295),
        }
        cases = tuple((kind, v) for kind, each in values.items() for v in each)
        body = "\n".join(
            f"let v{i}: {kind} = {value} in show(v{i});"
            for i, (kind, value) in enumerate(cases)
        )
        expected = "".join(f"{value}\n" for _, value in cases)
        program = main_program(body + "\n()")
        for arch in ARCHES:
            with self.subTest(arch=arch):
                self.assertEqual(run(program, arch), expected)
        # The digits are worked out by the library, in Snail: the module asks
        # its host for no number's text.
        wat = wasm.emit(compile_text(program))
        self.assertIn('"snail_runtime__print_utf8"', wat)
        self.assertNotIn("snail_runtime__format", wat)
        # A program can name the library's modules, and its own types can
        # have the names of what is in them.
        direct = textwrap.dedent("""\
            import {
                common.digits { Digits }
            }
            struct Utf8
            struct Main
            impl Main =
                def main() -> Int32 = Int32(Digits.signed(-1234).utf8().len())
            """)
        self.assertEqual(execute(compile_text(direct)), "5")
        shadowed = "struct Digits struct Utf8"
        self.assertEqual(run(main_program("show(-12)", shadowed)), "-12\n")

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_floats_are_formatted_in_snail(self) -> None:
        program = textwrap.dedent("""\
            struct Main

            impl Main =
                def main() =
                    Main.random64(0, 88172645463325252);
                    Main.random32(0, 1234567890123456789);
                    Main.thousandths(0);
                    Main.powers64(0);
                    Main.powers32(0);
                    Main.tiny(1);
                    Main.wide(1)

                def next(state: UInt64) -> UInt64 =
                    state * 6364136223846793005 + 1442695040888963407

                def random64(i: Int32, state: UInt64) =
                    if i == 1500 then () else
                    Print.print(fmt("{}\\n", state.cast::<Float64>()));
                    Main.random64(i + 1, Main.next(state))

                def random32(i: Int32, state: UInt64) =
                    if i == 1500 then () else
                    Print.print(fmt("{}\\n", UInt32(state >> 32).cast::<Float32>()));
                    Main.random32(i + 1, Main.next(state))

                def thousandths(i: Int32) =
                    if i == 1500 then () else
                    let wide = Float64(i) / 1000.0 in
                    let narrow = Float32(i) / 1000.0 in
                    Print.print(fmt("{} {} {}\\n", wide, narrow, Float64(i) / -7.0));
                    Main.thousandths(i + 1)

                def powers64(e: UInt64) =
                    if e >= 2047 then () else
                    let bits = e << 52 in
                    let above = (bits + 1).cast::<Float64>() in
                    let last = (bits + 4503599627370495).cast::<Float64>() in
                    Print.print(fmt("{} {} {}\\n", bits.cast::<Float64>(), above, last));
                    Main.powers64(e + 9)

                def powers32(e: UInt32) =
                    if e == 255 then () else
                    let bits = e << 23 in
                    let above = (bits + 1).cast::<Float32>() in
                    let last = (bits + 8388607).cast::<Float32>() in
                    Print.print(fmt("{} {} {}\\n", bits.cast::<Float32>(), above, last));
                    Main.powers32(e + 1)

                def tiny(bits: UInt64) =
                    if bits == 200 then () else
                    let narrow = UInt32(bits).cast::<Float32>() in
                    Print.print(fmt("{} {}\\n", bits.cast::<Float64>(), narrow));
                    Main.tiny(bits + 1)

                def wide(i: Int32) =
                    if i == 1200 then () else
                    let large = Float32(i) * 1e18 in
                    let small = Float32(i) * 1e-9 in
                    Print.print(
                        fmt("{} {} {} {}\\n", Float64(i) * 1e18, Float64(i) * 1e-9, large, small)
                    );
                    Main.wide(i + 1)

            struct Print

            impl Print =
                extern def print(text: Text) from "snail_runtime__print_utf8"
            """)

        def narrow(value: float) -> float:
            return struct.unpack("<f", struct.pack("<f", value))[0]

        def of_bits(bits: int, kind: str) -> float:
            stored = bits.to_bytes(8 if kind == "<d" else 4, "little")
            return cast(float, struct.unpack(kind, stored)[0])

        expected: list[str] = []
        state = 88172645463325252
        for _ in range(1500):
            expected.append(spell_float(of_bits(state, "<d"), 53))
            state = (state * 6364136223846793005 + 1442695040888963407) % (1 << 64)
        state = 1234567890123456789
        for _ in range(1500):
            expected.append(spell_float(of_bits(state >> 32, "<f"), 24))
            state = (state * 6364136223846793005 + 1442695040888963407) % (1 << 64)
        for i in range(1500):
            expected.append(spell_float(i / 1000.0, 53))
            expected.append(spell_float(narrow(narrow(i) / narrow(1000.0)), 24))
            expected.append(spell_float(i / -7.0, 53))
        for e in range(0, 2047, 9):
            for bits in ((e << 52), (e << 52) + 1, (e << 52) + 4503599627370495):
                expected.append(spell_float(of_bits(bits, "<d"), 53))
        for e in range(255):
            for bits in ((e << 23), (e << 23) + 1, (e << 23) + 8388607):
                expected.append(spell_float(of_bits(bits, "<f"), 24))
        for bits in range(1, 200):
            expected.append(spell_float(of_bits(bits, "<d"), 53))
            expected.append(spell_float(of_bits(bits, "<f"), 24))
        for i in range(1, 1200):
            expected.append(spell_float(i * 1e18, 53))
            expected.append(spell_float(i * 1e-9, 53))
            expected.append(spell_float(narrow(narrow(i) * narrow(1e18)), 24))
            expected.append(spell_float(narrow(narrow(i) * narrow(1e-9)), 24))
        for arch in ARCHES:
            with self.subTest(arch=arch):
                self.assertEqual(run(program, arch).split(), expected)
        # How JavaScript spells them, which the reference above agrees with.
        cases = {
            "1e21": "1e+21",
            "999999999999999900000.0": "999999999999999900000",
            "123456789012345680000.0": "123456789012345680000",
            "1e-7": "1e-7",
            "0.000001": "0.000001",
            "2.5e-5": "0.000025",
            "123456.789": "123456.789",
            "100.0": "100",
            "0.1 + 0.2": "0.30000000000000004",
            "5e-324": "5e-324",
            "1.7976931348623157e308": "1.7976931348623157e+308",
            "-1.5e300": "-1.5e+300",
            "0.0": "0",
            "-0.0": "0",
            "0.0 / 0.0": "NaN",
            "1.0 / 0.0": "Infinity",
            "-1.0 / 0.0": "-Infinity",
            # A Float32 at its own width; a tie goes to the even digit.
            "let f: Float32 = 0.1 in f": "0.1",
            "let f: Float32 = 16777217.0 in f": "16777216",
            "let f: Float32 = 3.4028235e38 in f": "3.4028235e+38",
            "let f: Float32 = 1e-45 in f": "1e-45",
            "let f: Float32 = 0.000244140625 in f": "0.00024414062",
            "let f: Float32 = 0.0 in f / f": "NaN",
        }
        body = "\n".join(f"show({case});" for case in cases) + "\n()"
        answers = "".join(f"{answer}\n" for answer in cases.values())
        self.assertEqual(run(main_program(body)), answers)
        self.assertEqual(spell_float(0.1 + 0.2, 53), "0.30000000000000004")
        self.assertEqual(spell_float(narrow(0.000244140625), 24), "0.00024414062")
        self.assertEqual(spell_float(1e21, 53), "1e+21")
        # No number's text comes from the host, and a program that prints no
        # float does not carry the powers of ten, of which `10^0` is `2^127`.
        wat = wasm.emit(compile_text(main_program(body)))
        self.assertNotIn("snail_runtime__format", wat)
        self.assertIn("\\00" * 15 + "\\80", wat)
        without = wasm.emit(compile_text(main_program("show(1)")))
        self.assertLess(len(without), len(wat) // 4)
        # The powers are what their module says they are: each power of ten
        # from `2^127` up to `2^128`, rounded up.
        powers = next(s for s in modules.library() if s.name == "common.powers")
        (table,) = (c.value for c in powers.file.constants)
        assert isinstance(table, ast.ArrayExpr)
        found: list[int] = []
        for pair in table.elements:
            assert isinstance(pair, ast.ArrayExpr)
            low, high = pair.elements
            assert isinstance(low, ast.IntExpr) and isinstance(high, ast.IntExpr)
            found.append(low.value + (high.value << 64))

        def ten(e: int) -> int:
            exact = Fraction(10) ** e
            log2 = exact.numerator.bit_length() - exact.denominator.bit_length()
            log2 -= Fraction(2) ** log2 > exact
            return math.ceil(exact * Fraction(2) ** (127 - log2))

        self.assertEqual(found, [ten(e) for e in range(-292, 325)])

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_a_host_answers_text(self) -> None:
        # An extern that answers a text is handed where to write its span. It
        # asks the program for a boxed array of bytes and fills it; the program
        # frees the array like any other.
        program = textwrap.dedent("""\
            struct Host
            impl Host =
                extern def name(times: Int32) -> Text from "host_name"
            struct Main
            impl Main =
                def main() -> Int32 =
                    let name = Host.name(2) in
                    Int32(fmt("{}!{}", name, name).utf8().len())
            """)
        host = (
            "host_name(times, out) {"
            ' const bytes = new TextEncoder().encode("né".repeat(times));'
            " const box = instance.exports.snail_alloc_bytes(bytes.length);"
            " new Uint8Array(instance.exports.memory.buffer, box + 8, bytes.length).set(bytes);"
            " new Uint32Array(instance.exports.memory.buffer, out, 3).set([box, 0, bytes.length]);"
            " }"
        )
        self.assertEqual(execute(compile_text(program), host), "13")

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_text_from_utf8(self) -> None:
        sequences = (
            # One scalar value each, at the ends of every length's range.
            (0,),
            (127,),
            (194, 128),
            (223, 191),
            (224, 160, 128),
            (237, 159, 191),
            (238, 128, 128),
            (239, 191, 191),
            (240, 144, 128, 128),
            (244, 143, 191, 191),
            (104, 195, 169, 226, 130, 172, 240, 159, 144, 140, 33),
            # A continuation byte with no lead, and a lead with too few.
            (128,),
            (191,),
            (195,),
            (226, 130),
            (240, 159, 144),
            (104, 105, 244),
            # More bytes than the value needs.
            (192, 128),
            (193, 191),
            (224, 159, 191),
            (240, 143, 191, 191),
            # A surrogate, a value past the last, and bytes that are no lead.
            (237, 160, 128),
            (237, 191, 191),
            (244, 144, 128, 128),
            (245, 128, 128, 128),
            (248, 136, 128, 128, 128),
            (255,),
            # A lead followed by something that does not continue it.
            (195, 40),
            (195, 195, 169),
            (226, 40, 172),
            (226, 130, 40),
            (226, 130, 192),
            (240, 40, 144, 140),
            (240, 159, 40, 140),
            (240, 159, 144, 40),
            (240, 159, 144, 255),
        )

        def utf8(sequence: tuple[int, ...]) -> bool:
            try:
                bytes(sequence).decode("utf-8")
            except UnicodeDecodeError:
                return False
            return True

        body = "\n".join(
            f"let b{i}: Arr<UInt8, {len(s)}> = [{', '.join(map(str, s))}] in"
            f" show(Utf8.valid(b{i}.span()));"
            for i, s in enumerate(sequences)
        )
        program = "import { common.utf8 { Utf8 } }\n" + main_program(
            body + "\nshow(Utf8.valid(b0.span().subspan(1, 0)))"
        )
        expected = "".join(f"{str(utf8(s)).lower()}\n" for s in (*sequences, ()))
        self.assertIn("false", expected)
        for arch in ARCHES:
            with self.subTest(arch=arch):
                self.assertEqual(run(program, arch), expected)
        # Every pair of bytes: two of the 128 ASCII ones, or one of the 1,920
        # values that take two.
        pairs = textwrap.dedent("""\
            import { common.utf8 { Utf8 } }
            struct Main
            impl Main =
                def main() -> Int32 = Main.count(0, 0)
                def count(pair: Int32, valid: Int32) -> Int32 =
                    if pair == 65536 then valid else
                    let bytes = [UInt8(pair >> 8), UInt8(pair & 255)] in
                    Main.count(pair + 1, valid + (if Utf8.valid(bytes.span()) then 1 else 0))
            """)
        self.assertEqual(execute(compile_text(pairs)), str(128 * 128 + 1920))
        # `Text.try_from_utf8(bytes)` is the text over those bytes, which it
        # shares, or nothing when they are not UTF-8. `text.utf8()` is its
        # inverse.
        declarations = textwrap.dedent("""\
            struct Try
            impl Try =
                def text(bytes: Span<UInt8>) -> Text =
                    match Text.try_from_utf8(bytes) with
                    | Option.Some { value } -> value
                    | Option.None -> "not UTF-8"
            """)
        setup = "let b: Arr<UInt8, 6> = [104, 195, 169, 240, 159, 144] in\n"
        cases = {
            "show(Try.text(b.span().subspan(0, 3)))": "hé\n",
            "show(Try.text(b.span()))": "not UTF-8\n",
            'show(Try.text("snail 🐌".utf8()))': "snail 🐌\n",
            'show(Try.text("héllo".utf8().subspan(1, 2)))': "é\n",
            'show(Try.text("héllo".utf8().subspan(0, 2)))': "not UTF-8\n",
            'show(Try.text("héllo".utf8().subspan(3, 0)).utf8().len())': "0\n",
            'show(Text.try_from_utf8("a".utf8()) == Option.Some { value = "a" })': "true\n",
            "show(Text.try_from_utf8(b.span()) == Option.None)": "true\n",
        }
        for (body, expected), arch in itertools.product(cases.items(), ARCHES):
            with self.subTest(body=body, arch=arch):
                program = main_program(setup + body, declarations)
                self.assertEqual(run(program, arch), expected)
        # Only the library writes `Text(bytes)`, which checks nothing, and
        # only the prelude gives a builtin type methods.
        failures = {
            'show(Text("a".utf8()))': "invalid-conversion",
            "show(Text(5))": "invalid-conversion",
            "show(Text.nothing())": "missing-method",
        }
        for body, id_ in failures.items():
            with self.subTest(body=body), self.assertRaises(UserError) as raised:
                compile_text(main_program(body))
            self.assertEqual(raised.exception.id, id_)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_bindings_stay_apart(self) -> None:
        # Expressions that start at one place bind locals of one name.
        cases = {
            "let add = |a: Int32| |b: Int32| a + b in show(add(1)(2))": "3\n",
            "let s = [[1, 2].span(), [3, 4].span()].span() in show(s[1][0])": "3\n",
            "let s = [1, 2, 3, 4].span() in show(s.subspan(1, 3).subspan(1, 2)[0])": "3\n",
            'Print.print("a".concat("b").concat("c\\n"))': "abc\n",
            # A closure's own names are not ones a parameter can take.
            "let k = 2 in let f = |env: Int32, closure: Int32| env + closure + k in show(f(1, 3))": "6\n",
        }
        for body, expected in cases.items():
            with self.subTest(body=body):
                self.assertEqual(run(main_program(body)), expected)
        with self.assertRaises(UserError) as raised:
            compile_text(
                main_program("let f = |x: Int32, x: Int32| x in show(f(1, 2))")
            )
        self.assertEqual(raised.exception.id, "duplicate-name")

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_arrays_that_are_not_stored_check_their_index(self) -> None:
        self.assertEqual(
            run(
                main_program(
                    'let xs = [(), ()] in let u = xs[1] in Print.print("in\\n")'
                )
            ),
            "in\n",
        )
        for body in (
            'let xs = [(), ()] in let u = xs[2] in Print.print("out\\n")',
            "let xs: Arr<Int32, 0> = [] in show(xs[0])",
        ):
            with (
                self.subTest(body=body),
                self.assertRaises(subprocess.CalledProcessError),
            ):
                run(main_program(body))

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_text_literals(self) -> None:
        # Longer than an instruction can list; equal literals share their data.
        long = "x" * 20000
        text = main_program(f'Print.print("{long}\\n"); Print.print("{long}\\n")')
        self.assertEqual(run(text), (long + "\n") * 2)
        self.assertEqual(wasm.emit(compile_text(text)).count("(data "), 1)
        escapes = r'Print.print("\t|\\|\"|\u{e9}|\u{1F40C}|\0|\n")'
        self.assertEqual(run(main_program(escapes)), '\t|\\|"|é|🐌|\0|\n')
        for literal in (
            r'"\q"',
            r'"\x41"',
            r'"\u00e9"',
            r'"\u{D800}"',
            r'"\u{110000}"',
            r'"\N{BULLET}"',
        ):
            with self.subTest(literal=literal), self.assertRaises(ParseError) as raised:
                parse(main_program(f"Print.print({literal})"))
            self.assertEqual(raised.exception.id, "invalid-escape")
        with self.assertRaises(ParseError) as raised:
            parse(r'struct E impl E = extern def f() from "\x"')
        self.assertEqual(raised.exception.id, "invalid-escape")

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_number_rules(self) -> None:
        cases = {
            # A sign written on a literal is part of the literal.
            "let x: Int64 = -1 in show(x)": "-1\n",
            "let x: Int8 = -128 in show(x)": "-128\n",
            "let x: Int32 = -2147483648 in show(x)": "-2147483648\n",
            "let n: Int64 = 5 in show(n == -1); show(-1 + n)": "false\n4\n",
            "let f: Float32 = -0.5 in show(f); show(f * +3.0)": "-0.5\n-1.5\n",
            # A float saturates at a narrow integer's limits, as at a wide one's.
            "show(Int8(300.0)); show(Int8(-300.0)); show(UInt8(300.0)); show(UInt8(-1.0))": "127\n-128\n255\n0\n",
            "show(Int16(1.0e9)); show(Int32(3.0e10)); show(Int8(0.0 / 0.0))": "32767\n2147483647\n0\n",
            # Integers wrap around, and a shift count is taken modulo the width.
            "let x: Int32 = 2147483647 in show(x + 1)": "-2147483648\n",
            "let x: Int8 = -128 in show(x - 1); show(x % -1); show(x / 2)": "127\n0\n-64\n",
            "let b: Int8 = 1 in show(b << 9); show(b << 7 >> 15)": "2\n-1\n",
            "let u: UInt16 = 1 in show(u << 17); show(1 << 33)": "2\n2\n",
            # `&` and `^` bind tighter than a comparison.
            "let x: Int32 = 6 in show(x & 1 == 0); show(x ^ 3 == 5)": "true\ntrue\n",
        }
        for body, expected in cases.items():
            with self.subTest(body=body):
                self.assertEqual(run(main_program(body)), expected)
        # The least value divided by -1 traps at every width, as a zero divisor does.
        for body in (
            "let x: Int8 = -128 in show(x / -1)",
            "let x: Int16 = -32768 in show(x / -1)",
            "let x: Int32 = -2147483648 in show(x / -1)",
            "let x: UInt8 = 1 in show(x / 0)",
        ):
            with (
                self.subTest(body=body),
                self.assertRaises(subprocess.CalledProcessError),
            ):
                run(main_program(body))
        failures = {
            "let x: UInt8 = -1 in ()": "literal-out-of-range",
            "let x: Int8 = 128 in ()": "literal-out-of-range",
            "show(1e999)": "literal-out-of-range",
            "let f: Float32 = 1e39 in ()": "literal-out-of-range",
            "let x: UInt32 = 5 in show(-x)": "undefined-operator",
            # Nothing infers a literal's type through an expression.
            "let y: Float32 = 1.0 / 3.0 in ()": "type-mismatch",
            "let n: Int64 = 1 + 2 in ()": "type-mismatch",
            "let n: Int64 = -(1) in ()": "type-mismatch",
        }
        for body, id_ in failures.items():
            with self.subTest(body=body), self.assertRaises(UserError) as raised:
                compile_text(main_program(body))
            self.assertEqual(raised.exception.id, id_)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_patterns_are_checked(self) -> None:
        declarations = textwrap.dedent("""\
            enum E = A { value: Int32 } | B
            enum One = Only { value: Int32 }
            derive(PartialEq)
            struct P { x: Bool, y: Bool }
            """)
        cases = {
            # A case alone matches whatever its fields hold.
            "show(match E.A { value = 3 } with | E.A -> 1 | E.B -> 2)": "1\n",
            # A text pattern compares with `eq`.
            'show(match "b" with | "a" -> 1 | "b" -> 2 | _ -> 3)': "2\n",
            # The derived `eq` of an enum of one case has no arm for another.
            "show(One.Only { value = 1 } == One.Only { value = 1 }); show(One.Only { value = 1 } == One.Only { value = 2 })": "true\nfalse\n",
        }
        for body, expected in cases.items():
            with self.subTest(body=body):
                self.assertEqual(run(main_program(body, declarations)), expected)
        failures = {
            # An arm the arms before it leave nothing for.
            "show(match true with | _ -> 1 | true -> 2)": "unreachable-arm",
            "show(match true with | true -> 1 | false -> 2 | _ -> 3)": "unreachable-arm",
            "show(match 5 with | 1 -> 1 | 1 -> 2 | _ -> 3)": "unreachable-arm",
            'show(match "a" with | "a" -> 1 | "a" -> 2 | _ -> 3)': "unreachable-arm",
            "show(match E.B with | E.A { value = _ } -> 1 | E.B -> 2 | E.A { value = 3 } -> 3)": "unreachable-arm",
            "show(match P { x = true, y = true } with | P { x = true } -> 1 | P { x = false } -> 2 | P { y = true } -> 3)": "unreachable-arm",
            'show(match "a" with | "a" -> 1)': "non-exhaustive-match",
            # A case is built from exactly its fields, and tested by their names.
            "let e = E.A in ()": "field-mismatch",
            "let e = E.A { other = 1 } in ()": "field-mismatch",
            "let e = E.A { value = 1, value = 2 } in ()": "duplicate-name",
            "show(match E.B with | E.A { other } -> 1 | _ -> 2)": "missing-field",
            "show(match E.B with | E.A { value, value } -> 1 | _ -> 2)": "duplicate-name",
            # A pattern names its type as an expression does: through the scope.
            "show(match E.B with | F.B -> 1 | _ -> 2)": "missing-symbol",
            "show(match E.B with | One.Only { value = _ } -> 1 | _ -> 2)": "pattern-mismatch",
            "show(match P { x = true, y = true } with | E { x } -> 1)": "pattern-mismatch",
            # The value before `;` is dropped, so it must be Unit.
            "1 + 2; show(3)": "unused-value",
            'Print.print("a") == (); show(3)': "unused-value",
        }
        for body, id_ in failures.items():
            with self.subTest(body=body), self.assertRaises(UserError) as raised:
                compile_text(main_program(body, declarations))
            self.assertEqual(raised.exception.id, id_)
        # `let _ =` drops a value on purpose, and earlier arms may leave a rest.
        self.assertEqual(
            run(
                main_program(
                    "let _ = 1 + 2 in show(match E.A { value = 3 } with | E.A { value = 3 } -> 1 | E.A { value = _ } -> 2 | E.B -> 3)",
                    declarations,
                )
            ),
            "1\n",
        )

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_a_trait_names_its_method(self) -> None:
        declarations = textwrap.dedent("""\
            trait A =
                def name(self) -> Text
                def twice<T: Any>(self, value: T) -> T = value
            trait B =
                def name(self) -> Text
            struct S
            impl S: A =
                def name(self) -> Text = "a"
            impl S: B =
                def name(self) -> Text = "b"
            struct G
            impl G =
                def both<T: A + B>(value: T) -> Text = A.name(value).concat(B.name(value))
            """)
        body = 'show(fmt("{}{}{}", A.name(S {}), B.name(S {}), G.both(S {}))); show(A.twice<Int32>(S {}, 7)); show(A.twice(S {}, 8))'
        self.assertEqual(run(main_program(body, declarations)), "abab\n7\n8\n")
        failures = {
            "show(S {}.name())": "ambiguous-method",
            "show(A.name())": "receiver-mismatch",
            "show(A.name(1))": "missing-method",
            "show(A.missing(S {}))": "missing-method",
        }
        for body, id_ in failures.items():
            with self.subTest(body=body), self.assertRaises(UserError) as raised:
                compile_text(main_program(body, declarations))
            self.assertEqual(raised.exception.id, id_)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_methods_are_checked_where_they_are_declared(self) -> None:
        # Nothing here is called by `main`, which only prints.
        failures = {
            'struct Dead\nimpl Dead =\n    def broken() -> Int32 = "text"': "type-mismatch",
            "struct Dead\nimpl Dead =\n    def show<T: Any>(x: T) -> Text = x.name()": "missing-method",
            "struct Dead\nimpl Dead =\n    def one<T: Any>() -> T = 1": "type-mismatch",
            "trait Tr =\n    def f(self) -> Int32 = self.missing()": "missing-method",
            "trait Shape =\n    def area(self) -> Int32\nstruct Sq\nimpl Sq: Shape =\n    def area(self, extra: Bool) -> Int32 = 1": "signature-mismatch",
            "trait Shape =\n    def area(self) -> Int32\nstruct Sq\nimpl Sq: Shape =\n    def area(self) -> Int64 = 1": "signature-mismatch",
            # A method's type parameter needs the bounds the trait gives it.
            "trait Tr =\n    def f<T: Any>(self, x: T) -> T\nstruct S\nimpl S: Tr =\n    def f<T: Eq>(self, x: T) -> T = x": "signature-mismatch",
            'trait Show =\n    def show(self) -> Text\nimpl Int32: Show =\n    def show(self) -> Text = "int"\nfor<T: Any>\nimpl T: Show =\n    def show(self) -> Text = "any"': "overlapping-impls",
            "struct P\nimpl P =\n    def f() -> Int32 = 1\nimpl P =\n    def f() -> Int32 = 2": "duplicate-name",
            "struct B<T: Any> { x: T }\nfor<T: Any>\nimpl B<T> =\n    def f(self) -> Int32 = 1\nimpl B<Int32> =\n    def f(self) -> Int32 = 2": "duplicate-name",
            "struct F { f: Fn(Int32) -> Int32 }\nderive(PartialEq)": "undefined-operator",
            "trait Sub: PartialEq\nstruct B<T: Any> { x: T }\nfor<T: Any>\nimpl B<T>: Sub": "unsatisfied-bound",
        }
        for declarations, id_ in failures.items():
            with self.subTest(declarations=declarations):
                with self.assertRaises(UserError) as raised:
                    compile_text(main_program('Print.print("x")', declarations))
                self.assertEqual(raised.exception.id, id_)
        # One check of a generic body holds for every type: bounds give their
        # traits' methods and their supertraits', and a trait's own method
        # sees what `Self` must implement.
        declarations = textwrap.dedent("""\
            trait Named =
                def name(self) -> Text
            trait Loud: Named =
                def shout(self) -> Text = fmt("{}!", self.name())
            trait Map =
                def map<U: Any>(self, f: Fn(Int32) -> U) -> U
            struct S { n: Int32 }
            impl S: Named =
                def name(self) -> Text = "s"
            impl S: Loud
            impl S: Map =
                def map<V: Any>(self, f: Fn(Int32) -> V) -> V = f(n)
            struct G
            impl G =
                def twice<T: Loud>(x: T) -> Text = fmt("{}{}", x.shout(), x.name())
            """)
        body = "show(G.twice(S { n = 2 })); show(S { n = 2 }.map(|x: Int32| x + 1))"
        self.assertEqual(run(main_program(body, declarations)), "s!s\n3\n")

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_boxes(self) -> None:
        declarations = textwrap.dedent("""\
            struct Point { x: Int32, y: Int32 }
            impl Point =
                def total(self) -> Int32 = x + y
            enum List = Nil | Cons { head: Int32, tail: &List }
            derive(PartialEq)
            impl List =
                def sum(self, total: Int32) -> Int32 =
                    match self with
                    | List.Nil -> total
                    | List.Cons { head, tail } -> tail.sum(total + head)
            struct Lists
            impl Lists =
                def count(n: Int32, rest: List) -> List =
                    if n == 0 then rest else
                        Lists.count(n - 1, List.Cons { head = n, tail = &rest })
            struct Holder { boxed: &Point, numbers: &Arr<Int32, 3> }
            """)
        cases = {
            # `&e` puts a value in a box, and `.*` copies it out.
            "let p = &Point { x = 1, y = 2 } in show((p.*).x); show(p.*.y)": "1\n2\n",
            "let b: &Int64 = &5 in show(b.*); show(&7)": "5\n7\n",
            # A field, a method and an index reach through a box, or two.
            "let p = &Point { x = 1, y = 2 } in show(p.x); show(p.total())": "1\n3\n",
            "let pp = &&Point { x = 5, y = 6 } in show(pp.y); show(pp.total())": "6\n11\n",
            "let a = &[10, 20, 30] in show(a[1]); show(a.len())": "20\n3\n",
            "let h = Holder { boxed = &Point { x = 1, y = 2 }, numbers = &[1, 2, 3] } in show(h.boxed.y + h.numbers[2])": "5\n",
            # A span of a boxed array shares the box; one of an array boxes it.
            "let a = &[10, 20, 30] in let s = a.span() in show(s[2]); show(s.subspan(1, 2)[0])": "30\n20\n",
            "let s = [10, 20, 30].span() in show(s[0] + s.subspan(2, 1)[0])": "40\n",
            # A type holds itself through a box, and a pattern sees through it.
            "show(List.Cons { head = 1, tail = &List.Cons { head = 2, tail = &List.Nil } }.sum(0))": "3\n",
            "let l = &List.Nil in show(match l with | List.Nil -> 1 | List.Cons -> 2)": "1\n",
            "show(match List.Cons { head = 1, tail = &List.Cons { head = 2, tail = &List.Nil } } with | List.Cons { tail = List.Cons { head } } -> head | _ -> 0)": "2\n",
            # Boxes are equal when what they hold is.
            "show(&3 == &3); show(&List.Nil == &List.Cons { head = 1, tail = &List.Nil })": "true\nfalse\n",
            # A loop that passes and returns memory values keeps a constant stack.
            "show(Lists.count(100000, List.Nil).sum(0))": "705082704\n",
        }
        for (body, expected), arch in itertools.product(cases.items(), ARCHES):
            with self.subTest(body=body, arch=arch):
                self.assertEqual(run(main_program(body, declarations), arch), expected)
        failures = {
            "let p: Point = &Point { x = 1, y = 2 } in ()": "type-mismatch",
            "let p: &Point = Point { x = 1, y = 2 } in ()": "type-mismatch",
            "show(3.*)": "type-mismatch",
        }
        for body, id_ in failures.items():
            with self.subTest(body=body):
                with self.assertRaises(UserError) as raised:
                    compile_text(main_program(body, declarations))
                self.assertEqual(raised.exception.id, id_)
        # A type that holds itself without a box has no size, used or not.
        for text in (
            "struct S { s: S }",
            "enum E = A { next: E } | B",
            "struct A { b: B } struct B { a: Arr<A, 2> }",
            "struct G<T: Any> { value: T, more: G<T> }",
        ):
            with self.subTest(text=text):
                with self.assertRaises(UserError) as raised:
                    compile_text(main_program('Print.print("x")', text))
                self.assertEqual(raised.exception.id, "infinite-size")

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_blocks_are_counted_and_freed(self) -> None:
        # `run` fails a program that ends with a block not freed, or that
        # grows its memory past what a loop that frees would need.
        declarations = textwrap.dedent("""\
            struct Named { name: Text, tags: Span<Text> }
            enum Tree = Leaf | Node { left: &Tree, value: Text, right: &Tree }
            impl Tree =
                def size(self) -> Int32 =
                    match self with
                    | Tree.Leaf -> 0
                    | Tree.Node { left, right } -> left.size() + 1 + right.size()
            struct Loops
            impl Loops =
                def texts(n: Int32, last: Text) -> Text =
                    if n == 0 then last else
                        Loops.texts(n - 1, fmt("{}", "0123456789".concat(last).utf8().len()))
                def boxes(n: Int32, held: &Named) -> USize =
                    if n == 0 then held.tags.len() else
                        Loops.boxes(n - 1, &Named { name = held.name, tags = held.tags.subspan(0, 1) })
                def closures(n: Int32, f: Fn(Int32) -> Int32) -> Int32 =
                    if n == 0 then f(0) else
                        let text = fmt("{}", n) in
                        Loops.closures(n - 1, |x| f(x) + Int32(text.utf8().len()))
                def pick(first: Bool, a: &Tree, b: &Tree) -> &Tree = if first then a else b
            """)
        cases = {
            # Blocks shared by several owners, and owners of several kinds.
            'let tags = ["a", "b"].span() in let n = Named { name = "n", tags = tags } in let copies = [n, n, n] in show(copies[2].tags[1])': "b\n",
            'let leaf = &Tree.Leaf in let tree = Tree.Node { left = leaf, value = fmt("{}", 1), right = &Tree.Node { left = leaf, value = "v", right = leaf } } in show(tree.size())': "2\n",
            'let a = &Tree.Leaf in let b = &Tree.Node { left = a, value = fmt("{}", 2), right = a } in show(Loops.pick(false, a, b).size()); show(Loops.pick(true, a, b).size())': "1\n0\n",
            # A closure owns what it captures, and the call that runs it owns it.
            'let prefix = fmt("{}-", 7) in let f = |n: Int32| fmt("{}{}", prefix, n) in let g = || f(1).concat(f(2)) in show(g())': "7-17-2\n",
            # Loops: each turn frees what the turn before made.
            'show(Loops.texts(200000, "").utf8().len())': "2\n",
            'show(Loops.boxes(200000, &Named { name = fmt("{}", 1), tags = [fmt("{}", 2), "b"].span() }))': "1\n",
            "show(Loops.closures(2000, |x| x))": "6893\n",
        }
        for (body, expected), arch in itertools.product(cases.items(), ARCHES):
            with self.subTest(body=body, arch=arch):
                self.assertEqual(run(main_program(body, declarations), arch), expected)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_examples(self) -> None:
        examples = Path(__file__).parent.parent / "examples"
        entries = {
            "arrays_records": ("CollectionDemo", "first 10, total 60\n"),
            "fibonacci": ("Fibonacci", "969323029\n"),
            "generics": ("GenericDemo", "42 hello\n"),
            "hello_world": ("HelloWorld", "Hello, world!\n"),
            "traits": ("TraitDemo", "origin-ish (2, 3)\n"),
            "shapes": ("ShapeDemo", "total area 24\n"),
        }
        assert NODE is not None
        with tempfile.TemporaryDirectory() as directory:
            for path, arch in itertools.product(
                sorted(examples.glob("*.snail")), ARCHES
            ):
                with self.subTest(path=path.name, arch=arch):
                    entry, expected = entries[path.stem]
                    sources = modules.load(path, parser.Parser())
                    wat = wasm.emit(lower.lower(sources, entry, arch))
                    output = Path(directory) / arch / path.stem
                    bundle = dist.build(wat, output, "nodejs", sources[0].file.loc)
                    self.assertEqual(run_bundle(bundle), expected)

    @unittest.skipUnless(HAS_TOOLS, "Binaryen and Node are required")
    def test_utf8_runtime_bundles_and_cli(self) -> None:
        text = 'struct Main impl Main = def main() = Print.print_utf8("héllo 🌍\\n".utf8()); Print.print_utf8("done".utf8()) struct Print impl Print = extern def print_utf8(text: Span<UInt8>) from "snail_runtime__print_utf8"'
        file = parse(text)
        module = lower.lower((modules.Source("main", file),), "Main")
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
                'struct Main impl Main = def main() = Print.print_utf8("hello".utf8()) struct Print impl Print = extern def print_utf8(text: Span<UInt8>) from "snail_runtime__print_utf8"'
            )
            command = [sys.executable, "-m", "snail.cli", "run", str(path), "Main"]
            result = subprocess.run(
                command, cwd=directory, capture_output=True, text=True
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, "hello")
            path.write_text("struct Main impl Main = def main() = let x = 1 / 0 in ()")
            result = subprocess.run(
                command, cwd=directory, capture_output=True, text=True
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("RuntimeError", result.stderr)


#
# Test helpers
#


def execute(module: lir.Module, host: str = "") -> str:
    """Run a module's `main` and answer what it answers. `host` is more
    imports, as the methods of a JavaScript object; they may read `instance`."""
    assert WASM_AS is not None and NODE is not None
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory)
        wat, binary = path / "input.wat", path / "input.wasm"
        wat.write_text(wasm.emit(module))
        subprocess.run(
            (
                WASM_AS,
                str(wat),
                "-o",
                str(binary),
                *dist.FEATURES,
            ),
            check=True,
            capture_output=True,
            text=True,
        )
        script = f'const fs = await import("node:fs/promises"); const {{instance}} = await WebAssembly.instantiate(await fs.readFile({str(binary)!r}), {{snail_runtime: {{snail_runtime__print_utf8() {{}}, {host}}}}}); console.log(instance.exports.main()); console.log(instance.exports.snail_live_blocks());'
        result = subprocess.run(
            (NODE, "--input-type=module", "-e", script),
            check=True,
            capture_output=True,
            text=True,
        )
        answer, live = result.stdout.strip().rsplit("\n", 1)
        assert live == "0", f"{live} blocks were never freed"
        return answer


def spell_float(value: float, bits: int) -> str:
    """A float as JavaScript spells a number, worked out from the definition
    with exact fractions: of the decimals that round to the float, at `bits`
    of mantissa, one with the fewest digits; of those the nearest; of two as
    near, the even one."""
    if value != value:
        return "NaN"
    if value in (float("inf"), float("-inf")):
        return "Infinity" if value > 0 else "-Infinity"
    if value == 0:
        return "0"
    exact = abs(Fraction(value))
    least = -1074 if bits == 53 else -149

    def nearest(number: Fraction) -> Fraction:
        """The float nearest a number, a tie going to the even mantissa."""
        log2 = number.numerator.bit_length() - number.denominator.bit_length()
        log2 -= Fraction(2) ** log2 > number
        unit = Fraction(2) ** max(log2 - bits + 1, least)
        whole, rest = divmod(number, unit)
        return (whole + (rest * 2 > unit or (rest * 2 == unit and whole % 2))) * unit

    log10 = len(str(exact.numerator)) - len(str(exact.denominator))
    log10 -= Fraction(10) ** log10 > exact
    for count in range(1, 18):
        unit = Fraction(10) ** (log10 - count + 1)
        below = exact // unit
        fitting = [d for d in (below, below + 1) if nearest(d * unit) == exact]
        if fitting:
            best = min(fitting, key=lambda d: (abs(d * unit - exact), d % 2))
            break
    else:
        raise AssertionError(f"{value} has no decimal of 17 digits")
    text = str(best).rstrip("0")
    point = log10 + 1 + (len(str(best)) - count)
    count = len(text)
    if count <= point <= 21:
        body = text + "0" * (point - count)
    elif 0 < point <= 21:
        body = f"{text[:point]}.{text[point:]}"
    elif -6 < point <= 0:
        body = "0." + "0" * -point + text
    else:
        rest = f".{text[1:]}" if count > 1 else ""
        body = f"{text[0]}{rest}e{'-' if point < 1 else '+'}{abs(point - 1)}"
    return ("-" if value < 0 else "") + body


def run(text: str, arch: vocab.Arch = "wasm32") -> str:
    """Build a program for Node with its runtime, run it, and answer its output."""
    assert NODE is not None
    file = parse(text)
    wat = wasm.emit(lower.lower((modules.Source("main", file),), "Main", arch))
    with tempfile.TemporaryDirectory() as directory:
        bundle = dist.build(wat, Path(directory) / "main", "nodejs", file.loc)
        return run_bundle(bundle)


def run_bundle(bundle: dist.Bundle) -> str:
    """Run a Node bundle's program and answer its output. A program that ends
    with a block allocated and not freed fails."""
    assert NODE is not None
    script = bundle.entry.with_name("checked.mjs")
    script.write_text(
        textwrap.dedent(f"""\
        import {{ readFile }} from "node:fs/promises";
        import {{ instantiate }} from "./snail_runtime_common.mjs";

        const bytes = await readFile(new URL("./{bundle.wasm.name}", import.meta.url));
        const instance = await instantiate(bytes, (text) => process.stdout.write(text));
        instance.exports.main();
        const live = instance.exports.snail_live_blocks();
        if (live !== 0) {{
            console.error(`${{live}} blocks were never freed`);
            process.exit(3);
        }}
        // A loop that frees what it allocates stays small.
        const megabytes = instance.exports.memory.buffer.byteLength >> 20;
        if (megabytes > 64) {{
            console.error(`the memory grew to ${{megabytes}} MB`);
            process.exit(4);
        }}
        """)
    )
    command = (NODE, str(script))
    result = subprocess.run(command, capture_output=True, text=True, check=False)
    if result.returncode:
        raise subprocess.CalledProcessError(
            result.returncode, command, result.stdout, result.stderr
        )
    return result.stdout


def main_program(body: str, declarations: str = "") -> str:
    """A program whose `main` is the body; `show(x)` prints x and a newline."""
    return "\n".join(
        (
            declarations,
            'struct Print impl Print = extern def print(text: Text) from "snail_runtime__print_utf8"',
            "struct Main",
            "impl Main =",
            '    def show<T: Display>(value: T) = Print.print(fmt("{}\\n", value))',
            "    def main() =",
            textwrap.indent(body.replace("show(", "Main.show("), "        "),
        )
    )


def compile_text(text: str) -> lir.Module:
    return lower.lower((modules.Source("main", parse(text)),), "Main")


def load_program(files: dict[str, str]) -> lir.Module:
    """Write the files to a directory, then lower from its main.snail."""
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        for name, text in files.items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_text(textwrap.dedent(text))
        sources = modules.load(root / "main.snail", parser.Parser())
        return lower.lower(sources, "Main")


def parse(text: str) -> ast.File:
    return parser.Parser().parse(source.File(Path("backend.snail"), text))


if __name__ == "__main__":
    unittest.main()
