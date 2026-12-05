"""batch.py [--main] FILE...: run every case in each file; one line per case.
A file holds cases separated by lines `=== name`; in a case, lines before `---`
are declarations and lines after are main's body. `--main` uses origin/main's
compiler (extracted under main/ beside this file by setup_main.sh)."""
import subprocess, sys, tempfile
from pathlib import Path

args = sys.argv[1:]
SAN = False
DEFER = False
while args and args[0] in ("--main", "--san", "--san2"):
    if args[0] == "--main":
        sys.path.insert(0, str(Path(__file__).resolve().parent / "main" / "src"))
    else:
        SAN = True
        DEFER = args[0] == "--san2"
    args = args[1:]
ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tests"))
import test_backend as tb
from snail import dist, lower, modules, wasm
from snail.excepts import UserError


def sanitize() -> None:
    """Sanitizer mode: a freed block is never reused, is filled with 0xDE, and
    its first word is a mark that @free, @retain and @last trap on. The
    generated release functions drop what a block held before freeing it
    (the compiler frees first by design, which this would report)."""
    from snail import lir
    from snail.lower import Program, Lowerer, effects_in_turn

    def if_last_owner(self, box, effects):
        last = lir.Call("@last", (box,), lir.Scalar("i32"))
        return lir.If(last, effects_in_turn(tuple(reversed(effects))), lir.Nothing())

    Program.if_last_owner = if_last_owner
    original = Lowerer.environment_drop_function

    def environment_drop_function(self, closure):
        name = original(self, closure)
        function = self.program.functions[name]
        parts, body = [], function.body
        while isinstance(body, lir.Seq):
            parts.append(body.first)
            body = body.then
        parts.append(body)
        moved = effects_in_turn((*parts[1:], parts[0]))
        self.program.functions[name] = lir.Function(name, function.parameters, function.result, moved)
        return name

    Lowerer.environment_drop_function = environment_drop_function
    runtime = wasm.RUNTIME
    start = runtime.index('(func $"@free"')
    end = runtime.index('(func $"@release.env"')
    wasm.RUNTIME = runtime[:start] + """(func $"@free" (param $at PTR) (param $size PTR)
  (local $bytes PTR)
  (global.set $"@live" (i32.sub (global.get $"@live") (i32.const 1)))
  (local.set $bytes
    (PTR.shl (PTR.const 1)
      (PTR.shr_u (PTR.sub (call $"@list" (local.get $size)) (PTR.const LISTS)) (PTR.const SHIFT))))
  (if (PTR.eq (PTR.load (local.get $at)) (PTR.const 0x7EADBEEF)) (then (unreachable)))
  (memory.fill (local.get $at) (i32.const 0xDE) (local.get $bytes))
  (PTR.store (local.get $at) (PTR.const 0x7EADBEEF)))
(func $"@retain" (param $at PTR)
  (if (PTR.eqz (local.get $at)) (then (return)))
  (if (PTR.lt_s (PTR.load (local.get $at)) (PTR.const 0)) (then (return)))
  (if (PTR.eq (PTR.load (local.get $at)) (PTR.const 0x7EADBEEF)) (then (unreachable)))
  (PTR.store (local.get $at) (PTR.add (PTR.load (local.get $at)) (PTR.const 1))))
(func $"@last" (param $at PTR) (result i32)
  (local $count PTR)
  (if (PTR.eqz (local.get $at)) (then (return (i32.const 0))))
  (local.set $count (PTR.load (local.get $at)))
  (if (PTR.lt_s (local.get $count) (PTR.const 0)) (then (return (i32.const 0))))
  (if (PTR.eqz (local.get $count)) (then (unreachable)))
  (if (PTR.eq (local.get $count) (PTR.const 0x7EADBEEF)) (then (unreachable)))
  (local.set $count (PTR.sub (local.get $count) (PTR.const 1)))
  (PTR.store (local.get $at) (local.get $count))
  (PTR.eqz (local.get $count)))
""" + runtime[end:]
    if DEFER:
        deferred()


def deferred() -> None:
    """The lenient sanitizer: a freed block keeps what it held until the next
    allocation (the compiler reads a block right after freeing it, by design:
    a function's result read out of a box it releases). The last blocks freed
    are noted in the unused end of the allocator's lists and filled when
    something is next allocated, or when eleven are waiting."""
    ring = "(PTR.add (PTR.const LISTS) (PTR.mul (PTR.const 40) (PTR.const WORD)))"
    runtime = wasm.RUNTIME
    start = runtime.index('(func $"@free"')
    end = runtime.index('(func $"@retain"')
    free = """(func $"@san.flush"
  (local $n PTR) (local $i PTR) (local $p PTR)
  (local.set $n (PTR.load RING))
  (block $done (loop $each
    (br_if $done (PTR.ge_u (local.get $i) (local.get $n)))
    (local.set $p (PTR.add RING (PTR.mul (PTR.add (PTR.mul (local.get $i) (PTR.const 2)) (PTR.const 1)) (PTR.const WORD))))
    (memory.fill
      (PTR.add (PTR.load (local.get $p)) (PTR.const WORD))
      (i32.const 0xDE)
      (PTR.sub (PTR.load offset=WORD (local.get $p)) (PTR.const WORD)))
    (local.set $i (PTR.add (local.get $i) (PTR.const 1)))
    (br $each)))
  (PTR.store RING (PTR.const 0)))
(func $"@free" (param $at PTR) (param $size PTR)
  (local $bytes PTR) (local $n PTR) (local $p PTR)
  (global.set $"@live" (i32.sub (global.get $"@live") (i32.const 1)))
  (local.set $bytes
    (PTR.shl (PTR.const 1)
      (PTR.shr_u (PTR.sub (call $"@list" (local.get $size)) (PTR.const LISTS)) (PTR.const SHIFT))))
  (if (PTR.eq (PTR.load (local.get $at)) (PTR.const 0x7EADBEEF)) (then (unreachable)))
  (PTR.store (local.get $at) (PTR.const 0x7EADBEEF))
  (if (PTR.ge_u (PTR.load RING) (PTR.const 11)) (then (call $"@san.flush")))
  (local.set $n (PTR.load RING))
  (local.set $p (PTR.add RING (PTR.mul (PTR.add (PTR.mul (local.get $n) (PTR.const 2)) (PTR.const 1)) (PTR.const WORD))))
  (PTR.store (local.get $p) (local.get $at))
  (PTR.store offset=WORD (local.get $p) (local.get $bytes))
  (PTR.store RING (PTR.add (local.get $n) (PTR.const 1))))
""".replace("RING", ring)
    runtime = runtime[:start] + free + runtime[end:]
    alloc = '(func $"@alloc" (param $size PTR) (result PTR)\n  (local $list PTR)\n  (local $at PTR)\n  (local $end PTR)\n'
    assert alloc in runtime
    wasm.RUNTIME = runtime.replace(alloc, alloc + '  (call $"@san.flush")\n')


if SAN:
    sanitize()

CHECK = """\
import { readFile } from "node:fs/promises";
import { instantiate } from "./snail_runtime_common.mjs";
const bytes = await readFile(new URL("./NAME", import.meta.url));
const instance = await instantiate(bytes, (text) => process.stdout.write(text));
try { instance.exports.main(); } catch (e) { console.log("TRAP: " + e.message); }
console.log("live=" + instance.exports.snail_live_blocks() + " mem=" + (instance.exports.memory.buffer.byteLength >> 20) + "MB");
"""


def run(program: str, arch: str) -> str:
    file = tb.parse(program)
    wat = wasm.emit(lower.lower((modules.Source("main", file),), "Main", arch))
    with tempfile.TemporaryDirectory() as directory:
        bundle = dist.build(wat, Path(directory) / "main", "nodejs", file.loc)
        script = bundle.entry.with_name("checked.mjs")
        script.write_text(CHECK.replace("NAME", bundle.wasm.name))
        try:
            result = subprocess.run((tb.NODE, str(script)), capture_output=True, text=True, check=False, timeout=60)
        except subprocess.TimeoutExpired as hung:
            return "HUNG"
        return result.stdout + (" STDERR: " + result.stderr[-300:] if result.stderr else "")


ARCH = "wasm32"
for name in args:
    if name == "--64":
        ARCH = "wasm64"
        continue
    text = Path(name).read_text()
    for case in text.split("\n=== ")[0 if text.startswith("=== ") else 1:] if "=== " in text else [Path(name).name + "\n" + text]:
        case = case.removeprefix("=== ")
        title, _, rest = case.partition("\n")
        declarations, _, body = ("\n" + rest).partition("\n---\n")
        bodies = [(title, body.rstrip("\n"))]
        if title.endswith(" *"):
            # Each line of the body is a case of its own.
            lines = [l for l in body.splitlines() if l.strip()]
            bodies = [(f"{title[:-2]}#{k + 1}", l) for k, l in enumerate(lines)]
        for title, body in bodies:
            program = tb.main_program(body, declarations)
            try:
                out = run(program, ARCH).replace("\n", " | ")
            except UserError as error:
                loc = getattr(error, "loc", None)
                where = f"{loc.span.beg.line + 1}:{loc.span.beg.column + 1} " if loc is not None else ""
                out = f"refused: {error.id}: {where}{error.args[-1] if error.args else error}"
            except Exception as error:  # noqa: BLE001
                extra = (getattr(error, "stderr", "") or "")
                out = "FAILED: " + type(error).__name__ + " " + (str(error) or repr(error))[-300:].replace("\n", " | ") + " || " + str(extra)[-400:].replace("\n", " | ")
            print(f"{title}: {out}", flush=True)
